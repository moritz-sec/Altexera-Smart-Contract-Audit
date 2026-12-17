const { expect } = require("chai");
const { ethers } = require("hardhat");

const DAY = 24 * 60 * 60;
const ZERO = ethers.ZeroAddress;
const MIN_USDT = ethers.parseUnits("100", 18);

function usd(value) {
  return ethers.parseUnits(value, 18);
}

async function increaseTime(seconds) {
  await ethers.provider.send("evm_increaseTime", [seconds]);
  await ethers.provider.send("evm_mine", []);
}

async function nextTxAt(ts) {
  await ethers.provider.send("evm_setNextBlockTimestamp", [ts]);
}

describe("Settlement regressions — turnover, partial vesting, penalty booking", function () {
  let vault, usdt, yieldSource;
  let manager, bot, alice, bob, carol, dave;
  let vaultAddr, usdtAddr, wbnbAddr, relayAddr;

  beforeEach(async function () {
    [, manager, bot, alice, bob, carol, dave] = await ethers.getSigners();

    usdt = await (await ethers.getContractFactory("MockERC20")).deploy();
    usdtAddr = await usdt.getAddress();

    const wbnb = await (await ethers.getContractFactory("MockWBNB")).deploy();
    wbnbAddr = await wbnb.getAddress();

    yieldSource = await (await ethers.getContractFactory("LimitedYieldSource")).deploy();
    const priceFeed = await (await ethers.getContractFactory("MockPriceFeed")).deploy();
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

    for (const account of [manager, bot, alice, bob, carol, dave]) {
      await usdt.mint(account.address, usd("2000000"));
      await usdt.connect(account).approve(vaultAddr, ethers.MaxUint256);
    }
  });

  async function register(account, parent = ZERO) {
    await vault.connect(account).joinNetwork(parent);
  }

  async function seedReserve(account, human) {
    await vault.connect(account).fundReserve(usd(human), 0);
  }

  it("R-1: an early exit reverses the turnover a wash deposit added to the upline", async function () {
    await register(alice);
    await seedReserve(alice, "20000");
    await vault.connect(alice).deposit(1, MIN_USDT);
    await register(bob, alice.address);

    const wash = usd("250000");
    for (let i = 0; i < 4; i++) {
      await vault.connect(bob).deposit(4, wash);
      expect(await vault.structuralTurnover(alice.address)).to.equal(wash);
      expect(await vault.rankOf(alice.address)).to.be.gt(0n);

      await vault.connect(bob).emergencyWithdraw(i);
      expect(await vault.structuralTurnover(alice.address)).to.equal(0n);
      expect(await vault.rankOf(alice.address)).to.equal(0n);
    }

    // A normal close at maturity keeps the volume that the stake added.
    await vault.connect(bob).deposit(4, wash);
    expect(await vault.structuralTurnover(alice.address)).to.equal(wash);
    const opened = await vault.userStakes(bob.address, 4);
    await nextTxAt(Number(opened.startTime) + 86 * DAY);
    await vault.connect(bob).closeStake(4);
    expect(await vault.structuralTurnover(alice.address)).to.equal(wash);
    expect(await vault.rankOf(alice.address)).to.be.gt(0n);
  });

  it("R-2: a partially vested referral is split and the remainder is paid later", async function () {
    // Alice is a partner with no active stake of her own, so processing her pays bonuses only.
    await register(alice);
    await seedReserve(alice, "10000");
    await vault.connect(alice).deposit(1, MIN_USDT);
    await vault.connect(alice).emergencyWithdraw(0);

    // A first downline deposit lifts Alice to rank 1 (6% on level 1).
    await register(bob, alice.address);
    await vault.connect(bob).deposit(3, usd("25000"));
    await increaseTime(7 * DAY + 60);
    await vault.processPayouts([alice.address]);

    // 6% of 50,000 = 3,000 escrowed for Alice.
    await register(carol, alice.address);
    await vault.connect(carol).deposit(4, usd("50000"));
    const stakeId = (await vault.userStakes(carol.address, 0)).bonusId;
    expect(await vault.escrowedBonusesUsdt(alice.address, stakeId)).to.equal(usd("3000"));

    await increaseTime(7 * DAY + 60);
    const before = await usdt.balanceOf(alice.address);

    // Only 1,000 can be drawn, so the credit is split into a paid part and an escrow remainder.
    await yieldSource.setWithdrawCap(usd("1000"));
    await vault.processPayouts([alice.address]);
    expect(await usdt.balanceOf(alice.address)).to.equal(before + usd("1000"));
    expect(await vault.pendingBonusesUsdt(alice.address)).to.equal(0n);
    expect(await vault.escrowedBonusesUsdt(alice.address, stakeId)).to.equal(usd("2000"));

    await yieldSource.setWithdrawCap(ethers.MaxUint256);
    for (let i = 0; i < 3; i++) await vault.processPayouts([alice.address]);

    expect(await usdt.balanceOf(alice.address)).to.equal(before + usd("3000"));
    expect(await vault.pendingBonusesUsdt(alice.address)).to.equal(0n);
    expect(await vault.totalPendingBonusesUsdt()).to.equal(0n);
    expect(await vault.escrowedBonusesUsdt(alice.address, stakeId)).to.equal(0n);
  });

  it("R-3: with an empty buffer the penalty is taken from the deferred principal", async function () {
    // Alice is the upline. Keep her stake inactive so processing her accrues no yield.
    await register(alice);
    await seedReserve(alice, "20000");
    await vault.connect(alice).deposit(1, MIN_USDT);
    await vault.connect(alice).emergencyWithdraw(0);

    // A helper deposit lifts Alice to rank 1, so Carol's 50,000 deposit pays a 3,000 referral.
    await register(bob, alice.address);
    await vault.connect(bob).deposit(3, usd("25000"));
    await increaseTime(7 * DAY + 60);
    await vault.processPayouts([alice.address]);

    await register(carol, alice.address);
    await vault.connect(carol).deposit(4, usd("50000"));
    await increaseTime(7 * DAY + 60);
    // The referral must be paid before the exit, so the penalty equals 3,000 rather than 2%.
    await vault.processPayouts([alice.address]);

    // Dave drains the liquid buffer to exactly zero with a full early exit.
    await register(dave);
    await vault.connect(dave).deposit(3, usd("25000"));
    await vault.connect(dave).emergencyWithdraw(0);
    expect(await vault.liquidBufferUsdt()).to.equal(0n);

    // Settle Carol's due yield while the source is still live, so the revenue pool starts at zero.
    await vault.processPayouts([carol.address]);
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(0n);

    const poolBefore = await vault.protocolRevenuePoolUsdt();
    const carolBefore = await usdt.balanceOf(carol.address);
    await yieldSource.setPaused(true);
    await vault.connect(carol).emergencyWithdraw(0);

    // Nothing was released, so the 3,000 penalty is withheld from the principal debt instead.
    expect(await vault.liquidBufferUsdt()).to.equal(0n);
    expect(await usdt.balanceOf(carol.address)).to.equal(carolBefore);
    expect(await vault.pendingPrincipalDebt(carol.address)).to.equal(usd("47000"));
    expect(await vault.protocolRevenuePoolUsdt()).to.equal(poolBefore + usd("3000"));

    // The user's total is base - penalty: 47,000 after the claim, 3,000 to the pool.
    await yieldSource.setPaused(false);
    const before = await usdt.balanceOf(carol.address);
    await vault.connect(carol).claimPendingPrincipal();
    expect((await usdt.balanceOf(carol.address)) - before).to.equal(usd("47000"));
    expect(await vault.pendingPrincipalDebt(carol.address)).to.equal(0n);
  });
});
