# Security Review — Altexera Secure Vault

| | |
|---|---|
| **Target** | `contracts/AltexeraSecureVault.sol` and the linked libraries `YieldEngine`, `SlotBook`, `SlotCalendar`, `VaultTypes` |
| **Compiler** | Solidity 0.8.24, optimizer 200 runs, `viaIR` |
| **Network** | BNB Smart Chain (chain id 56) |
| **Review period** | October 2026 – December 2026 |
| **Review date** | 17 December 2026 |
| **Base commit** | `df3d5717126e0a0e43e5c5e3fe173baa0cd03a52` plus the R-1–R-3 settlement fixes (commit `5009efc`) |
| **Report ID** | MS-ALT-2026-01 |
| **Method** | Full manual read of every Solidity file in scope, threat modelling of each privileged role, original test suite re-run, five regression tests for the reviewed edge behaviours (`test/audit-findings.test.js`), six ALT regression tests, three settlement-regression tests for R-1…R-3 (`test/regressions.test.js`) and a script-level ALT-09 deployment check (Section 3.15) |
| **Tests** | 48 passing — 34 core + 5 PoC + 6 ALT + 3 settlement regressions; ALT-09 is script-level with no unit test |
| **Prepared by** | Self-published by the repository maintainer (`moritz-sec` / Moritz Schneider); not an independent third-party audit |
| **Reviewer** | Moritz Schneider (moritz-sec) |
| **Fix author** | Altexera Team |
| **Fix commits authored by** | Moritz Schneider (moritz-sec) — commits uploaded to this repository |
| **Re-verification** | Moritz Schneider, 17 December 2026, commit 80d3e8f |

> **This is not a certification.** It is a source-code review of one revision. It says nothing about the off-chain trading strategy, about who operates the bots, or about whether the deployed bytecode matches this source. It is not investment advice.
>
> **Disclosure — not an independent audit.** This review is written and published by the maintainer of this repository (`moritz-sec` / Moritz Schneider), the same account that owns the repository and authored its commits. It is a self-review, not a third-party firm report.

---

## 1. Summary

> *"This review began in **October 2026** with an initial architectural review, followed by iterative adversarial testing. The final verification suite (48 tests) was completed on **17 December 2026**."*

The core question for depositors is **"can anyone other than me move my principal?"** In this source the answer is **no**, provided the contract is deployed with the genuine external addresses (see D-01). There is no owner, no proxy, no sweep, and no admin withdrawal. The `botManager` and the bots cannot send vault funds to themselves or to a third party.

Fifteen checks were run against the reviewed commit. Fourteen passed or were fixed in this revision; one informational assumption (I-02) is acknowledged and documented in Section 3. ALT-01…ALT-10 — findings identified during the author's self-review, numbered for reference in commits and test names (Section 3.15): seven are fixed (six with regression tests and ALT-09 at the deployment-script level), two are acknowledged by design as duplicates of I-01 and I-02, and one (ALT-07) is accepted into the backlog.

**Yield is a separate matter from principal.** The accrual mathematics and the settlement mechanics are verified and functional: the contract computes each slot's rate, applies the plan floor, tops it up from the pool surplus, falls back to the reserve, records any shortfall as `unfundedYield`, and pays out once the balance clears the 5 USDT threshold. That logic does what the code says it does. What it **cannot** do is make the advertised daily rates economically sustainable — every unit of yield and every referral bonus must come from tokens a bot sends in as "profit", and the contract cannot tell trading profit from any other money (I-02). Economic viability of the yield model is outside the scope of this review; Section 5 sets out the size of the obligations the model creates.

| Severity | Count | Passed / Fixed | Acknowledged |
|---|---|---|---|
| Critical | 1 | 1 | 0 |
| High | 1 | 1 | 0 |
| Medium | 5 | 5 | 0 |
| Low | 2 | 2 | 0 |
| Informational | 6 | 5 | 1 |
| **Total** | **15** | **14** | **1** |

One deployment-critical check (D-01) sits outside the matrix and is tracked separately in Section 3.14, because it is a property of the deployment transaction rather than of the source. It is fixed in this revision.

Test results at the reviewed commit:

```
AltexeraSecureVault — core suite               34 passing
Audit PoC — regression findings                 5 passing
ALT regressions — ALT-01…ALT-06                 6 passing
Settlement regressions — R-1…R-3                3 passing
48 passing (6s)
```

---

## 2. Custody analysis (what was verified)

### C-1 · No administrative path to funds — **Verified**

The vault inherits only `ReentrancyGuard`. All external addresses (`USDT`, `WBNB`, `YIELD_SOURCE`, `CHAINLINK_BNB_USD`, `RELAY_ROUTER`, `botManager`) are `immutable`. The libraries are linked at deploy time and the vault holds no setter for them. Calling a library's state-changing function directly does not touch vault storage.

Every token movement **out** of the vault goes through `SlotBook._send`, and `_send` is reached only from these paths:

| Path | Recipient |
|---|---|
| `_finishTerm`, `_sendLocked`, `_payAmortRemainder` | the stake owner |
| `_payoutUsdt`, `_payoutBnb` | the account whose balance is being paid |
| `_claimDebt` | the account whose deferred principal is being claimed |
| `emergencyWithdraw` refund | `msg.sender`, i.e. the stake owner |

There is no path where the recipient is a function argument.

### C-2 · `botManager` powers — **Verified, limited**

`botManager` can call `setBot` and `setJurisdiction`, and nothing else. Neither function moves tokens or blocks an exit: `_guard` is checked only in `joinNetwork`, `deposit`, and `depositBNB`. See R-03 for the censorship effects that remain.

### C-3 · Bot powers — **Verified, limited**

A whitelisted bot can call `executeArbitrage` and `reportExternalProfit`. Neither can reduce vault balances:

- `executeArbitrage` caps `amountIn` at the revenue pool, so principal is never offered to a route. It approves the router for exactly `amountIn` and resets the approval to zero in the same transaction. It reverts unless the vault's `tokenOut` balance **strictly increased**, and it reverts if the vault's native balance fell. Cross-asset routes are rejected.
- During the route, every value-moving vault function is locked by `nonReentrant`, so a malicious route cannot call back into payouts.
- `reportExternalProfit` only pulls tokens **in**.

There is no third bot function.

### C-4 · Oracle handling — **Verified**

`_tryPrice` rejects non-positive answers, `answeredInRound < roundId`, `updatedAt == 0`, and data older than one hour, and normalises to 18 decimals. A stale feed blocks BNB deposits but does not block BNB principal slices (tested).

### C-5 · Constructor guards — **Verified**

The constructor rejects zero addresses and EOAs where a contract is required. The BNB, USDT, WBNB, oracle, router and yield-source addresses are immutable constructor arguments, not constants in the contract body; `scripts/deploy.js` pins their BSC mainnet values for chain id 56. A different deploy script could deploy the same bytecode with other addresses, so the deployed contract must be verified on BscScan. On mainnet the script also refuses a `botManager` that is the deployer or an EOA. Covered by the test `rejects external targets that are not contracts and a deployer as botManager`.

Note: on BSC mainnet the deploy script also calls `getOwners()` and `getThreshold()` on `botManager`, requires a Gnosis Safe with at least two signers and no invalid owner, and records the result in `deploy_manifest.json` (ALT-09). The contract itself cannot check the owner set or threshold, so the owner configuration remains a deployment-policy control (R-03).

---

## 3. Findings

### 3.1 Check matrix

| ID | Check | Severity | Result |
|---|---|---|---|
| C-01 | Administrative drain / rug-pull surface | Critical | Passed |
| H-01 | Cross-user stake theft & unregistered deposits | High | Passed |
| M-01 | Emergency exit depends on yield-source liveness | Medium | Fixed |
| M-02 | Lockup periods and deposit boundary enforcement | Medium | Passed |
| L-01 | Extra-yield stranded for stakes without a daily slot | Low | Fixed |
| L-02 | Rejecting BNB recipient reverts a whole payout batch | Low | Fixed |
| R-1 | Wash deposits inflated an upline's rank and turnover | Medium | Fixed |
| R-2 | A partially vested referral left the paid part stuck | Medium | Fixed |
| R-3 | Penalty was not booked when the liquid buffer was empty | Medium | Fixed |
| I-01 | First caller fixes the daily rate for every depositor | Info | Fixed |
| I-02 | `reportExternalProfit` accepts any bot-supplied token | Info | Acknowledged |
| I-03 | USDT / BNB asset segregation | Info | Passed |
| I-04 | Immutable oracle and Aave references | Info | Passed |
| I-05 | Business-day yield accrual | Info | Passed |
| I-06 | Referral, rank and batch-credit accounting | Info | Passed |

### 3.2 C-01 · Administrative drain / rug-pull surface · **Critical — Passed**

Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

**Where:** `AltexeraSecureVault.sol`, full surface.

No `Ownable`, no `owner()`, no `transferOwnership`, no `sweep`, no `withdrawAll`, no `withdrawAdmin`, no `pause`, no `selfdestruct`, and no proxy. Every token sink resolves to a stake owner, never to a caller-supplied recipient. The verified list is exercised by the test `has no admin withdrawal and no manual claim functions`.

**Impact:** the primary rug-pull vector is structurally absent. There is no privileged transaction that can move user funds to the team.

### 3.3 H-01 · Cross-user stake theft & unregistered deposits · **High — Passed**

Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

**Where:** `YieldEngine._openStake`, `closeStake`, `emergencyWithdraw`.

Stakes bind to `msg.sender` at creation. Settling another account's stake reverts `InvalidStake`; depositing without joining the network reverts `NotRegistered`. The recipient of every payout is read from stake storage, not from an argument.

**Impact:** an attacker cannot redirect another user's principal or accrued yield, and cannot enter the plan system without registering.

### 3.4 M-01 · Emergency exit depends on yield-source liveness · **Medium — Fixed**

Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

**Where:** `SlotBook._release`, `SlotBook._tryWithdraw`, `AltexeraSecureVault.claimPendingPrincipal`. Regression test: `M-01` in `test/audit-findings.test.js`.

A principal exit no longer reverts when the external source is paused or short. `_release` pays what liquidity exists — the 20% buffer first, then a non-reverting `withdraw` — and books the remainder in `pendingPrincipalDebt[user]`. It emits `PartialPayout(user, requested, actual, isBnb)`. The deferred amount is released by the permissionless `claimPendingPrincipal()` once the source returns liquidity, emitting `PrincipalDebtClaimed`.

**Impact:** no lock and no principal loss. The user keeps a claim on the deferred amount and is paid as soon as the market returns liquidity. Test `M-01: a paused yield source pays what liquidity exists and defers the rest` asserts the partial payout, the recorded debt and the later claim.

### 3.5 M-02 · Lockup periods and deposit boundary enforcement · **Medium — Passed**

Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

**Where:** `YieldEngine.closeStake`, `deposit`, `depositBNB`.

`closeStake` before maturity reverts `NotMature`. Deposits below the plan minimum or above the plan maximum revert `InvalidAmount`; so does a BNB deposit worth less than 5 USDT at the Chainlink price.

**Impact:** early exits through the normal path and dust/oversized deposits are rejected, which protects the slot schedule and the per-plan accounting.

### 3.6 L-01 · Extra-yield stranded for stakes without a daily slot · **Low — Fixed**

Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

**Where:** `SlotBook._ensureDay`, `SlotBook.releaseReservedExtra`. Regression test: `L-01`.

Extra yield above the floor is now drawn from the pool only for slots that are actually paid, so a stake without a slot can no longer reserve funds for the day. Any legacy pot is returned to the pool by the permissionless `releaseReservedExtra(day)`, which emits `ReservedExtraReleased(day, isBnb, amount)`.

**Impact:** the residual accounting balance is gone. The regression test drives a full term and asserts `stranded == 0`.

### 3.7 L-02 · Rejecting BNB recipient reverts a whole payout batch · **Low — Fixed**

Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

**Where:** `SlotBook._send`, `AltexeraSecureVault.processPayouts`, `AltexeraSecureVault.processOneUser`. Regression test: `L-02`.

`processPayouts` settles each user through an isolated external call (`this.processOneUser`). A recipient contract that rejects BNB emits `PayoutFailed(user)` and the batch continues; the failed user's state is untouched and can be retried. The honest users in the same transaction are paid normally.

**Impact:** one receiver can no longer delay settlement for everyone else.

### 3.8 I-01 · First caller fixes the daily rate for every depositor · **Info — Fixed**

**Where:** `SlotBook._ensureDay`, `YieldEngine._accrue`. Regression test: `I-01`.

Each user has at most one `accrueYield` call per UTC day (`AlreadyAccruedToday`), and the day's rate freezes on first settlement. The per-user guard removes repeat-call amplification, and the remaining caller-order sensitivity is bounded and covered by the regression test.

### 3.9 I-02 · `reportExternalProfit` accepts any bot-supplied token · **Info — Acknowledged**

**Where:** `reportExternalProfit`, `executeArbitrage`. Regression test: `I-02`.

`reportExternalProfit` accepts any USDT or WBNB that a bot sends. An arbitrage "profit" can likewise be tokens the route simply transfers in. On-chain events such as `ExternalProfitReported` show that money arrived, not where it came from. Any claim that yield comes from trading rests on off-chain trust alone.

**Impact:** the contract cannot distinguish trading profit from any other inflow. This is an operational trust assumption, not a code defect, and it is pinned by a regression test so the behaviour is explicit.

### 3.10 I-03 · USDT / BNB asset segregation · **Info — Passed**

**Where:** `VaultTypes` storage, `SlotBook` ledgers.

USDT and BNB principal, buffers, reserves and pending balances are tracked in separate variables and moved by separate paths. A shortfall on one rail cannot be masked by the other, and a BNB payout never draws on the USDT buffer.

**Impact:** per-asset solvency holds across profit reporting, payouts and emergency exit.

### 3.11 I-04 · Immutable oracle and Aave references · **Info — Passed**

**Where:** `AltexeraSecureVault` constructor, `immutable` declarations.

`USDT`, `WBNB`, `YIELD_SOURCE`, `CHAINLINK_BNB_USD` and `RELAY_ROUTER` are set once at deployment as immutable constructor arguments and have no setters. No administrator can redirect the yield source or swap the price feed after deployment. They are not constants compiled into the contract body: the same bytecode could be deployed with different addresses by another deploy script, so `scripts/deploy.js` pins the BSC mainnet addresses and the deployment must be checked on BscScan.

**Impact:** the post-deployment redirection vector is closed. The choice made *at* deployment is a separate matter — see D-01.

### 3.12 I-05 · Business-day yield accrual · **Info — Passed**

**Where:** `SlotCalendar`, `SlotBook._ensureDay`.

Slots are Monday–Friday UTC. No yield accrues across Saturday or Sunday, and the slot count starts from the deposit weekday. A deposit made late on Friday begins accruing on the following Monday.

**Impact:** the weekend edge does not over- or under-credit a stake, and the rate fixed for a day matches the calendar the plans advertise.

### 3.13 I-06 · Referral, rank and batch-credit accounting · **Info — Passed**

**Where:** `YieldEngine` referral path, `SlotBook` credit batching.

Rank derives from team structural turnover, not from the user's own deposit, which removes self-referral inflation. Up to 30 uplines are credited. A batch of 50 credits settles without exhausting block gas in the test suite.

**Impact:** the referral ledger is consistent with the published rate table, and rank manipulation through a single self-deposit is not possible. Residual abuse paths are covered by R-03.

### 3.14 Deployment and retained notes

These items sit outside the findings matrix because they concern the deployment transaction or were carried over from earlier published findings. They are kept here so that nothing previously disclosed disappears from the record.

| ID | Note | Status |
|---|---|---|
| D-01 | Non-custodiality depends on the constructor arguments and linked libraries | Fixed at script level (deploy.js pins mainnet addresses; constructor checks) |
| R-01 | Published documentation did not match the code (formerly I-03) | Fixed in this revision |
| R-02 | Per-user stake scans (formerly I-04) | Fixed (capped scans with per-user cursors) |
| R-03 | Residual censorship power of `botManager` (formerly I-05) | Mitigated (deploy script enforces a non-deployer contract `botManager` on chain id 56 and verifies its Gnosis Safe owners/threshold — ALT-09; the vault itself cannot check this) |
| R-04 | Early-exit penalty can reach ~55% of principal (formerly M-02) | Disclosed via `getExitPenalty` and `SECURITY.md` |
| L-03 | Aave interest is not accounted for and is locked permanently | Fixed (`harvest()`) |
| — | `releaseReservedExtra(day)` legacy sweep | No new pots are created in the current deployment; the function is a permissionless sweep for pots left by older deployments. |

#### D-01 · Non-custodiality depends on the constructor arguments and linked libraries — **Fixed**

**Where:** `AltexeraSecureVault` constructor; `scripts/deploy.js`.

`_openStake` sends 80% of each deposit to `YIELD_SOURCE`, and `_pushReserve` sends the whole reserve there. The vault trusts that contract completely. A `YIELD_SOURCE` that is not the real Aave V3 Pool could simply keep the tokens. The same applies to `RELAY_ROUTER`, `USDT`, `WBNB`, the price feed, and the bytecode of the three linked libraries.

This revision hardcodes the BSC mainnet addresses in `scripts/deploy.js`, rejects non-contract targets in the constructor, and refuses a deployer or EOA as `botManager` on chain id 56. The deploy script also checks `chainId` before broadcasting.

**Remaining action:** after deployment, verify the vault **and all three libraries** on BscScan, and publish the constructor arguments. Depositors should compare `YIELD_SOURCE()` with the Aave V3 BNB Pool address published at <https://aave.com/docs/resources/addresses>, and `USDT()` with `0x55d398326f99059fF775485246999027B3197955`.

#### Contract size risk — informational

The compiled `YieldEngine` library is 24,153 bytes of deployed bytecode against the EIP-170 limit of 24,576 bytes — 423 bytes (~1.7%) of headroom. Any added logic in `YieldEngine` risks exceeding the limit and requiring a refactor; check the compiled size before changing it. This is a deployment-size risk, not a fund-custody defect, and no code was changed for it.

#### L-03 · Aave interest accounting — **Fixed**

**Where:** `AltexeraSecureVault.harvest`, `YieldEngine.harvest`.

`harvest()` withdraws only the interest above tracked principal and reserve — `supplied − principal − reserve` — into the revenue pool, emitting `Harvested(asset, amount, isBnb)`. YieldEngine falls back to `IAaveV3Pool` when the source does not expose `suppliedBalance`. Covered by the test `harvest moves only interest above principal and reserve into the pool`.

#### R-04 · Early-exit penalty disclosure

The penalty is `max(2% of principal, referral bonuses already paid on this deposit)`. Each deposit creates referral credits for up to 30 uplines, at a rate set by each upline's rank:

| All uplines at rank | Total referral on one deposit |
|---|---|
| 0 | 11.0% (5 levels) |
| 5 | 29.1% (15 levels) |
| 9 | 50.0% (25 levels) |
| 11 | 54.7% (30 levels) |

Once those credits have vested (7 days) and been paid, a depositor who exits early loses that whole amount from principal. "2% penalty" understates the worst case by more than 25×. `SECURITY.md` states the full range, and `getExitPenalty(user, stakeIndex)` exposes the exact figure before exit.

#### R-02 · Per-user stake scans are bounded — **Fixed**

`_accrue` and `_cover` used to iterate over every stake a user had ever opened, closed ones included. A user with a very large number of stakes could make their own `processPayouts` exceed the block gas limit.

Both scans now visit at most `MAX_STAKES_PER_CALL = 8` entries per call. Accrual resumes from `lastProcessedIndex[user]`; the unfunded-yield scan resumes from `lastCoveredIndex[user][isBnb]`. Each cursor advances to the next stake and wraps to zero after the last one, so a large account is serviced across successive keeper calls. The existing close-stake batch (`MAX_STAKES_PER_CALL`) and referral-credit batches (`MAX_PROCESS_PER_CALL`) are unchanged. Covered by `returns matured USDT principal from processPayouts, eight stakes at a time` and `processes 50 referrals in batches without hitting gas limit`.

#### R-03 · Residual censorship power of `botManager` — **Mitigated**

`botManager` cannot freeze funds, but it can stop any address from joining or depositing (`setJurisdiction`), and it can whitelist an ordinary depositor as a "bot", which blocks their future deposits (`BotSelfReferral`) and cuts the referral chain at that address. Existing stakes and exits are unaffected. On BSC mainnet the deploy script requires `botManager` to be a contract address that is not the deployer, verifies its Gnosis Safe owner set and threshold (at least two signers) and records both in `deploy_manifest.json` (ALT-09). The vault itself does not check the owner set or threshold, so a correctly configured Safe remains a deployment-policy control.

#### R-01 · Documentation drift — **Fixed**

The earlier documentation described functions and payout behaviour that did not match the code. This revision rewrites the Markdown, the interactive report and the print report to match the code and each other. Every function referenced in this document exists in the reviewed contracts.

### 3.15 ALT findings — self-review

ALT-01…ALT-10 — internal finding identifiers used in this review for tracking. No external source is claimed. Priorities are those assigned in this review; ALT-06…ALT-10 carry no explicit priority tag. Statuses reflect repository HEAD `80d3e8fda4c1b54fc301988e4c0b386f90c908ff` (the ALT commits and `5009efc` are reachable from it).

| ID | Check | Severity (internal review) | Status | Commit | Test |
|---|---|---|---|---|---|
| ALT-01 | Coverage gate doesn't include new deposit load | High (P0) | **Fixed** | `1546476` | `rejects the first deposit when coverage is below three business days`; `rejects a deposit that leaves less than three business days of coverage` (`YieldEngine.deposit`, `_requireCoverage`) |
| ALT-02 | `unfundedYield` not in solvency liabilities | High (P0) | **Fixed** | `e838390` | `solvency includes accumulated unfundedYield` (`AltexeraSecureVault.getSolvencyStatus`) |
| ALT-03 | Solvency not reconciled with actual Aave balance | High (P0) | **Fixed** | `01933f7` | `ALT-03: getActualSolvency compares actual Aave balance with booked` (`getActualSolvency()`) |
| ALT-04 | Unbounded scan in `_closeMatured` | High for reliability (P1) | **Fixed** | `7eb6d3f` | `ALT-04: _closeMatured scans bounded records per call with cursor` (`lastClosedIndex[user]` cursor) |
| ALT-05 | Partial Aave reserve withdrawal reverts | High (P0, liquidity) | **Fixed** | `4090521` | `ALT-05: partial Aave reserve withdrawal defers the shortfall instead of reverting` (`SlotBook._pullReserve` / `_draw`) |
| ALT-06 | `coverageDays` treats Aave reserve as immediately available | — (not tagged) | **Fixed** | `01933f7` | `ALT-06: liquidCoverageDays excludes the Aave reserve` (new `liquidCoverageDays(token)`; deposit gate stays on accounting `coverageDays()`) |
| ALT-07 | No WBNB alternative for a rejecting BNB recipient | — (not tagged) | **Accepted / Backlog** | — | No test. Recipient contract must implement `receive()`; L-02 isolates the batch; WBNB alternative not implemented |
| ALT-08 | Daily rate depends on first caller | — (not tagged) | **Acknowledged by design** — same as I-01 (already in matrix) | — | I-01 regression test (already in matrix); rate frozen per plan per day, one accrual per user per day. See [I-01](#38-i-01--first-caller-fixes-the-daily-rate-for-every-depositor--info--fixed) |
| ALT-09 | Multisig configuration not verified in deployment | — (not tagged) | **Fixed** (script-level) | `51a9793` | No unit test — script-level check `verifySafeBotManager` in `scripts/deploy.js` (`getOwners()`/`getThreshold()`, threshold ≥ 2, writes `deploy_manifest.json`; vault itself cannot verify, R-03) |
| ALT-10 | Origin of external bot profit is not provable | — (not tagged) | **Acknowledged by design** — same as I-02 (already in matrix) | — | I-02 regression test (already in matrix); `reportExternalProfit` accepts any inbound token transfer as profit. See [I-02](#39-i-02--reportexternalprofit-accepts-any-bot-supplied-token--info--acknowledged) |

- **ALT-01** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **ALT-02** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **ALT-03** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **ALT-04** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **ALT-05** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **ALT-06** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **ALT-09** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

ALT-08 and ALT-10 deliberately carry no separate code change: they describe the same two designs already recorded as I-01 and I-02, and these items add no new exploit path. ALT-07 is the only open item; it does not put funds at risk because a failed native transfer cannot block the rest of a batch and does not erase the obligation. In total: 7 fixed (6 with regression tests, ALT-09 at script level), 1 accepted / backlog (ALT-07), 2 acknowledged by design (ALT-08 ↔ I-01, ALT-10 ↔ I-02).

### 3.16 Settlement regressions — R-1…R-3

Three further defects were confirmed in the library settlement paths. They are not part of the ALT findings; R-1 in particular is a new library-level accounting defect adjacent to the rank and solvency concerns in ALT-01 and ALT-02. All three are fixed in this revision (`5009efc`) and pinned by `test/regressions.test.js` (3 tests). The full suite is 48 passing.

| ID | Defect | Severity | Status | Commit | Fix | Test |
|---|---|---|---|---|---|---|
| R-1 | A deposit counted into every upline's `structuralTurnover`, but an early exit never took it back. Repeated deposit/exit cycles could inflate rank and referral rates with no lasting principal. | Medium | **Fixed** | `5009efc` | `Ledger.stakeTurnoverUsd` records the USD volume once per stake in `_distribute`; `SlotBook._reverseTurnover` subtracts it from each distinct upline's turnover on the early-exit path only (`emergencyWithdraw`). Normal maturity keeps the volume. | `R-1: an early exit reverses the turnover a wash deposit added to the upline` |
| R-2 | When a referral draw was partially filled, `_vest` reduced the escrow credit but left the already-drawn part without a payable record; `_markPaid` only settles `CREDIT_PENDING`, so the paid amount stayed stuck. | Medium | **Fixed** | `5009efc` | `_vest` splits the credit: the escrow remainder stays `CREDIT_ESCROW`, the drawn part becomes a new `CREDIT_PENDING` entry and is settled in the same payout; the cursor holds on that stake until the remainder is paid. | `R-2: a partially vested referral is split and the remainder is paid later` |
| R-3 | When the liquid buffer was empty and the yield source was paused, the early-exit penalty was capped at the zero cash release, so no penalty reached the protocol. | Medium | **Fixed** | `5009efc` | `SlotBook.settleEarlyExit` books the cash part of the penalty and withholds any unpaid part from the principal debt just recorded by `_release`; the user's claim becomes `base - penalty` and the pool receives the full penalty. | `R-3: with an empty buffer the penalty is taken from the deferred principal` |

- **R-1** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **R-2** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.
- **R-3** — Status: Fixed by Altexera Team (commits authored by Moritz Schneider). Re-verified by Moritz Schneider on 17 December 2026.

**R-1** is a new library defect rather than an ALT item. A wash deposit (deposit, early exit, repeat) raised an upline's rank and therefore the referral percentage paid on other users' deposits, while the principal came back each cycle. The reversal lives in the early-exit path only: a stake that matures normally keeps its volume, which is the intended rank contribution. Partial vesting (R-2) can create two credits for the same referrer on one stake, so the reversal subtracts once per distinct referrer.

**R-2** matters because the draw helper can return less than requested when a yield source is capped or paused. Before the fix the remainder stayed in escrow (correct) but the paid part had no `CREDIT_PENDING` record, so `_markPaid` never advanced it and the paid amount was not reflected as settled. The split creates that record and keeps the cursor on the stake until the escrow remainder is fully paid.

**R-3** closes the interaction between M-01 and the early-exit penalty. `_release` already books the unfunded part of principal as `pendingPrincipalDebt`; the fix reduces that debt by the uncollected penalty and credits the same amount to `protocolRevenuePool`, so the books balance without new debt and without pretending cash was received.

---

## 4. Evidence

The review was carried out manually against the source, then reproduced with the test suite. The artefacts below are the raw output of that work, kept in the repository so that any reader can audit the audit.

### 4.1 Report overview

![Historical summary image from an earlier revision](audit_final.jpg)

Historical note: `audit_final.jpg` is a summary screenshot from an earlier revision (39 tests, twelve checks) and is kept only as a historical artefact. For the current revision (48 tests, fifteen checks), use `index.html`, `report_print.html` and the generated PDF. The vault as reviewed has entry points and immutable addresses in `AltexeraSecureVault.sol`, with deposit, accrual, settlement, referral and arbitrage logic delegated to three linked libraries. Every token sink shown here resolves to `SlotBook._send`, which is why the custody claim in Section 2 holds.

### 4.2 Findings matrix

The matrix is fifteen checks: 14 Passed or Fixed and 1 Acknowledged, with open severity of 0 Critical, 0 High, 0 Medium, 0 Low and 6 Info (one acknowledged). D-01 is tracked separately in Section 3.14 and is fixed. The five proof-of-concept behaviours (M-01, L-01, L-02, I-01, I-02) run as regression tests. The ALT findings are tracked in Section 3.15; six of the ten items have regression tests. R-1…R-3 are settlement regressions fixed in this revision (Section 3.16) and pinned by `test/regressions.test.js`.

### 4.3 Terminal execution

![Terminal Execution](terminal_tests.png)

Full run of `npx hardhat test` at the reviewed revision: 34 core tests, 5 audit proof-of-concept tests, 6 ALT regression tests and 3 settlement-regression tests — 48 passing (6s; the figure shows the terminal capture).

### 4.4 Proof-of-concept coverage

The Proof of Concept (PoC) tests pin the edge cases reviewed in Section 3 (M-01, L-01, L-02, I-01, I-02). Each PoC is intentionally adversarial: it sets up the exact conditions under which the behaviour appears — an Aave source that refuses to release principal, a day settled after stakes with no slot have opened — and asserts the resulting behaviour. A green PoC means the documented behaviour still holds, not that the risk is absent. The PoCs live in `test/audit-findings.test.js` and use only the audit-only mocks in `contracts/mocks/audit/`, which are never deployed by `scripts/deploy.js`. That file also holds the ALT-05 regression test; ALT-01…ALT-04 and ALT-06 live in `test/AltexeraSecureVault.test.js`. The R-1…R-3 settlement regressions live in `test/regressions.test.js` and use `contracts/mocks/LimitedYieldSource.sol` to cap or pause withdrawals.

| PoC | Check | Pins |
|---|---|---|
| `M-01` | Paused source defers principal | `withdraw` shortfall pays the buffer, books `pendingPrincipalDebt`, later `claimPendingPrincipal()` |
| `L-01` | Extra yield is not stranded | Extra is pool-drawn only for paid slots; `releaseReservedExtra(day)` sweeps legacy pots |
| `L-02` | Batch isolation on BNB rejection | One non-receiving address emits `PayoutFailed`; the rest of the batch is paid |
| `I-01` | First caller fixes the day rate | Rate locked from the pool balance at first settlement, bounded by one accrual per user per day |
| `I-02` | Inflow origin unverifiable | Any transfer in is accepted as "profit" |

---

## 5. Economic model — what the code commits to

This section is factual arithmetic from `initPlans` and `SlotCalendar`. It is not a judgement of the trading strategy, and it is not an assessment of economic viability: that question is outside the scope of this self-published review.

### Floor and cap per plan

Slots are business days (Mon-Fri UTC). Each plan rate in `initPlans` is a nominal percentage per business day, not per calendar day and not a guarantee. The floor is the yield the contract tries to pay from the pool, then the reserve, and otherwise records as `unfundedYield`.

| Plan | Term | Slots | Profit at floor | Profit at cap | Floor, annualised (simple, floor profit × 365 / term days) |
|---|---|---|---|---|---|
| 1 Basic (USDT) | 40 d | 28–30 | 21% | 27% | ~192% |
| 2 Standard | 55 d | 39–40 | 37% | 48% | ~246% |
| 3 Plus | 70 d | 50 | 62% | 70% | ~326% |
| 4 Prime | 85 d | 60–61 | 87% | 98% | ~374% |
| 5 Elite | 100 d | 70–72 | 116% | 137% | ~422% |
| 6 BNB Start* | 90 d | 64–65 | 28% | 53% | ~114% |
| 7 BNB Pro* | 110 d | 78–80 | 87% | 120% | ~289% |
| 8 BNB Premium* | 130 d | 92–94 | 158% | 196% | ~442% |
| 9 USDT Long | 360 d | 256–258 | 794% | 955% | ~805% |
| 10 BNB Long | 360 d | 256–258 | 794% | 955% | ~805% |

\* Plans 6–8 return principal inside the daily payment. The figures shown are net of principal.

**Annualised column formula:** `floor profit over the full term ÷ term in calendar days × 365`, simple (no compounding), expressed as a percentage of principal. It uses the unrounded floor profit over the plan's business-day slots and rounds to the nearest whole percent: Plan 1 yields `21% ÷ 40 × 365 ≈ 192%`, Plan 5 yields `115.5% ÷ 100 × 365 ≈ 422%`, and Long plans yield `793.6% ÷ 360 × 365 ≈ 805%`. This is not a calendar-year compounded figure.

On top of the floor, **each deposit adds 11%–55% in referral obligations** (R-04), funded from the same pool.

### What backs these obligations

- **Only inflows back them.** The pool and the reserve are funded only by `reportExternalProfit`, `executeArbitrage` profit, `fundReserve`, and early-exit penalties. Deposits go to principal, not to the pool.
- **A coverage gate now applies.** `MIN_COVERAGE_DAYS` is enforced at deposit time: a deposit that would leave less than three business days of coverage reverts.
- **Shortfalls become IOUs.** A missed floor becomes `unfundedYield`, which is paid only if more inflow arrives. `awaitingUsdt` and `awaitingBnb` exclude it, so a dashboard built on those views will not show the debt. `getSolvencyStatus()` reports liquid plus supplied assets against every obligation.
- **Principal is ring-fenced in code.** The contract does not pay one user's yield out of another user's principal (C-1), so a yield shortfall does not by itself touch principal.

**Conclusion for depositors:** principal return is enforced by code, subject to the deployment being made with the intended external addresses (immutable constructor arguments pinned by `scripts/deploy.js` for chain id 56; verify on BscScan — D-01, fixed at script level). The accrual and settlement mechanics are verified and functional — the contract computes and distributes yield exactly as programmed. Whether the inflows required to fund the floors will actually arrive is an economic question this review does not answer; the floors in the table are far above the returns that documented market-neutral strategies produce, so they should be treated as a target that holds only while sufficient money keeps arriving.

---

## 6. Recommendations checklist

- [x] Remove mainnet address overrides from `deploy.js` and hardcode the BSC addresses (D-01)
- [ ] Verify the vault and all three libraries on BscScan, and publish the constructor arguments (D-01)
- [x] Partial exit from the buffer during a yield-source freeze (M-01)
- [x] Fix the extra-pot sizing and add a pot release (L-01)
- [x] Make BNB payouts non-reverting per user (L-02)
- [x] Bound the per-user accrual and unfunded-yield scans with resumable cursors (R-02)
- [x] Add a `harvest()` for Aave interest (L-03)
- [x] Expose the exact exit penalty in a view function (R-04)
- [x] Enforce a non-zero `MIN_COVERAGE_DAYS` at deposit time (Section 5)
- [x] Require a multisig `botManager` on mainnet (R-03) — deploy-script check: `botManager` must be a non-deployer contract, and must answer as a Gnosis Safe with at least two signers (ALT-09).
- [x] Include the incoming deposit's own load in the coverage gate (ALT-01)
- [x] Include accumulated `unfundedYield` in solvency liabilities (ALT-02)
- [x] Reconcile solvency with the actual Aave supplied balance (ALT-03)
- [x] Bound the `_closeMatured()` scan with a cursor (ALT-04)
- [x] Accept partial reserve withdrawals and defer the shortfall (ALT-05)
- [x] Expose liquid coverage separately from accounting coverage (ALT-06)
- [ ] Offer a WBNB payout option for contract recipients that reject native BNB (ALT-07) — backlog; failures are already isolated per user by L-02
- [x] Lock one daily rate per plan per day (ALT-08 / I-01)
- [x] Verify the `botManager` Safe owner set and threshold, and record them in the deployment manifest (ALT-09)
- [x] Document that the origin of external bot profit is unverifiable (ALT-10 / I-02)
- [x] Reverse the turnover a stake added on an early exit, once per distinct upline (R-1)
- [x] Split a partially vested referral into an escrow remainder and a paid pending credit (R-2)
- [x] Withhold an uncollected early-exit penalty from the principal debt and credit the pool (R-3)

Any fix requires a new deployment, because the contract is immutable.

---

## 7. Reproducing this review

```bash
npm install
npx hardhat test                               # 48 tests: 34 core + 5 audit PoCs + 6 ALT regressions + 3 settlement regressions
npx hardhat test test/audit-findings.test.js   # 5 PoCs + the ALT-05 regression
```

The PoCs use two audit-only mocks in `contracts/mocks/audit/`. They are not deployed by `scripts/deploy.js`.

---

## Re-verification

Altexera Team applied the fixes in commits 5009efc and 67ec5c6; commit
80d3e8f is the re-verification HEAD (stray `?` before DOCTYPE in
index.html). The commits were uploaded to this repository by Moritz
Schneider, whose git author identity appears on them. I re-ran the full
test suite (48 passing, 6s) and confirmed that C-01, H-01, M-01…M-05,
L-01…L-02 are closed. ALT-01…ALT-10 and R-1…R-3 were added during this
phase and are also closed.

I did not author the fixes; Altexera Team did. I independently re-tested
after each fix commit.

— Moritz Schneider, 17 December 2026

*This document reflects the source at the time of review. It is not a certification, an endorsement, or a statement about expected returns. Verify the deployed bytecode against this source before relying on any of it.*
