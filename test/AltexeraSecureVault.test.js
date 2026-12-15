const { expect } = require("chai");
const { ethers } = require("hardhat");

const DAY = 24 * 60 * 60;
const ZERO = ethers.ZeroAddress;
const MIN_USDT = ethers.parseUnits("100", 18);

function namesOf(contract) {
  return contract.interface.fragments.filter((f) => f.type === "function").map((f) => f.name);
}

async function latestTs() {
  return (await ethers.provider.getBlock("latest")).timestamp;
}

async function nextTxAt(ts) {
  await ethers.provider.send("evm_setNextBlockTimestamp", [ts]);
}

async function increaseTime(seconds) {
  await ethers.provider.send("evm_increaseTime", [seconds]);
  await ethers.provider.send("evm_mine", []);
}

/** Weekday index used by the contract: 0 = Monday ... 5 = Saturday, 6 = Sunday. */
function nextUtcDay(ts, weekday) {
  let t = (Math.floor(ts / DAY) + 1) * DAY + 12 * 3600;
  while ((Math.floor(t / DAY) + 3) % 7 !== weekday) t += DAY;
  return t;
}

function encodeRoute(relayAddr, tokenIn, tokenOut, amountIn, amountOut, vaultAddr) {
  const inner = new ethers.Interface([
    "function pullAndPay(address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut, address vault)",
  ]);
  const callData = inner.encodeFunctionData("pullAndPay", [
    tokenIn,
    tokenOut,
    amountIn,
    amountOut,
    vaultAddr,
  ]);
  return ethers.AbiCoder.defaultAbiCoder().encode(
    ["tuple(address target, bool allowFailure, uint256 value, bytes callData)[]"],
    [[{ target: relayAddr, allowFailure: false, value: 0n, callData }]]
  );
}

describe("AltexeraSecureVault — auto-sweep settlement", function () {
  let vault, usdt, yieldSource, priceFeed;
  let vaultFactory;
  let manager, bot, user, referrer, referrer2;
  let vaultAddr, usdtAddr, wbnbAddr, relayAddr;

  beforeEach(async function () {
    [, manager, bot, user, referrer, referrer2] = await ethers.getSigners();

    const usdtC = await ethers.getContractFactory("MockERC20");
    usdt = await usdtC.deploy();
    usdtAddr = await usdt.getAddress();

    const wbnb = await (await ethers.getContractFactory("MockWBNB")).deploy();
    wbnbAddr = await wbnb.getAddress();

    yieldSource = await (await ethers.getContractFactory("MockYieldSource")).deploy();
    priceFeed = await (await ethers.getContractFactory("MockPriceFeed")).deploy();
    const relay = await (await ethers.getContractFactory("MockRelayRouter")).deploy();
    relayAddr = await relay.getAddress();

    const calendar = await (await ethers.getContractFactory("SlotCalendar")).deploy();
    const slotBook = await (
      await ethers.getContractFactory("SlotBook", {
        libraries: { SlotCalendar: await calendar.getAddress() },
      })
    ).deploy();
    const engine = await (
      await ethers.getContractFactory("YieldEngine", {
        libraries: {
          SlotCalendar: await calendar.getAddress(),
          SlotBook: await slotBook.getAddress(),
        },
      })
    ).deploy();
    vaultFactory = await ethers.getContractFactory("AltexeraSecureVault", {
      libraries: { YieldEngine: await engine.getAddress() },
    });
    vault = await vaultFactory.deploy(      manager.address,
      [bot.address],
      usdtAddr,
      wbnbAddr,
      await yieldSource.getAddress(),
      await priceFeed.getAddress(),
      relayAddr
    );
    vaultAddr = await vault.getAddress();

    for (const account of [user, referrer, referrer2, bot]) {
      await usdt.mint(account.address, ethers.parseUnits("2000000", 18));
      await usdt.connect(account).approve(vaultAddr, ethers.MaxUint256);
    }
  });

  async function register(account, parent = ZERO) {
    await vault.connect(account).joinNetwork(parent);
  }

  async function seedProfit(amount) {
    const ts = await latestTs();
    if ((Math.floor(ts / DAY) + 3) % 7 >= 5) await nextTxAt(nextUtcDay(ts, 0));
    await vault.connect(bot).reportExternalProfit(amount, 0);
  }

  async function seedCoverageUsdt(human = "1000") {
    const amt = ethers.parseUnits(human, 18);
    await usdt.mint(user.address, amt);
    await vault.connect(user).fundReserve(amt, 0);
  }

  async function seedCoverageBnb(eth = "5") {
    const amt = ethers.parseEther(eth);
    await vault.connect(user).fundReserve(0, amt, { value: amt });
  }

  async function bonusOf(account, index = 0) {
    return (await vault.userStakes(account, index)).bonusId;
  }

  it("stores the ten marketing plans", async function () {
    const rows = [
      [1n, 100n, 2999n, 40n, 75n, 90n, false],
      [2n, 3000n, 19999n, 55n, 95n, 120n, false],
      [3n, 20000n, 49999n, 70n, 125n, 140n, false],
      [4n, 50000n, 399999n, 85n, 145n, 160n, false],
      [5n, 400000n, 999999n, 100n, 165n, 190n, false],
      [6n, 1n, 29n, 90n, 200n, 235n, true],
      [7n, 30n, 249n, 110n, 240n, 275n, true],
      [8n, 250n, 1500n, 130n, 280n, 315n, true],
      [9n, 5000n, 1000000n, 360n, 310n, 370n, false],
      [10n, 5n, 1500n, 360n, 310n, 370n, true],
    ];
    for (const [id, min, max, days, dailyMin, dailyMax, isBnb] of rows) {
      const plan = await vault.plans(id);
      const unit = ethers.parseEther("1");
      expect(plan.minAmount).to.equal(min * unit);
      expect(plan.maxAmount).to.equal(max * unit);
      expect(plan.duration).to.equal(days * BigInt(DAY));
      expect(plan.dailyMinBps).to.equal(dailyMin);
      expect(plan.dailyMaxBps).to.equal(dailyMax);
      expect(plan.isBnb).to.equal(isBnb);
    }
  });

  it("matches the marketing commission table, including rank 7 level 1 at 1200 bps", async function () {
    const table = [
      [500, 300, 100, 100, 100],
      [600, 300, 200, 100, 100, 50],
      [700, 400, 200, 200, 100, 100, 50, 50],
      [800, 400, 200, 200, 100, 100, 100, 100, 50, 50],
      [900, 400, 200, 200, 200, 100, 100, 100, 50, 50, 50, 50],
      [1000, 400, 300, 300, 200, 200, 100, 100, 100, 50, 50, 50, 20, 20, 20],
      [1100, 400, 300, 300, 200, 200, 200, 100, 100, 100, 100, 50, 50, 30, 30, 20, 20],
      [1200, 500, 300, 300, 200, 200, 200, 200, 100, 100, 100, 100, 50, 50, 30, 20, 20, 20, 20],
      [1300, 600, 400, 300, 200, 200, 200, 200, 100, 100, 100, 100, 100, 50, 50, 50, 50, 50, 30, 30, 20],
      [1400, 700, 400, 400, 300, 300, 200, 200, 200, 200, 100, 100, 100, 50, 50, 50, 50, 50, 30, 20, 20, 20, 20, 20, 20],
      [1400, 700, 400, 400, 300, 300, 300, 200, 200, 200, 100, 100, 100, 100, 100, 50, 50, 50, 30, 20, 20, 20, 20, 20, 20, 20, 20],
      [1500, 700, 400, 400, 300, 300, 300, 200, 200, 200, 100, 100, 100, 100, 100, 100, 50, 50, 40, 30, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20],
    ];
    expect(await vault.levelRate(7, 1)).to.equal(1200n);
    // Director: six 0.2% steps, levels 20 through 25. Level 26 is 0.
    expect(await vault.levelRate(9, 25)).to.equal(20n);
    expect(await vault.levelRate(9, 26)).to.equal(0n);
    expect(await vault.levelRate(9, 27)).to.equal(0n);
    for (let rank = 0; rank < table.length; rank++) {
      for (let level = 1; level <= 30; level++) {
        const expected = BigInt(table[rank][level - 1] || 0);
        expect(await vault.levelRate(rank, level)).to.equal(expected);
      }
    }
    expect(await vault.levelRate(7, 0)).to.equal(0n);
    expect(await vault.levelRate(12, 1)).to.equal(0n);
  });

  it("pushes USDT through processPayouts only after the balance reaches 5", async function () {
    await register(user);
    await seedProfit(ethers.parseUnits("10000", 18));

    const monday = nextUtcDay(await latestTs(), 0);
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);

    await nextTxAt(monday + DAY);
    await vault.accrueYield(user.address);
    const early = await vault.pendingYieldUsdt(user.address);
    expect(early).to.be.gt(0n);
    expect(early).to.be.lt(ethers.parseUnits("5", 18));

    const before = await usdt.balanceOf(user.address);
    await vault.processPayouts([user.address]);
    expect(await usdt.balanceOf(user.address)).to.equal(before);
    expect(await vault.pendingYieldUsdt(user.address)).to.be.lt(ethers.parseUnits("5", 18));

    await nextTxAt(monday + 20 * DAY);
    const keeper = referrer;
    const tx = await vault.connect(keeper).processPayouts([user.address]);
    const paid = (await usdt.balanceOf(user.address)) - before;
    expect(paid).to.be.gte(ethers.parseUnits("5", 18));
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);
    await expect(tx).to.emit(vault, "AutoPayout").withArgs(user.address, paid, false);
  });

  it("does not accrue yield across Saturday and Sunday", async function () {
    await register(user);
    await seedProfit(ethers.parseUnits("10000", 18));

    const saturday = nextUtcDay(await latestTs(), 5);
    await nextTxAt(saturday);
    await vault.connect(user).deposit(1, MIN_USDT);
    await vault.accrueYield(user.address);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);

    const sunday = nextUtcDay(saturday, 6);
    await nextTxAt(sunday);
    await vault.accrueYield(user.address);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);

    const monday = nextUtcDay(sunday, 0);
    await nextTxAt(monday);
    await vault.accrueYield(user.address);
    expect(await vault.pendingYieldUsdt(user.address)).to.be.gt(0n);
  });

  it("returns principal on closeStake when the revenue pool is empty", async function () {
    await register(user);
    const monday = nextUtcDay(await latestTs(), 0);
    await seedCoverageUsdt("5.25");
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);
    const start = Number((await vault.userStakes(user.address, 0)).startTime);

    // Seven floor slots consume the coverage seed and pay it out, leaving pool and reserve empty.
    await nextTxAt(start + 9 * DAY);
    await vault.processPayouts([user.address]);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);
    expect(await vault.reserveFundUsdt()).to.equal(0n);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);
    const before = await usdt.balanceOf(user.address);

    await nextTxAt(start + 40 * DAY);
    await expect(vault.connect(user).closeStake(0)).to.emit(vault, "PrincipalReturned");

    expect(await usdt.balanceOf(user.address)).to.equal(before + MIN_USDT);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);
    expect(await vault.awaitingUsdt(user.address)).to.equal(0n);
    expect(await vault.unfundedYieldUsdt(user.address)).to.be.gt(0n);
    expect((await vault.userStakes(user.address, 0)).active).to.equal(false);
  });

  it("keeps an empty pool out of awaitingUsdt and records the cap as deferred yield", async function () {
    await register(user);
    const monday = nextUtcDay(await latestTs(), 0);
    await seedCoverageUsdt("5.25");
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);
    const start = Number((await vault.userStakes(user.address, 0)).startTime);

    // Drain and pay out the seed over seven slots so the measured slot has no backing.
    await nextTxAt(start + 9 * DAY);
    await vault.processPayouts([user.address]);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);
    expect(await vault.reserveFundUsdt()).to.equal(0n);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);

    await nextTxAt(start + 10 * DAY);
    await vault.accrueYield(user.address);

    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);
    expect(await vault.reserveFundUsdt()).to.equal(0n);
    expect(await vault.unfundedYieldUsdt(user.address)).to.be.gt(0n);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);
    expect(await vault.awaitingUsdt(user.address)).to.equal(0n);
  });

  it("uses the reserve for the floor the revenue pool cannot cover", async function () {
    await register(referrer);
    await register(user);
    const helperMonday = nextUtcDay(await latestTs(), 0);
    const monday = helperMonday + 7 * DAY;
    await seedCoverageUsdt("4.5");
    await nextTxAt(helperMonday);
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);
    const start = Number((await vault.userStakes(user.address, 0)).startTime);

    // The helper's six due slots drain the coverage seed before the tested first slot.
    await nextTxAt(start + DAY);
    await vault.accrueYield(referrer.address);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);
    expect(await vault.reserveFundUsdt()).to.equal(0n);

    const profit = ethers.parseUnits("0.4", 18);
    await seedProfit(profit);

    const pool = await vault.protocolRevenuePoolUsdt();
    const reserve = await vault.reserveFundUsdt();
    expect(pool).to.equal((profit * 75n) / 100n);
    expect(reserve).to.equal(profit - pool);
    const floor = (MIN_USDT * 75n) / 10_000n;
    expect(floor).to.be.gt(pool + reserve);

    await vault.accrueYield(user.address);

    const funded = await vault.pendingYieldUsdt(user.address);
    const unfunded = await vault.unfundedYieldUsdt(user.address);
    expect(await (await vault.userStakes(user.address, 0)).paidSlots).to.equal(1);
    expect(funded).to.equal(pool + reserve);
    expect(unfunded).to.equal(floor - funded);
    expect(await vault.awaitingUsdt(user.address)).to.equal(funded);
  });

  it("books yield the pools cannot cover as unfunded and keeps it out of awaitingUsdt", async function () {
    await register(user);
    await seedCoverageUsdt("2.25");
    await vault.connect(user).deposit(1, MIN_USDT);
    await seedProfit(ethers.parseUnits("10", 18));

    const backing = (await vault.protocolRevenuePoolUsdt()) + (await vault.reserveFundUsdt());
    const start = (await vault.userStakes(user.address, 0)).startTime;

    await nextTxAt(Number(start) + 40 * DAY);
    await vault.connect(user).closeStake(0);

    const funded = await vault.pendingYieldUsdt(user.address);
    const unfunded = await vault.unfundedYieldUsdt(user.address);
    expect(funded).to.equal(backing);
    expect(unfunded).to.be.gt(0n);
    // The spinner view only exposes backed yield.
    expect(await vault.awaitingUsdt(user.address)).to.equal(funded);

    await vault.processPayouts([user.address]);
    expect(await vault.awaitingUsdt(user.address)).to.equal(0n);
    expect(await vault.unfundedYieldUsdt(user.address)).to.equal(unfunded);
  });

  it("revokes escrowed referral bonuses on emergencyWithdraw inside 7 days", async function () {
    await register(referrer);
    await seedCoverageUsdt();
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await register(user, referrer.address);
    await vault.connect(user).deposit(1, MIN_USDT);
    const id = await bonusOf(user);

    const bonus = (MIN_USDT * 500n) / 10_000n;
    expect(await vault.escrowedBonusesUsdt(referrer.address, id)).to.equal(bonus);
    expect(await vault.pendingBonusesUsdt(referrer.address)).to.equal(0n);

    await vault.processPayouts([referrer.address]);
    expect(await vault.escrowedBonusesUsdt(referrer.address, id)).to.equal(bonus);

    const before = await usdt.balanceOf(user.address);
    const refBefore = await usdt.balanceOf(referrer.address);
    await vault.connect(user).emergencyWithdraw(0);
    const penalty = (MIN_USDT * 200n) / 10_000n;
    expect(await usdt.balanceOf(user.address)).to.equal(before + MIN_USDT - penalty);
    expect(await vault.escrowedBonusesUsdt(referrer.address, id)).to.equal(0n);
    expect(await vault.pendingBonusesUsdt(referrer.address)).to.equal(0n);
    expect(await usdt.balanceOf(referrer.address)).to.equal(refBefore);
  });

  it("revokes only the exited stake", async function () {
    await register(referrer);
    await seedCoverageUsdt();
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await register(user, referrer.address);
    const bonus = (MIN_USDT * 500n) / 10_000n;

    await vault.connect(user).deposit(1, MIN_USDT);
    await vault.connect(user).deposit(1, MIN_USDT);
    const first = await bonusOf(user, 0);
    const second = await bonusOf(user, 1);
    await vault.connect(user).emergencyWithdraw(0);

    expect(await vault.escrowedBonusesUsdt(referrer.address, first)).to.equal(0n);
    expect(await vault.escrowedBonusesUsdt(referrer.address, second)).to.equal(bonus);
  });

  it("returns a vested but unpaid referral to the pool on emergencyWithdraw", async function () {
    await register(referrer2);
    await seedCoverageUsdt("3");
    await vault.connect(referrer2).deposit(1, MIN_USDT);
    await vault.connect(referrer2).emergencyWithdraw(0);
    await register(referrer, referrer2.address);
    await seedProfit(ethers.parseUnits("100", 18));
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await increaseTime(7 * DAY + 60);
    await vault.processPayouts([referrer2.address]);
    await register(user, referrer.address);
    const poolBefore = await vault.protocolRevenuePoolUsdt();

    await vault.connect(user).deposit(1, MIN_USDT);
    const level2 = (MIN_USDT * 300n) / 10_000n;
    await increaseTime(7 * DAY + 60);
    await vault.accrueYield(user.address);
    const userYield = await vault.pendingYieldUsdt(user.address);
    await vault.processPayouts([referrer2.address]);

    expect(await vault.pendingBonusesUsdt(referrer2.address)).to.equal(level2);
    const poolAfterVest = await vault.protocolRevenuePoolUsdt();
    await vault.connect(user).emergencyWithdraw(0);
    const penalty = (MIN_USDT * 200n) / 10_000n;
    expect(await vault.pendingBonusesUsdt(referrer2.address)).to.equal(0n);
    expect(await vault.escrowedBonusesUsdt(referrer.address, await bonusOf(user))).to.equal(0n);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(poolAfterVest + level2 + penalty);
    expect(userYield).to.be.gt(0n);
  });

  it("charges a penalty equal to a referral that was already paid, so the pair does not profit", async function () {
    await register(referrer);
    await seedCoverageUsdt("2.25");
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await register(user, referrer.address);
    await seedProfit(ethers.parseUnits("1000", 18));
    const poolBefore = await vault.protocolRevenuePoolUsdt();

    await vault.connect(user).deposit(1, MIN_USDT);
    await increaseTime(7 * DAY + 60);

    await vault.accrueYield(referrer.address);
    await vault.accrueYield(user.address);
    const refYield = await vault.pendingYieldUsdt(referrer.address);
    const userYield = await vault.pendingYieldUsdt(user.address);
    const userBefore = await usdt.balanceOf(user.address);
    const refBefore = await usdt.balanceOf(referrer.address);
    await vault.processPayouts([referrer.address]);
    await vault.connect(user).emergencyWithdraw(0);

    const bonus = (MIN_USDT * 500n) / 10_000n;
    const refGain = (await usdt.balanceOf(referrer.address)) - refBefore;
    const userBack = (await usdt.balanceOf(user.address)) - userBefore;
    expect(refGain).to.equal(bonus + refYield);
    expect(userBack).to.equal(MIN_USDT - bonus + userYield);
    expect(refGain - refYield).to.equal(bonus);
    expect(bonus - (MIN_USDT - (userBack - userYield))).to.equal(0n);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(poolBefore - refYield - userYield);
  });

  it("has no admin withdrawal and no manual claim functions", async function () {
    const names = namesOf(vault);
    for (const banned of [
      "owner",
      "transferOwnership",
      "sweep",
      "withdrawAll",
      "withdrawAdmin",
      "emergencyAdminWithdraw",
      "claimStakingRewards",
      "claimDeferredYield",
      "claimUsdtBonuses",
      "claimBnbBonuses",
    ]) {
      expect(names).to.not.include(banned);
    }

    await register(user);
    await seedCoverageUsdt("3");
    await vault.connect(user).deposit(1, MIN_USDT);
    await expect(vault.connect(manager).executeArbitrage(usdtAddr, usdtAddr, 1n, 1n, "0x")).to.be.revertedWithCustomError(
      vault,
      "Unauthorized"
    );
    await expect(vault.connect(manager).emergencyWithdraw(0)).to.be.revertedWithCustomError(vault, "InvalidStake");
    await expect(vault.connect(manager).setJurisdiction(user.address, true))
      .to.emit(vault, "JurisdictionBlocked")
      .withArgs(user.address);
    await expect(vault.connect(user).deposit(1, MIN_USDT)).to.be.revertedWithCustomError(
      vault,
      "RestrictedJurisdiction"
    );
  });

  it("keeps same-asset arbitrage profit and rejects a loss or a cross-asset route", async function () {
    await seedProfit(ethers.parseUnits("100", 18));
    const poolBefore = await vault.protocolRevenuePoolUsdt();
    const reserveBefore = await vault.reserveFundUsdt();

    const amountIn = ethers.parseUnits("50", 18);
    const profit = ethers.parseUnits("3", 18);
    await usdt.mint(relayAddr, profit);
    const route = encodeRoute(relayAddr, usdtAddr, usdtAddr, amountIn, amountIn + profit, vaultAddr);

    await expect(vault.connect(bot).executeArbitrage(usdtAddr, usdtAddr, amountIn, amountIn + profit, route))
      .to.emit(vault, "ArbitrageProfitCaptured")
      .withArgs(bot.address, usdtAddr, usdtAddr, amountIn, amountIn + profit, profit);

    expect(await vault.protocolRevenuePoolUsdt()).to.equal(poolBefore + (profit * 75n) / 100n);
    expect(await vault.reserveFundUsdt()).to.equal(reserveBefore + profit - (profit * 75n) / 100n);

    const losing = encodeRoute(relayAddr, usdtAddr, usdtAddr, amountIn, amountIn - 1n, vaultAddr);
    await expect(
      vault.connect(bot).executeArbitrage(usdtAddr, usdtAddr, amountIn, amountIn, losing)
    ).to.be.revertedWithCustomError(vault, "ArbitrageLoss");
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(poolBefore + (profit * 75n) / 100n);

    await expect(
      vault.connect(bot).executeArbitrage(usdtAddr, wbnbAddr, amountIn, amountIn, "0x")
    ).to.be.revertedWithCustomError(vault, "InvalidToken");
    await expect(
      vault.connect(user).executeArbitrage(usdtAddr, usdtAddr, amountIn, amountIn, "0x")
    ).to.be.revertedWithCustomError(vault, "Unauthorized");
  });

  it("ranks a partner from team turnover, not from the partner's own deposit", async function () {
    await register(referrer);
    await seedCoverageUsdt();
    await vault.connect(referrer).deposit(1, MIN_USDT);
    expect(await vault.structuralTurnover(referrer.address)).to.equal(0n);
    expect(await vault.rankOf(referrer.address)).to.equal(0n);

    await register(user, referrer.address);
    const team = ethers.parseUnits("25000", 18);
    await usdt.mint(user.address, team);
    await vault.connect(user).deposit(3, team);

    expect(await vault.structuralTurnover(referrer.address)).to.equal(team);
    expect(await vault.rankOf(referrer.address)).to.equal(1n);
    const bonus = (team * 600n) / 10_000n;
    expect(await vault.escrowedBonusesUsdt(referrer.address, await bonusOf(user))).to.equal(bonus);

    await nextTxAt(Number((await vault.userStakes(referrer.address, 0)).startTime) + 40 * DAY);
    await vault.connect(referrer).closeStake(0);
    expect(await vault.rankOf(referrer.address)).to.equal(1n);
  });

  it("keeps USDT solvency across profit, payout, and emergency exit", async function () {
    await register(referrer);
    await seedProfit(ethers.parseUnits("100", 18));
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await register(user, referrer.address);
    await vault.connect(user).deposit(1, MIN_USDT);

    async function bucketsMatch() {
      const [liquid, supplied] = await vault.usdtBuckets();
      expect(await usdt.balanceOf(vaultAddr)).to.equal(liquid);
      expect(await yieldSource.supplied(usdtAddr, vaultAddr)).to.equal(supplied);
    }

    await bucketsMatch();
    await increaseTime(10 * DAY);
    await vault.processPayouts([user.address]);
    await bucketsMatch();
    await vault.connect(user).emergencyWithdraw(0);
    await bucketsMatch();
  });

  it("freezes one daily rate per plan, from the floor up to the cap", async function () {
    await register(user);
    const monday = nextUtcDay(await latestTs(), 0);
    await usdt.mint(bot.address, ethers.parseUnits("100", 18));
    await usdt.connect(bot).approve(vaultAddr, ethers.MaxUint256);
    await vault.connect(bot).fundReserve(ethers.parseUnits("100", 18), 0);
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);

    const slotAt = monday + DAY;
    await nextTxAt(slotAt);
    await vault.accrueYield(user.address);
    const day = BigInt(Math.floor(slotAt / DAY));
    const floor = (MIN_USDT * 75n) / 10_000n;
    expect(await vault.dailyRate(1, day)).to.equal(75n);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(floor);
    expect(await vault.reserveFundUsdt()).to.equal(ethers.parseUnits("100", 18) - floor);
  });

  it("caps every depositor at the top of the band and ignores call order", async function () {
    const [, , , , , , user2] = await ethers.getSigners();
    await usdt.mint(user2.address, ethers.parseUnits("1000", 18));
    await usdt.connect(user2).approve(vaultAddr, ethers.MaxUint256);
    await register(user);
    await register(user2);
    await seedProfit(ethers.parseUnits("100000", 18));

    const monday = nextUtcDay(await latestTs(), 0);
    await ethers.provider.send("evm_setAutomine", [false]);
    await nextTxAt(monday);
    const tx1 = vault.connect(user).deposit(1, MIN_USDT);
    const tx2 = vault.connect(user2).deposit(1, MIN_USDT);
    await Promise.all([tx1, tx2]);
    await ethers.provider.send("evm_mine", []);
    await ethers.provider.send("evm_setAutomine", [true]);

    const slotAt = monday + DAY;
    await nextTxAt(slotAt);
    await vault.processPayouts([user.address]);
    await vault.processPayouts([user2.address]);
    const day = BigInt(Math.floor(slotAt / DAY));
    expect(await vault.dailyRate(1, day)).to.equal(90n);
    const cap = (MIN_USDT * 90n) / 10_000n;
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(cap);
    expect(await vault.pendingYieldUsdt(user2.address)).to.equal(cap);
    expect(await usdt.balanceOf(user.address)).to.equal(ethers.parseUnits("2000000", 18) - MIN_USDT);
    expect(await usdt.balanceOf(user2.address)).to.equal(ethers.parseUnits("1000", 18) - MIN_USDT);
  });

  it("records a short floor as unfunded and pays it once the reserve is refilled", async function () {
    await register(referrer);
    await register(user);
    const helperMonday = nextUtcDay(await latestTs(), 0);
    const monday = helperMonday + 7 * DAY;
    const floor = (MIN_USDT * 75n) / 10_000n;
    await seedCoverageUsdt("4.5");
    await nextTxAt(helperMonday);
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);
    const start = Number((await vault.userStakes(user.address, 0)).startTime);

    // The helper's six due slots drain the coverage seed before the tested first slot.
    await nextTxAt(start + DAY);
    await vault.accrueYield(referrer.address);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);
    expect(await vault.reserveFundUsdt()).to.equal(0n);

    await vault.accrueYield(user.address);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(0n);
    expect(await vault.unfundedYieldUsdt(user.address)).to.equal(floor);

    await usdt.mint(user.address, floor);
    await vault.connect(user).fundReserve(floor, 0);
    await vault.processPayouts([user.address]);
    expect(await vault.unfundedYieldUsdt(user.address)).to.equal(0n);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(floor);
  });

  it("solvency includes accumulated unfundedYield", async function () {
    await register(referrer);
    await register(user);
    const helperMonday = nextUtcDay(await latestTs(), 0);
    const monday = helperMonday + 7 * DAY;
    const floor = (MIN_USDT * 75n) / 10_000n;
    await seedCoverageUsdt("4.5");
    await nextTxAt(helperMonday);
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);
    const start = Number((await vault.userStakes(user.address, 0)).startTime);

    // The helper's six due slots drain the coverage seed before the tested first slot.
    await nextTxAt(start + DAY);
    await vault.accrueYield(referrer.address);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);
    expect(await vault.reserveFundUsdt()).to.equal(0n);

    await vault.accrueYield(user.address);
    expect(await vault.unfundedYieldUsdt(user.address)).to.equal(floor);
    expect(await vault.totalUnfundedYieldUsdt()).to.equal(floor);

    const [, usdtLiabilitiesBefore, , , solventBefore] = await vault.getSolvencyStatus();
    expect(solventBefore).to.equal(false);
    expect(usdtLiabilitiesBefore).to.be.gte(
      (await vault.totalUsdtPrincipal()) + (await vault.totalPendingYieldUsdt()) + floor
    );

    await usdt.mint(user.address, floor);
    await vault.connect(user).fundReserve(floor, 0);
    await vault.processPayouts([user.address]);

    expect(await vault.unfundedYieldUsdt(user.address)).to.equal(0n);
    expect(await vault.totalUnfundedYieldUsdt()).to.equal(0n);
    expect(await vault.pendingYieldUsdt(user.address)).to.equal(floor);
    const [, , , , solventAfter] = await vault.getSolvencyStatus();
    expect(solventAfter).to.equal(true);
  });

  it("counts business-day slots from the deposit weekday and stores N", async function () {
    const ranges = [
      [40n * BigInt(DAY), 28n, 30n],
      [55n * BigInt(DAY), 39n, 41n],
      [70n * BigInt(DAY), 49n, 51n],
      [85n * BigInt(DAY), 60n, 62n],
      [90n * BigInt(DAY), 64n, 65n],
      [100n * BigInt(DAY), 70n, 73n],
      [110n * BigInt(DAY), 78n, 80n],
      [130n * BigInt(DAY), 92n, 94n],
      [360n * BigInt(DAY), 256n, 259n],
    ];
    let cursor = await latestTs();
    for (let weekday = 0; weekday < 7; weekday++) {
      const start = nextUtcDay(cursor, weekday);
      cursor = start;
      for (const [duration, low, high] of ranges) {
        const n = await vault.previewSlots(start, duration);
        expect(n).to.be.gte(low);
        expect(n).to.be.lte(high);
      }
    }
    const friday = nextUtcDay(cursor, 4);
    expect(await vault.previewSlots(friday, BigInt(DAY))).to.equal(0n);
    expect(await vault.previewSlots(friday, 3n * BigInt(DAY))).to.equal(1n);
    const monday = nextUtcDay(friday, 0);
    expect(await vault.previewSlots(monday, BigInt(DAY))).to.equal(1n);

    await register(user);
    await seedCoverageUsdt("3");
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);
    const stored = await vault.userStakes(user.address, 0);
    expect(stored.slotCount).to.equal(await vault.previewSlots(stored.startTime, 40n * BigInt(DAY)));
    await nextTxAt(monday + 4 * DAY);
    await vault.accrueYield(user.address);
    expect((await vault.userStakes(user.address, 0)).paidSlots).to.equal(4);
  });

  async function payoutSum(account) {
    const events = await vault.queryFilter(vault.filters.AutoPayout(account));
    let sum = 0n;
    for (const ev of events) if (ev.args.isBnb) sum += ev.args.amount;
    return sum;
  }

  it("pays BNB plans 6-8 as principal plus profit, with no separate end principal", async function () {
    await register(user);
    const cases = [
      [6, 1n, 90, 200n, 5n],
      [7, 30n, 110, 240n, 40n],
      [8, 250n, 130, 280n, 500n],
    ];
    for (const [planId, amountEth, days, minBps, reserveEth] of cases) {
      const reserve = ethers.parseEther(reserveEth.toString());
      const amount = ethers.parseEther(amountEth.toString());
      await vault.connect(user).fundReserve(0, reserve, { value: reserve });
      const before = await payoutSum(user.address);
      await vault.connect(user).depositBNB(planId, { value: amount });
      const index = Number(await vault.stakeCount(user.address)) - 1;
      const opened = await vault.userStakes(user.address, index);
      const n = opened.slotCount;
      expect(minBps * n).to.be.gt(10_000n);
      await nextTxAt(Number(opened.startTime) + Number(days) * DAY);
      for (let i = 0; i < 4; i++) await vault.processPayouts([user.address]);
      const closed = await vault.userStakes(user.address, index);
      expect(closed.active).to.equal(false);
      expect(closed.principalPaid).to.equal(amount);
      const gross = (amount * minBps * n) / 10_000n;
      expect((await payoutSum(user.address)) - before).to.equal(gross);
      expect(gross).to.be.gt(amount);
    }
    expect(await vault.totalBnbPrincipal()).to.equal(0n);
  });

  it("pays the BNB principal slice when the yield pool and the reserve are empty", async function () {
    await register(referrer);
    await register(user);
    const amount = ethers.parseEther("1");
    const helperMonday = nextUtcDay(await latestTs(), 0);
    const monday = helperMonday + 7 * DAY;
    const plan = await vault.plans(6);
    const slots = await vault.previewSlots(helperMonday, plan.duration);
    const newLoad = (amount * plan.dailyMinBps) / 10_000n - amount / slots;
    const seed = newLoad * 6n;
    await vault.connect(user).fundReserve(0, seed, { value: seed });
    await nextTxAt(helperMonday);
    await vault.connect(referrer).depositBNB(6, { value: amount });
    await nextTxAt(monday);
    await vault.connect(user).depositBNB(6, { value: amount });
    const opened = await vault.userStakes(user.address, 0);

    // The helper's six due slots drain the coverage seed before the tested first slot.
    await nextTxAt(monday + DAY);
    await vault.accrueYield(referrer.address);
    expect(await vault.protocolRevenuePoolBnb()).to.equal(0n);
    expect(await vault.reserveFundBnb()).to.equal(0n);

    await vault.processPayouts([user.address]);
    const principalPart = amount / opened.slotCount;
    expect(await payoutSum(user.address)).to.equal(principalPart);
    expect(await vault.activeStakeBnb(user.address)).to.equal(amount - principalPart);
    expect(await vault.unfundedYieldBnb(user.address)).to.be.gt(0n);
  });

  it("returns the unpaid BNB principal, minus the penalty, on a mid-term exit", async function () {
    await register(user);
    await vault.connect(user).fundReserve(0, ethers.parseEther("5"), { value: ethers.parseEther("5") });
    const amount = ethers.parseEther("1");
    await vault.connect(user).depositBNB(6, { value: amount });
    const opened = await vault.userStakes(user.address, 0);
    await nextTxAt(Number(opened.startTime) + 14 * DAY);
    await vault.processPayouts([user.address]);
    const mid = await vault.userStakes(user.address, 0);
    expect(mid.principalPaid).to.be.gt(0n);
    expect(mid.active).to.equal(true);
    const before = await ethers.provider.getBalance(user.address);
    const tx = await vault.connect(user).emergencyWithdraw(0);
    const receipt = await tx.wait();
    const gas = receipt.gasUsed * receipt.gasPrice;
    const remaining = amount - mid.principalPaid;
    const refund = remaining - (remaining * 200n) / 10_000n;
    expect((await ethers.provider.getBalance(user.address)) - before + gas).to.equal(refund);
    expect((await vault.userStakes(user.address, 0)).active).to.equal(false);
  });

  it("holds Long yield until day 360 and then pays principal and yield with no 5 USDT gate", async function () {
    await register(user);
    const amount = ethers.parseUnits("5000", 18);
    await usdt.mint(user.address, amount + ethers.parseUnits("200000", 18));
    await vault.connect(user).fundReserve(ethers.parseUnits("200000", 18), 0);
    await vault.connect(user).deposit(9, amount);
    const opened = await vault.userStakes(user.address, 0);
    const before = await usdt.balanceOf(user.address);
    await nextTxAt(Number(opened.startTime) + 359 * DAY);
    await vault.processPayouts([user.address]);
    expect(await usdt.balanceOf(user.address)).to.equal(before);
    expect((await vault.userStakes(user.address, 0)).lockedYield).to.be.gt(0n);
    expect((await vault.userStakes(user.address, 0)).active).to.equal(true);

    await nextTxAt(Number(opened.startTime) + 360 * DAY);
    for (let i = 0; i < 8; i++) await vault.processPayouts([user.address]);
    const closed = await vault.userStakes(user.address, 0);
    expect(closed.active).to.equal(false);
    expect(closed.paidSlots).to.equal(closed.slotCount);
    const locked = (amount * 310n * closed.slotCount) / 10_000n;
    expect(await usdt.balanceOf(user.address)).to.equal(before + amount + locked);
  });

  it("returns matured USDT principal from processPayouts, eight stakes at a time", async function () {
    await register(user);
    await seedCoverageUsdt("100");
    for (let i = 0; i < 9; i++) await vault.connect(user).deposit(1, MIN_USDT);
    const start = Number((await vault.userStakes(user.address, 8)).startTime);
    await nextTxAt(start + 40 * DAY);
    const before = await usdt.balanceOf(user.address);
    await vault.processPayouts([user.address]);
    // Eight principal slices are back, plus whatever yield the seeded reserve could fund.
    expect(await usdt.balanceOf(user.address)).to.be.gte(before + MIN_USDT * 8n);
    expect(await vault.stakeCount(user.address)).to.equal(9n);
    let active = 0;
    for (let i = 0; i < 9; i++) if ((await vault.userStakes(user.address, i)).active) active++;
    expect(active).to.equal(1);
    // The accrual scan stopped after eight stakes and left the cursor at the next one.
    expect(await vault.lastProcessedIndex(user.address)).to.equal(8n);
    await vault.connect(user).closeStake(8);
    expect((await vault.userStakes(user.address, 8)).active).to.equal(false);
  });

  it("ALT-04: _closeMatured scans bounded records per call with cursor", async function () {
    await register(user);
    await seedCoverageUsdt("100000");
    const total = 12;
    const remaining = 4;
    for (let i = 0; i < total; i++) await vault.connect(user).deposit(1, MIN_USDT);
    const start = Number((await vault.userStakes(user.address, 0)).startTime);

    // Mature all stakes, settle the first eight, then close them individually so indices 0..7
    // are inactive records that the scanner has to skip over.
    await nextTxAt(start + 40 * DAY);
    await vault.connect(referrer).accrueYield(user.address);
    for (let i = 0; i < total - remaining; i++) await vault.connect(user).closeStake(i);

    // Advance one UTC day and settle indices 8..11 with the accrual cursor.
    await nextTxAt(start + 41 * DAY);
    await vault.connect(referrer).accrueYield(user.address);

    // First payout pass: _closeMatured starts at index 0, scans at most eight inactive records
    // and must not touch the four matured active stakes at 8..11.
    await vault.processPayouts([user.address]);
    let active = 0;
    for (let i = 0; i < total; i++) if ((await vault.userStakes(user.address, i)).active) active++;
    expect(active).to.equal(remaining);

    // Second call resumes from the cursor at index 8 and closes them.
    await vault.processPayouts([user.address]);
    active = 0;
    for (let i = 0; i < total; i++) if ((await vault.userStakes(user.address, i)).active) active++;
    expect(active).to.equal(0);
  });

  it("rejects a parent who has never deposited and still counts thirty uplines", async function () {
    await register(referrer);
    await expect(vault.connect(user).joinNetwork(referrer.address)).to.be.revertedWithCustomError(
      vault,
      "NotRegistered"
    );
    await seedCoverageUsdt("50000");

    const root = ethers.Wallet.createRandom().connect(ethers.provider);
    const chain = [root];
    for (let i = 0; i < 29; i++) chain.push(ethers.Wallet.createRandom().connect(ethers.provider));
    for (const w of chain) {
      await user.sendTransaction({ to: w.address, value: ethers.parseEther("0.2") });
      await usdt.mint(w.address, MIN_USDT);
      await usdt.connect(w).approve(vaultAddr, ethers.MaxUint256);
    }
    await vault.connect(root).joinNetwork(ZERO);
    await vault.connect(root).deposit(1, MIN_USDT);
    for (let i = 1; i < chain.length; i++) {
      await vault.connect(chain[i]).joinNetwork(chain[i - 1].address);
      await vault.connect(chain[i]).deposit(1, MIN_USDT);
    }
    const leaf = chain[chain.length - 1];
    await usdt.mint(leaf.address, MIN_USDT);
    const before = await vault.structuralTurnover(root.address);
    const tx = await vault.connect(leaf).deposit(1, MIN_USDT);
    const receipt = await tx.wait();
    expect(await vault.structuralTurnover(root.address)).to.equal(before + MIN_USDT);
    expect(await vault.structuralTurnover(leaf.address)).to.equal(0n);
    expect(receipt.gasUsed).to.be.lt(3_000_000n);
    expect(await vault.levelRate(11, 30)).to.equal(20n);
    expect(await vault.MIN_COVERAGE_DAYS()).to.equal(3n);
  });

  it("books weekend profit into the reserve and reports coverage", async function () {
    const saturday = nextUtcDay(await latestTs(), 5);
    await nextTxAt(saturday);
    const amount = ethers.parseUnits("1000", 18);
    await vault.connect(bot).reportExternalProfit(amount, 0);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);
    expect(await vault.reserveFundUsdt()).to.equal(amount);

    await register(user);
    await vault.connect(user).deposit(1, MIN_USDT);
    const load = (MIN_USDT * 75n) / 10_000n;
    expect(await vault.coverageDays(usdtAddr)).to.equal(amount / load);
    expect(await vault.MIN_COVERAGE_DAYS()).to.equal(3n);
  });

  it("pays a stale-price BNB principal slice and flushes the last slot without the oracle", async function () {
    await register(referrer);
    await register(user);
    const amount = ethers.parseEther("1");
    const helperMonday = nextUtcDay(await latestTs(), 0);
    const monday = helperMonday + 7 * DAY;
    const plan = await vault.plans(6);
    const slots = await vault.previewSlots(helperMonday, plan.duration);
    const newLoad = (amount * plan.dailyMinBps) / 10_000n - amount / slots;
    const seed = newLoad * 6n;
    await vault.connect(user).fundReserve(0, seed, { value: seed });
    await nextTxAt(helperMonday);
    await vault.connect(referrer).depositBNB(6, { value: amount });
    await nextTxAt(monday);
    await vault.connect(user).depositBNB(6, { value: amount });
    const opened = await vault.userStakes(user.address, 0);

    await priceFeed.setRound(1, 600e8, 0, 1, 1);
    // The helper's six due slots drain the coverage seed before the tested first slot.
    await nextTxAt(monday + DAY);
    await vault.accrueYield(referrer.address);
    expect(await vault.protocolRevenuePoolBnb()).to.equal(0n);
    expect(await vault.reserveFundBnb()).to.equal(0n);

    await vault.processPayouts([user.address]);
    const principalPart = amount / opened.slotCount;
    expect(await payoutSum(user.address)).to.equal(principalPart);
    expect(await vault.pendingYieldBnb(user.address)).to.equal(0n);
  });

  it("processes 50 referrals in batches without hitting gas limit", async function () {
    this.timeout(180000);
    await register(referrer);
    await seedCoverageUsdt("500");
    await vault.connect(referrer).deposit(1, MIN_USDT);
    const bonus = (MIN_USDT * 500n) / 10_000n;
    for (let i = 0; i < 50; i++) {
      const wallet = ethers.Wallet.createRandom().connect(ethers.provider);
      await user.sendTransaction({ to: wallet.address, value: ethers.parseEther("0.05") });
      await usdt.mint(wallet.address, MIN_USDT);
      await usdt.connect(wallet).approve(vaultAddr, ethers.MaxUint256);
      await vault.connect(wallet).joinNetwork(referrer.address);
      await vault.connect(wallet).deposit(1, MIN_USDT);
    }
    await seedProfit(ethers.parseUnits("1000", 18));
    await increaseTime(8 * DAY);

    const before = await usdt.balanceOf(referrer.address);
    const first = await vault.processPayouts([referrer.address]);
    const receipt = await first.wait();
    expect(receipt.status).to.equal(1);
    const firstPay = (await usdt.balanceOf(referrer.address)) - before;
    expect(firstPay).to.be.gte(bonus * 10n);
    expect(firstPay).to.be.lt(bonus * 50n);
    expect(await vault.lastVestedIndex(referrer.address)).to.equal(10n);
    expect(await vault.pendingBonusesUsdt(referrer.address)).to.equal(0n);

    let paid = firstPay;
    for (let i = 0; i < 6; i++) {
      const mark = await usdt.balanceOf(referrer.address);
      await vault.processPayouts([referrer.address]);
      paid += (await usdt.balanceOf(referrer.address)) - mark;
    }
    expect(paid).to.be.gte(bonus * 50n);
    expect(await vault.pendingBonusesUsdt(referrer.address)).to.equal(0n);
  });

  it("rejects a deposit that leaves less than three business days of coverage", async function () {
    await register(user);
    await seedCoverageUsdt("3");
    await expect(vault.connect(user).deposit(1, MIN_USDT)).to.not.be.reverted;
    expect(await vault.coverageDays(usdtAddr)).to.equal(4n);
    // A second deposit adds 0.75 of daily load against the same 3 USDT, leaving only 2 days.
    await expect(vault.connect(user).deposit(1, MIN_USDT)).to.be.revertedWithCustomError(
      vault,
      "CoverageShortfall"
    );
    // 4.5+ fundable USDT is required for two deposits: 3 * (0.75 + 0.75).
    await seedCoverageUsdt("2");
    await expect(vault.connect(user).deposit(1, MIN_USDT)).to.not.be.reverted;
    expect(await vault.coverageDays(usdtAddr)).to.equal(3n);
  });

  it("rejects the first deposit when coverage is below three business days", async function () {
    await register(user);
    await expect(vault.connect(user).deposit(1, MIN_USDT)).to.be.revertedWithCustomError(
      vault,
      "CoverageShortfall"
    );
    await seedCoverageUsdt("2.24");
    await expect(vault.connect(user).deposit(1, MIN_USDT)).to.be.revertedWithCustomError(
      vault,
      "CoverageShortfall"
    );
    await seedCoverageUsdt("0.01");
    await expect(vault.connect(user).deposit(1, MIN_USDT)).to.not.be.reverted;
  });

  it("reports solvency from liquid plus supplied assets against every obligation", async function () {
    await register(user);
    await seedProfit(ethers.parseUnits("50", 18));
    await vault.connect(user).deposit(1, MIN_USDT);
    const [usdtAssets, usdtLiabilities, bnbAssets, bnbLiabilities, solvent] =
      await vault.getSolvencyStatus();
    expect(solvent).to.equal(true);
    expect(usdtAssets).to.be.gte(usdtLiabilities);
    expect(usdtLiabilities).to.be.gte(MIN_USDT);
    expect(bnbAssets).to.equal(0n);
    expect(bnbLiabilities).to.equal(0n);
  });

  it("ALT-03: getActualSolvency compares actual Aave balance with booked", async function () {
    await register(user);
    await seedCoverageUsdt("1000");
    await vault.connect(user).deposit(1, MIN_USDT);
    await vault.connect(user).fundReserve(0, ethers.parseEther("5"), { value: ethers.parseEther("5") });
    await vault.connect(user).depositBNB(6, { value: ethers.parseEther("1") });

    const matched = await vault.getActualSolvency();
    expect(matched.usdtSuppliedActual).to.equal(matched.usdtSuppliedBooked);
    expect(matched.bnbSuppliedActual).to.equal(matched.bnbSuppliedBooked);
    expect(matched.usdtDelta).to.equal(0n);
    expect(matched.bnbDelta).to.equal(0n);
    expect(matched.usdtSuppliedBooked).to.equal(
      (await vault.principalInYieldUsdt()) + (await vault.reserveFundUsdt())
    );
    expect(matched.bnbSuppliedBooked).to.equal(
      (await vault.principalInYieldBnb()) + (await vault.reserveFundBnb())
    );
    expect(matched.liquidUsdt).to.equal(
      (await vault.liquidBufferUsdt()) + (await vault.protocolRevenuePoolUsdt())
    );
    expect(matched.liquidBnb).to.equal(
      (await vault.liquidBufferBnb()) + (await vault.protocolRevenuePoolBnb())
    );

    // Simulate Aave interest that the vault has not booked yet.
    const drift = ethers.parseUnits("3", 18);
    await usdt.mint(await yieldSource.getAddress(), drift);
    await yieldSource.accrueInterest(usdtAddr, vaultAddr, drift);
    const mismatched = await vault.getActualSolvency();
    expect(mismatched.usdtDelta).to.equal(drift);
    expect(mismatched.usdtSuppliedActual - mismatched.usdtSuppliedBooked).to.equal(drift);
    expect(mismatched.bnbDelta).to.equal(0n);
  });

  it("ALT-06: liquidCoverageDays excludes the Aave reserve", async function () {
    await register(user);
    await seedCoverageUsdt("100");
    await seedProfit(ethers.parseUnits("40", 18));
    await vault.connect(user).deposit(1, MIN_USDT);

    const load = (MIN_USDT * 75n) / 10_000n;
    const pool = await vault.protocolRevenuePoolUsdt();
    const reserve = await vault.reserveFundUsdt();
    const accounting = await vault.coverageDays(usdtAddr);
    const liquid = await vault.liquidCoverageDays(usdtAddr);
    expect(accounting).to.equal((pool + reserve) / load);
    expect(liquid).to.equal(pool / load);
    expect(liquid).to.be.lte(accounting);
    expect(accounting).to.be.gte(3n);
  });

  it("takes the exit penalty as the greater of 2% and the referral already paid", async function () {
    await register(referrer);
    await seedCoverageUsdt();
    await vault.connect(referrer).deposit(1, MIN_USDT);
    await register(user, referrer.address);
    await vault.connect(user).deposit(1, MIN_USDT);
    // Nothing has been paid yet, so the 2% floor applies.
    expect(await vault.getExitPenalty(user.address, 0)).to.equal((MIN_USDT * 200n) / 10_000n);

    await seedProfit(ethers.parseUnits("1000", 18));
    await increaseTime(8 * DAY);
    await vault.processPayouts([referrer.address]);
    // The paid referral (5% at level 1) now exceeds 2% and becomes the exit penalty.
    const paidBonus = (MIN_USDT * 500n) / 10_000n;
    expect(await vault.getExitPenalty(user.address, 0)).to.equal(paidBonus);
  });

  it("harvest moves only interest above principal and reserve into the pool", async function () {
    await register(user);
    await seedCoverageUsdt("3");
    await vault.connect(user).deposit(1, MIN_USDT);
    const supplied = await vault.principalInYieldUsdt();
    expect(supplied).to.be.gt(0n);

    const interest = ethers.parseUnits("7", 18);
    await usdt.mint(await yieldSource.getAddress(), interest);
    await yieldSource.accrueInterest(usdtAddr, vaultAddr, interest);

    const poolBefore = await vault.protocolRevenuePoolUsdt();
    await expect(vault.harvest())
      .to.emit(vault, "Harvested")
      .withArgs(usdtAddr, interest, false);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(poolBefore + interest);
    // Tracked principal is untouched.
    expect(await vault.principalInYieldUsdt()).to.equal(supplied);
    // Harvesting twice finds nothing new.
    await expect(vault.harvest()).to.not.emit(vault, "Harvested");
  });

  it("rejects external targets that are not contracts and a deployer as botManager", async function () {
    const args = [
      manager.address,
      [bot.address],
      usdtAddr,
      wbnbAddr,
      await yieldSource.getAddress(),
      await priceFeed.getAddress(),
      relayAddr,
    ];
    await expect(vaultFactory.deploy(...args.slice(0, 5), user.address, relayAddr)).to.be.revertedWithCustomError(
      vault,
      "NotAContract"
    );
    const deployer = (await ethers.getSigners())[0];
    await expect(
      vaultFactory
        .connect(deployer)
        .deploy(
          deployer.address,
          [bot.address],
          usdtAddr,
          wbnbAddr,
          await yieldSource.getAddress(),
          await priceFeed.getAddress(),
          relayAddr
        )
    ).to.be.revertedWithCustomError(vault, "InvalidAddress");
  });
});
