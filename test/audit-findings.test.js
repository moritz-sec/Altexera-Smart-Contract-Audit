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

describe("Audit PoC — independent review findings", function () {
  let vault, usdt, yieldSource, priceFeed;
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
    vault = await (
      await ethers.getContractFactory("AltexeraSecureVault", {
        libraries: { YieldEngine: await engine.getAddress() },
      })
    ).deploy(
      manager.address,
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

  async function bonusOf(account, index = 0) {
    return (await vault.userStakes(account, index)).bonusId;
  }
  async function strandedExtraUsdt() {
    const [liquid] = await vault.usdtBuckets();
    return (
      liquid -
      (await vault.liquidBufferUsdt()) -
      (await vault.protocolRevenuePoolUsdt()) -
      (await vault.totalPendingYieldUsdt()) -
      (await vault.totalPendingBonusesUsdt())
    );
  }

  it("L-01: extra yield is not stranded for stakes that have no slot that day", async function () {
    const [, , , , , , user2] = await ethers.getSigners();
    await usdt.mint(user2.address, ethers.parseUnits("10000", 18));
    await usdt.connect(user2).approve(vaultAddr, ethers.MaxUint256);
    await register(user);
    await register(user2);
    await seedProfit(ethers.parseUnits("100000", 18));

    const monday = nextUtcDay(await latestTs(), 0);
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);
    // user2 deposits on Wednesday, before anyone has settled Tuesday's slot.
    await nextTxAt(monday + 2 * DAY + 60);
    await vault.connect(user2).deposit(2, ethers.parseUnits("3000", 18));

    // Run both terms to the end and settle everything.
    await nextTxAt(monday + 60 * DAY);
    for (let i = 0; i < 4; i++) await vault.processPayouts([user.address, user2.address]);
    expect((await vault.userStakes(user.address, 0)).active).to.equal(false);
    expect((await vault.userStakes(user2.address, 0)).active).to.equal(false);
    expect(await vault.totalUsdtPrincipal()).to.equal(0n);

    // Extra is consumed only by slots that are actually paid, so nothing is left stranded.
    const stranded = await strandedExtraUsdt();
    expect(stranded).to.equal(0n);
    expect(await vault.reservedExtraUsdt()).to.equal(0n);

    // The safety valve is callable for any past day and keeps the books balanced.
    await vault.releaseReservedExtra(Math.floor(monday / DAY));
    await vault.releaseReservedExtra(Math.floor((monday + DAY) / DAY));
    expect(await strandedExtraUsdt()).to.equal(0n);
  });

  it("L-02: one depositor that rejects BNB no longer blocks the batch", async function () {
    const attacker = await (await ethers.getContractFactory("RejectingDepositor")).deploy();
    await register(user);
    const monday = nextUtcDay(await latestTs(), 0);
    await nextTxAt(monday);
    await vault.connect(user).fundReserve(0, ethers.parseEther("0.014"), { value: ethers.parseEther("0.014") });
    await attacker.joinAndDeposit(vaultAddr, 6, { value: ethers.parseEther("1") });
    // The second BNB stake needs three days of floor coverage.
    await vault.connect(user).fundReserve(0, ethers.parseEther("1"), { value: ethers.parseEther("1") });
    await vault.connect(user).depositBNB(6, { value: ethers.parseEther("1") });

    await nextTxAt(monday + DAY + 60);
    const attackerAddr = await attacker.getAddress();
    const tx = await vault.processPayouts([attackerAddr, user.address]);
    await expect(tx).to.emit(vault, "PayoutFailed").withArgs(attackerAddr);
    // The honest user is paid in the same batch.
    expect(await vault.pendingPrincipalBnb(user.address)).to.equal(0n);
    // The bad recipient's state is untouched and can be retried later.
    expect(await vault.activeStakeBnb(attackerAddr)).to.equal(ethers.parseEther("1"));
  });

  it("I-01: the first caller of a day fixes that day's rate for every depositor", async function () {
    await register(user);
    const monday = nextUtcDay(await latestTs(), 0);
    await vault.connect(user).fundReserve(ethers.parseUnits("50", 18), 0);
    await nextTxAt(monday);
    await vault.connect(user).deposit(1, MIN_USDT);

    // Anyone settles Tuesday while the revenue pool is empty: the rate is frozen at the floor.
    const slotAt = monday + DAY;
    await nextTxAt(slotAt);
    await vault.connect(referrer).accrueYield(user.address);
    const day = BigInt(Math.floor(slotAt / DAY));
    expect(await vault.dailyRate(1, day)).to.equal(75n);

    // Profit that arrives later the same day does not change Tuesday's rate, and the public
    // accrual path refuses a second call that day so no one can repeatedly poke the rate.
    await vault.connect(bot).reportExternalProfit(ethers.parseUnits("100000", 18), 0);
    await expect(vault.accrueYield(user.address)).to.be.revertedWithCustomError(vault, "AlreadyAccruedToday");
    expect(await vault.dailyRate(1, day)).to.equal(75n);
    expect(await vault.lastAccruedDay(user.address)).to.equal(day);
  });

  it("I-02: reportExternalProfit accepts any tokens from a bot as 'profit'", async function () {
    await register(user);
    await vault.connect(user).fundReserve(ethers.parseUnits("10", 18), 0);
    await vault.connect(user).deposit(1, MIN_USDT);
    const before = await vault.protocolRevenuePoolUsdt();
    // The contract cannot tell trading profit from money that came from anywhere else.
    await seedProfit(ethers.parseUnits("1000", 18));
    expect(await vault.protocolRevenuePoolUsdt()).to.be.gt(before);
  });

  it("M-01: a paused yield source pays what liquidity exists and defers the rest", async function () {
    const ys = await (await ethers.getContractFactory("PausableYieldSource")).deploy();
    const calendar = await (await ethers.getContractFactory("SlotCalendar")).deploy();
    const slotBook = await (
      await ethers.getContractFactory("SlotBook", { libraries: { SlotCalendar: await calendar.getAddress() } })
    ).deploy();
    const engine = await (
      await ethers.getContractFactory("YieldEngine", {
        libraries: { SlotCalendar: await calendar.getAddress(), SlotBook: await slotBook.getAddress() },
      })
    ).deploy();
    const v = await (
      await ethers.getContractFactory("AltexeraSecureVault", { libraries: { YieldEngine: await engine.getAddress() } })
    ).deploy(manager.address, [bot.address], usdtAddr, wbnbAddr, await ys.getAddress(), await priceFeed.getAddress(), relayAddr);
    const vAddr = await v.getAddress();
    await usdt.connect(user).approve(vAddr, ethers.MaxUint256);
    await v.connect(user).joinNetwork(ZERO);
    const amount = ethers.parseUnits("1000", 18);
    await v.connect(user).fundReserve(ethers.parseUnits("200", 18), 0);
    await v.connect(user).deposit(1, amount);

    await ys.setPaused(true);
    // 20% sits in the vault. The exit no longer reverts: it pays the buffer, books the rest as debt.
    const buffer = (amount * 2000n) / 10_000n;
    const penalty = (amount * 200n) / 10_000n;
    await expect(v.connect(user).emergencyWithdraw(0))
      .to.emit(v, "PartialPayout")
      .withArgs(user.address, amount, buffer, false);
    const debt = await v.pendingPrincipalDebt(user.address);
    expect(debt).to.equal(amount - buffer);
    // The penalty is taken from what was actually released.
    expect(await v.protocolRevenuePoolUsdt()).to.be.gte(penalty);

    // Once the market resumes, the deferred principal is claimable.
    await ys.setPaused(false);
    const before = await usdt.balanceOf(user.address);
    await expect(v.connect(user).claimPendingPrincipal())
      .to.emit(v, "PrincipalDebtClaimed")
      .withArgs(user.address, debt, false);
    expect(await usdt.balanceOf(user.address)).to.equal(before + debt);
    expect(await v.pendingPrincipalDebt(user.address)).to.equal(0n);
  });

  it("ALT-05: partial Aave reserve withdrawal defers the shortfall instead of reverting", async function () {
    const ys = await (await ethers.getContractFactory("MockAavePool")).deploy(usdtAddr);
    const calendar = await (await ethers.getContractFactory("SlotCalendar")).deploy();
    const slotBook = await (
      await ethers.getContractFactory("SlotBook", { libraries: { SlotCalendar: await calendar.getAddress() } })
    ).deploy();
    const engine = await (
      await ethers.getContractFactory("YieldEngine", {
        libraries: { SlotCalendar: await calendar.getAddress(), SlotBook: await slotBook.getAddress() },
      })
    ).deploy();
    const v = await (
      await ethers.getContractFactory("AltexeraSecureVault", { libraries: { YieldEngine: await engine.getAddress() } })
    ).deploy(
      manager.address,
      [bot.address],
      usdtAddr,
      wbnbAddr,
      await ys.getAddress(),
      await priceFeed.getAddress(),
      relayAddr
    );
    const vAddr = await v.getAddress();
    await usdt.connect(user).approve(vAddr, ethers.MaxUint256);
    await usdt.connect(bot).approve(vAddr, ethers.MaxUint256);
    await v.connect(user).joinNetwork(ZERO);

    const monday = nextUtcDay(await latestTs(), 0);
    await nextTxAt(monday);
    const amount = ethers.parseUnits("50000", 18);
    await v.connect(user).fundReserve(ethers.parseUnits("3000", 18), 0);
    await v.connect(user).deposit(4, amount);
    await v.connect(bot).reportExternalProfit(ethers.parseUnits("500", 18), 0);

    const floor = (amount * 145n) / 10_000n; // 725 USDT daily floor
    const pool = await v.protocolRevenuePoolUsdt(); // 375 USDT (75% of the 500 profit)
    const reserveBefore = await v.reserveFundUsdt(); // 3125 USDT (3000 + 125)
    const partial = ethers.parseUnits("200", 18);

    // Leave only `partial` USDT in the Aave mock so the reserve withdrawal is filled partially.
    const ysAddr = await ys.getAddress();
    const sourceBalance = await usdt.balanceOf(ysAddr);
    expect(sourceBalance).to.be.gt(partial);
    await ys.withdraw(usdtAddr, sourceBalance - partial, manager.address);

    const start = Number((await v.userStakes(user.address, 0)).startTime);
    await nextTxAt(start + DAY);
    await expect(v.connect(user).accrueYield(user.address)).to.not.be.reverted;

    const funded = pool + partial;
    const shortfall = floor - funded;
    expect(funded).to.be.gt(0n);
    expect(shortfall).to.be.gt(0n);
    expect(await v.pendingYieldUsdt(user.address)).to.equal(funded);
    expect(await v.unfundedYieldUsdt(user.address)).to.equal(shortfall);
    expect(await v.totalUnfundedYieldUsdt()).to.equal(shortfall);
    expect((await v.userStakes(user.address, 0)).stakeUnfunded).to.equal(shortfall);
    // Only the actually received part of the reserve is written off the books.
    expect(await v.reserveFundUsdt()).to.equal(reserveBefore - partial);

    const before = await usdt.balanceOf(user.address);
    await expect(v.connect(user).processPayouts([user.address])).to.not.be.reverted;
    expect((await usdt.balanceOf(user.address)) - before).to.equal(funded);
    expect(await v.pendingYieldUsdt(user.address)).to.equal(0n);
  });
});
