# Security Notes for Depositors

This is the short version. The full review, with code references and proof-of-concept tests, is in [`AUDIT.md`](./AUDIT.md).

## Scope of Review

This review covers the Solidity source of `AltexeraSecureVault.sol` and its linked libraries at a single commit: custody paths, privileged roles, oracle handling, accounting integrity, settlement logic, and the arithmetic of the plan parameters.

The mathematical yield accrual and settlement logic has been verified; however, the economic viability of the yield model itself is outside the scope of this self-published review. The review confirms that the contract calculates and distributes yield as programmed — it does not assess whether the inflows required to fund the advertised rates will materialise.

## What the code guarantees

- **No admin can withdraw your funds.** There is no owner, no proxy, no sweep, and no admin withdrawal. Funds leave the vault only to the stake owner: on maturity, through daily payouts, or on an early exit.
- **Bots can add money, not take it.** A whitelisted bot can run same-asset arbitrage, which must increase the vault's balance or it reverts, and it can send in profit. It cannot name a recipient or touch principal.
- **`botManager` cannot touch funds.** It can add or remove bots and block addresses from *new* deposits. It cannot block an exit.
- **Principal is ring-fenced.** Yield and referral bonuses are paid only from the revenue pool and the reserve, never from other users' principal.

## What the code does *not* guarantee

### 1. That the vault was deployed honestly
80% of every deposit goes to the `YIELD_SOURCE` address set at deployment. Before depositing, check on BscScan that:
- the vault **and its three linked libraries** (`YieldEngine`, `SlotBook`, `SlotCalendar`) are verified and match this repository;
- `YIELD_SOURCE()` is the Aave V3 BNB Pool listed at <https://aave.com/docs/resources/addresses>;
- `USDT()` is `0x55d398326f99059fF775485246999027B3197955` and `WBNB()` is `0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c`;
- `botManager()` is a contract address you trust (production recommendation: a multisig). The contract does not verify that it is a multisig.

If any of these do not match, the non-custodial claim does not hold.

### 2. That an exit always settles
If Aave cannot pay out (a market at 100% utilisation, or a pause), `closeStake`, `processPayouts`, and `emergencyWithdraw` no longer revert. They pay what liquidity exists — the 20% buffer first — and record the remainder in `pendingPrincipalDebt` (or `pendingPrincipalDebtBnb`). The deferred amount is released by the permissionless `claimPendingPrincipal()` once liquidity returns. Your principal is not lost, but the deferred part cannot be paid until Aave resumes.

### 3. Any yield at all
Every daily rate is a **band**. The floor is paid only if the pool plus the reserve can cover it. Otherwise the gap is recorded as `unfundedYield`, an IOU that is paid only if more money arrives. `awaitingUsdt()` / `awaitingBnb()` **do not include** this IOU.

The pool is filled only by what bots report as profit. The contract cannot verify where that money comes from. Advertised floors range from about 190% to over 800% a year (simple). Treat them as targets, not as returns.

## Early exit costs more than 2%

`emergencyWithdraw` returns your principal minus a penalty. The penalty is **2%, or the total referral bonus already paid to your uplines on that deposit, whichever is larger**. Depending on your uplines' ranks, that referral total can be **11% to 55%** of your deposit — the 11–55% figure is the sum of referral credits, while the penalty itself is `max(2%, referral already paid)`. Unpaid yield, and all locked yield on Long plans, is forfeited.

Referral credits wait 7 days before they can be paid. An exit within those 7 days cancels them and costs only 2%.

**Liquidity caveat.** If the liquid buffer is empty and the yield source cannot release cash, the penalty is not skipped. It is withheld from the deferred principal: `pendingPrincipalDebt` is reduced by the unpaid penalty and the protocol pool is credited the same amount, so the total you can claim is still principal minus penalty. If liquidity never returns, the deferred part remains unpaid regardless of the penalty.

## If Chainlink is stale

BNB deposits revert when the BNB/USD feed is older than one hour. BNB principal slices are still paid. USDT is unaffected.

---

## Checklist before depositing

- [ ] The vault address comes from a source you trust, and it is verified on BscScan together with its libraries.
- [ ] `YIELD_SOURCE()` is the real Aave V3 Pool.
- [ ] You have read the plan's term, minimum, maximum, and band.
- [ ] You can afford to have the principal locked for the whole term.
- [ ] You understand that the early-exit penalty can be far above 2%.
- [ ] You are not counting on the yield.
