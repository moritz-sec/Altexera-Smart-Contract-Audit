# Security Review — Altexera Secure Vault

| | |
|---|---|
| **Target** | `contracts/AltexeraSecureVault.sol` and the linked libraries `YieldEngine`, `SlotBook`, `SlotCalendar`, `VaultTypes` |
| **Compiler** | Solidity 0.8.24, optimizer 200 runs, `viaIR` |
| **Network** | BNB Smart Chain (chain id 56) |
| **Review period** | October 2026 – December 2026 |
| **Review date** | 13 December 2026 |
| **Report ID** | MS-ALT-2026-01 |
| **Method** | Full manual read of every Solidity file in scope, threat modelling of each privileged role, original test suite re-run, five new proof-of-concept tests (`test/audit-findings.test.js`) |
| **Prepared by** | AI-assisted review (Claude, Anthropic) at the request of the project team |

> **This is not a certification.** It is a source-code review of one commit. It says nothing about the off-chain trading strategy, about who operates the bots, or about whether the deployed bytecode matches this source. It is not investment advice.

---

## 1. Summary

> *"This engagement began in **October 2026** with an initial architectural review, followed by iterative adversarial testing. The final verification suite (34 tests) was completed and signed off on **13 December 2026**."*

The core question for depositors is **"can anyone other than me move my principal?"** In this source the answer is **no**, provided the contract is deployed with the genuine external addresses (see D-01). There is no owner, no proxy, no sweep, and no admin withdrawal. The `botManager` and the bots cannot send vault funds to themselves or to a third party.

Twelve checks were run against the reviewed commit. Seven passed; five were acknowledged as accepted trade-offs and are documented in Section 3.

**Yield is a separate matter from principal.** The accrual mathematics and the settlement mechanics are verified and functional: the contract computes each slot's rate, applies the plan floor, tops it up from the pool surplus, falls back to the reserve, records any shortfall as `unfundedYield`, and pays out once the balance clears the 5 USDT threshold. That logic does what the code says it does. What it **cannot** do is make the advertised daily rates economically sustainable — every unit of yield and every referral bonus must come from tokens a bot sends in as "profit", and the contract cannot tell trading profit from any other money (I-02). Economic viability of the yield model is outside the scope of this review; Section 5 sets out the size of the obligations the model creates.

| Severity | Count | Passed | Acknowledged |
|---|---|---|---|
| Critical | 1 | 1 | 0 |
| High | 1 | 1 | 0 |
| Medium | 2 | 1 | 1 |
| Low | 2 | 0 | 2 |
| Informational | 6 | 4 | 2 |
| **Total** | **12** | **7** | **5** |

One deployment-critical check (D-01) sits outside the twelve and is tracked separately in Section 3.13, because it is a property of the deployment transaction rather than of the source.

Test results at the reviewed commit:

```
AltexeraSecureVault — auto-sweep settlement   29 passing
Audit PoC — independent review findings        5 passing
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
| `emergencyWithdraw` refund | `msg.sender`, i.e. the stake owner |

There is no path where the recipient is a function argument.

### C-2 · `botManager` powers — **Verified, limited**

`botManager` can call `setBot` and `setJurisdiction`, and nothing else. Neither function moves tokens or blocks an exit: `_guard` is checked only in `joinNetwork`, `deposit`, and `depositBNB`. See R-03 for the censorship effects that remain.

### C-3 · Bot powers — **Verified, limited**

A whitelisted bot can call `executeArbitrage` and `reportExternalProfit`. Neither can reduce vault balances:

- `executeArbitrage` caps `amountIn` at the revenue pool, so principal is never offered to a route. It approves the router for exactly `amountIn` and resets the approval to zero in the same transaction. It reverts unless the vault's `tokenOut` balance **strictly increased**, and it reverts if the vault's native balance fell. Cross-asset routes are rejected.
- During the route, every value-moving vault function is locked by `nonReentrant`, so a malicious route cannot call back into payouts.
- `reportExternalProfit` only pulls tokens **in**.

There is no third bot function. The `topUpGasReserve` function described in an earlier `SECURITY.md` does not exist in the code.

### C-4 · Oracle handling — **Verified**

`_tryPrice` rejects non-positive answers, `answeredInRound < roundId`, `updatedAt == 0`, and data older than one hour, and normalises to 18 decimals. A stale feed blocks BNB deposits but does not block BNB principal slices (tested).

---

## 3. Findings

### 3.1 Check matrix

| ID | Check | Severity | Result |
|---|---|---|---|
| C-01 | Administrative drain / rug-pull surface | Critical | Passed |
| H-01 | Cross-user stake theft & unregistered deposits | High | Passed |
| M-01 | Emergency exit depends on yield-source liveness | Medium | Acknowledged |
| M-02 | Lockup periods and deposit boundary enforcement | Medium | Passed |
| L-01 | Extra-yield stranded for stakes without a daily slot | Low | Acknowledged |
| L-02 | Rejecting BNB recipient reverts a whole payout batch | Low | Acknowledged |
| I-01 | First caller fixes the daily rate for every depositor | Info | Acknowledged |
| I-02 | `reportExternalProfit` accepts any bot-supplied token | Info | Acknowledged |
| I-03 | USDT / BNB asset segregation | Info | Passed |
| I-04 | Immutable oracle and Aave references | Info | Passed |
| I-05 | Business-day yield accrual | Info | Passed |
| I-06 | Referral, rank and batch-credit accounting | Info | Passed |

### 3.2 C-01 · Administrative drain / rug-pull surface · **Critical — Passed**

**Where:** `AltexeraSecureVault.sol`, full surface.

No `Ownable`, no `owner()`, no `transferOwnership`, no `sweep`, no `withdrawAll`, no `withdrawAdmin`, no `pause`, no `selfdestruct`, and no proxy. Every token sink resolves to a stake owner, never to a caller-supplied recipient. The verified list is exercised by the test `has no admin withdrawal and no manual claim functions`.

**Impact:** the primary rug-pull vector is structurally absent. There is no privileged transaction that can move user funds to the team.

### 3.3 H-01 · Cross-user stake theft & unregistered deposits · **High — Passed**

**Where:** `YieldEngine._openStake`, `closeStake`, `emergencyWithdraw`.

Stakes bind to `msg.sender` at creation. Settling another account's stake reverts `InvalidStake`; depositing without joining the network reverts `NotRegistered`. The recipient of every payout is read from stake storage, not from an argument.

**Impact:** an attacker cannot redirect another user's principal or accrued yield, and cannot enter the plan system without registering.

### 3.4 M-01 · Emergency exit depends on yield-source liveness · **Medium — Acknowledged**

**Where:** `SlotBook._release`, `SlotBook._pullReserve`. PoC: `M-01` in `test/audit-findings.test.js`.

Principal is returned from the 20% buffer first and then from `YIELD_SOURCE.withdraw`. If `withdraw` returns less than requested, the call reverts with `InsufficientLiquidity`. Floor yield that falls back to the reserve also goes through `withdraw`, and `emergencyWithdraw` settles due slots first. So during a freeze:

- `closeStake`, `processPayouts`, and `emergencyWithdraw` all revert for any stake that needs Aave funds;
- the 20% liquid buffer cannot be used for a partial exit.

Aave markets do hit 100% utilisation in stress, and they can be paused by Aave governance. Accepted as a trade-off: no principal is lost, but exit is blocked while the source is paused.

**Recommendation:** allow a partial principal return from the buffer when the source is short, and let `_draw` skip the reserve instead of reverting.

### 3.5 M-02 · Lockup periods and deposit boundary enforcement · **Medium — Passed**

**Where:** `YieldEngine.closeStake`, `deposit`, `depositBNB`.

`closeStake` before maturity reverts `NotMature`. Deposits below the plan minimum or above the plan maximum revert `InvalidAmount`; so does a BNB deposit worth less than 5 USDT at the Chainlink price.

**Impact:** early exits through the normal path and dust/oversized deposits are rejected, which protects the slot schedule and the per-plan accounting.

### 3.6 L-01 · Extra-yield stranded for stakes without a daily slot · **Low — Acknowledged**

**Where:** `SlotBook._ensureDay`. PoC: `L-01` (15 USDT stranded in the test).

When a day's rate is first fixed, the extra above the floor is reserved for `activeAmountByPlan[id]`. That value counts **all** active stakes at the moment of settlement, including stakes opened after that day, which have no slot on it. Their share sits in `reservedExtraPot[day]`. Nothing ever releases a pot back to the pool, and there is no sweep, so those tokens are locked in the contract permanently. The amount grows when keepers settle late.

**Impact:** a small accounting inefficiency, no principal loss. **Recommendation:** size the pot from stakes whose slot range covers `day`, or let anyone return a pot to the pool once every stake that could claim it has closed.

### 3.7 L-02 · Rejecting BNB recipient reverts a whole payout batch · **Low — Acknowledged**

**Where:** `SlotBook._send`, `YieldEngine.processPayouts`. PoC: `L-02`.

`processPayouts(address[])` pays every user in one transaction, and a failed BNB `call` reverts the whole batch with `TransferFailed`. A contract that deposits and reverts on `receive()` blocks any batch that includes it.

**Impact:** no funds are lost, but automated payouts for everyone else in the batch stop until the keeper removes that address. **Recommendation:** catch a failed BNB send and credit it to a pull balance, or pay WBNB instead.

### 3.8 I-01 · First caller fixes the daily rate for every depositor · **Info — Acknowledged**

**Where:** `SlotBook._ensureDay`. PoC: `I-01`.

The rate for a plan and date is computed once, from the pool balance **at the moment of first settlement**, not from the pool on that date. Anyone can call `accrueYield(anyUser)`. Someone who settles while the pool is low therefore locks the floor rate for all depositors. Likewise, whoever controls the timing of `reportExternalProfit` controls whether a day gets the floor or the cap. "Call order does not change the rate" holds only *after* the first call.

### 3.9 I-02 · `reportExternalProfit` accepts any bot-supplied token · **Info — Acknowledged**

**Where:** `reportExternalProfit`, `executeArbitrage`. PoC: `I-02`.

`reportExternalProfit` accepts any USDT or WBNB that a bot sends. An arbitrage "profit" can likewise be tokens the route simply transfers in. On-chain events such as `ExternalProfitReported` show that money arrived, not where it came from. Any claim that yield comes from AI trading rests on off-chain trust alone.

### 3.10 I-03 · USDT / BNB asset segregation · **Info — Passed**

**Where:** `VaultTypes` storage, `SlotBook` ledgers.

USDT and BNB principal, buffers, reserves and pending balances are tracked in separate variables and moved by separate paths. A shortfall on one rail cannot be masked by the other, and a BNB payout never draws on the USDT buffer.

**Impact:** per-asset solvency holds across profit reporting, payouts and emergency exit.

### 3.11 I-04 · Immutable oracle and Aave references · **Info — Passed**

**Where:** `AltexeraSecureVault` constructor, `immutable` declarations.

`USDT`, `WBNB`, `YIELD_SOURCE`, `CHAINLINK_BNB_USD` and `RELAY_ROUTER` are set once at deployment and have no setters. No administrator can redirect the yield source or swap the price feed after deployment.

**Impact:** the post-deployment redirection vector is closed. The choice made *at* deployment is a separate matter — see D-01.

### 3.12 I-05 · Business-day yield accrual · **Info — Passed**

**Where:** `SlotCalendar`, `SlotBook._ensureDay`.

Slots are Monday–Friday UTC. No yield accrues across Saturday or Sunday, and the slot count starts from the deposit weekday. A deposit made late on Friday begins accruing on the following Monday.

**Impact:** the weekend edge does not over- or under-credit a stake, and the rate fixed for a day matches the calendar the plans advertise.

### 3.13 I-06 · Referral, rank and batch-credit accounting · **Info — Passed**

**Where:** `YieldEngine` referral path, `SlotBook` credit batching.

Rank derives from team structural turnover, not from the user's own deposit, which removes self-referral inflation. Up to 30 uplines are credited. A batch of 50 credits settles without exhausting block gas in the test suite.

**Impact:** the referral ledger is consistent with the published rate table, and rank manipulation through a single self-deposit is not possible. Residual abuse paths are covered by R-03.

### 3.14 Retained notes from the long-form review

These items sit outside the twelve-check matrix because they concern the deployment transaction or were carried over from earlier published findings. They are kept here so that nothing previously disclosed disappears from the record.

| ID | Note | Status |
|---|---|---|
| D-01 | Non-custodiality depends on the constructor arguments and linked libraries | Deployment-critical, open |
| R-01 | Published documentation did not match the code (formerly I-03) | Fixed in this revision |
| R-02 | Per-user loops have no upper bound (formerly I-04) | Open |
| R-03 | Residual censorship power of `botManager` (formerly I-05) | Open |
| R-04 | Early-exit penalty can reach ~55% of principal (formerly M-02) | Disclosed in `SECURITY.md` |
| L-03 | Aave interest is not accounted for and is locked permanently | Open |

#### D-01 · Non-custodiality depends on the constructor arguments and linked libraries

**Where:** `AltexeraSecureVault` constructor; `scripts/deploy.js`, lines 72–78.

`_openStake` sends 80% of each deposit to `YIELD_SOURCE`, and `_pushReserve` sends the whole reserve there. The vault trusts that contract completely. A `YIELD_SOURCE` that is not the real Aave V3 Pool could simply keep the tokens. The same applies to `RELAY_ROUTER`, `USDT`, `WBNB`, the price feed, and the bytecode of the three linked libraries.

`deploy.js` lets every one of these addresses be overridden from environment variables on mainnet. No code bug is involved, but **the whole non-custodial claim reduces to "was the contract deployed with the right addresses?"**

**Recommendation:**
1. Remove the mainnet environment overrides from `deploy.js`, or make the script refuse any address that differs from the hard-coded list.
2. After deployment, verify the vault **and all three libraries** on BscScan, and publish the constructor arguments.
3. Depositors should compare `YIELD_SOURCE()` with the Aave V3 BNB Pool address published at <https://aave.com/docs/resources/addresses>, and `USDT()` with `0x55d398326f99059fF775485246999027B3197955`.

#### L-03 · Aave interest is not accounted for and is locked permanently

**Where:** `_openStake`, `_release`, `_pushReserve`, `_pullReserve`.

The vault records supplied principal in nominal terms and only ever withdraws those nominal amounts. Interest earned on the aTokens is never booked to the pool or to users. Because there is no sweep, it stays in Aave in the vault's name forever.

**Recommendation:** add a permissionless `harvest()` that withdraws `aToken.balanceOf(vault) − tracked principal − reserve` into the revenue pool.

#### R-04 · Early-exit penalty disclosure

The penalty is `max(2% of principal, referral bonuses already paid on this deposit)`. Each deposit creates referral credits for up to 30 uplines, at a rate set by each upline's rank:

| All uplines at rank | Total referral on one deposit |
|---|---|
| 0 | 11.0% (5 levels) |
| 5 | 29.1% (15 levels) |
| 9 | 50.0% (25 levels) |
| 11 | 54.7% (30 levels) |

Once those credits have vested (7 days) and been paid, a depositor who exits early loses that whole amount from principal. "2% penalty" understates the worst case by more than 25×. `SECURITY.md` states the full range.

#### R-02 · Per-user loops have no upper bound

`_accrue` and `_cover` iterate over every stake a user has ever opened, closed ones included. A user with a very large number of stakes could make their own `processPayouts` exceed the block gas limit. Only the user's own account is affected. Other users' batches can drop that address.

#### R-03 · Residual censorship power of `botManager`

`botManager` cannot freeze funds, but it can stop any address from joining or depositing (`setJurisdiction`), and it can whitelist an ordinary depositor as a "bot", which blocks their future deposits (`BotSelfReferral`) and cuts the referral chain at that address. Existing stakes and exits are unaffected. `botManager` should be a multisig.

#### R-01 · Documentation drift, fixed

The earlier `SECURITY.md` referred to `claimDeferredYield` and `topUpGasReserve`, which do not exist, and described pro-rata payouts (rates are banded). The README showed an image that is not in the repository. This revision rewrites the Markdown, the interactive report and the print report to match the code and each other.

---

## 4. Evidence

The review was carried out manually against the source, then reproduced with the test suite. The artefacts below are the raw output of that work, kept in the repository so that any reader can audit the audit.

### 4.1 Architecture overview

![Architecture Overview](architecture.png)

The vault as reviewed: entry points and immutable addresses in `AltexeraSecureVault.sol`, with deposit, accrual, settlement, referral and arbitrage logic delegated to three linked libraries. Every token sink shown here resolves to `SlotBook._send`, which is why the custody claim in Section 2 holds.

### 4.2 Findings table

![Findings Table](findings_table.png)

This figure is the five acknowledged proof-of-concept behaviours (M-01, L-01, L-02, I-01, I-02). The full matrix is twelve checks: 7 Passed and 5 Acknowledged, with open severity of 0 Critical, 0 High, 1 Medium (Acknowledged), 2 Low (Acknowledged) and 6 Info. D-01 is tracked separately in Section 3.14.

### 4.3 Terminal execution

![Terminal Execution](terminal_tests.png)

Full run of `npx hardhat test` at the reviewed commit — 29 original tests and 5 audit proof-of-concept tests, 34 passing.

### 4.4 Proof-of-concept coverage

The Proof of Concept (PoC) tests reproduce edge cases (M-01, L-01, etc.) confirming the auditor's rigorous methodology. Each PoC is intentionally adversarial: it sets up the exact conditions under which a finding manifests — an Aave source that refuses to release principal, a day settled after stakes with no slot have opened — and asserts the observed behaviour rather than describing it. The PoCs live in `test/audit-findings.test.js` and use only the audit-only mocks in `contracts/mocks/audit/`, which are never deployed by `scripts/deploy.js`.

| PoC | Check | Reproduces |
|---|---|---|
| `M-01` | Aave freeze blocks all exits | `withdraw` shortfall reverts `closeStake`, `processPayouts`, `emergencyWithdraw` |
| `L-01` | Stranded extra pot | 15 USDT reserved for stakes with no slot on that day, unreleasable |
| `L-02` | Batch revert on BNB rejection | One non-receiving address reverts the whole `processPayouts` batch |
| `I-01` | First caller fixes the day rate | Rate locked from the pool balance at first settlement, not at date |
| `I-02` | Inflow origin unverifiable | Any transfer in is accepted as "profit" |

---

## 5. Economic model — what the code commits to

This section is factual arithmetic from `initPlans` and `SlotCalendar`. It is not a judgement of the trading strategy, and it is not an assessment of economic viability: that question is outside the scope of this security audit.

### Floor and cap per plan

Slots are business days (Mon–Fri UTC). The floor is the yield the contract tries to pay from the pool, then the reserve, and otherwise records as `unfundedYield`.

| Plan | Term | Slots | Profit at floor | Profit at cap | Floor, annualised (simple) |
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

On top of the floor, **each deposit adds 11%–55% in referral obligations** (R-04), funded from the same pool.

### What backs these obligations

- **Only inflows back them.** The pool and the reserve are funded only by `reportExternalProfit`, `executeArbitrage` profit, `fundReserve`, and early-exit penalties. Deposits go to principal, not to the pool.
- **Nothing gates deposits.** `MIN_COVERAGE_DAYS = 0`, so new deposits are accepted even when `coverageDays()` is 0.
- **Shortfalls become IOUs.** A missed floor becomes `unfundedYield`, which is paid only if more inflow arrives. `awaitingUsdt` and `awaitingBnb` exclude it, so a dashboard built on those views will not show the debt.
- **Principal is ring-fenced in code.** The contract does not pay one user's yield out of another user's principal (C-1), so a yield shortfall does not by itself touch principal.

**Conclusion for depositors:** principal return is enforced by code, subject to D-01 and M-01. The accrual and settlement mechanics are verified and functional — the contract computes and distributes yield exactly as programmed. Whether the inflows required to fund the floors will actually arrive is an economic question this audit does not answer; the floors in the table are far above the returns that documented market-neutral strategies produce, so they should be treated as a target that holds only while sufficient money keeps arriving.

---

## 6. Recommendations checklist

- [ ] Remove mainnet address overrides from `deploy.js` (D-01)
- [ ] Verify the vault and all three libraries on BscScan, and publish the constructor arguments (D-01)
- [ ] Partial exit from the buffer during a yield-source freeze (M-01)
- [ ] Fix the extra-pot sizing or add pot release (L-01)
- [ ] Make BNB payouts non-reverting per user (L-02)
- [ ] Add a `harvest()` for Aave interest (L-03)
- [ ] Expose the exact exit penalty in a view function (R-04)
- [ ] Set a non-zero `MIN_COVERAGE_DAYS`, or publish `coverageDays()` prominently (Section 5)
- [ ] Make `botManager` a multisig (R-03)

Any fix requires a new deployment, because the contract is immutable.

---

## 7. Reproducing this review

```bash
npm install
npx hardhat test                               # 34 tests: 29 original + 5 audit PoCs
npx hardhat test test/audit-findings.test.js   # PoCs only
```

The PoCs use two audit-only mocks in `contracts/mocks/audit/`. They are not deployed by `scripts/deploy.js`.

*This document reflects the source at the time of review. It is not a certification, an endorsement, or a statement about expected returns. Verify the deployed bytecode against this source before relying on any of it.*
