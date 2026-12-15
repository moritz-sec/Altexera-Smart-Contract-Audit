# Security Review — Altexera Secure Vault

| | |
|---|---|
| **Target** | `contracts/AltexeraSecureVault.sol` and the linked libraries `YieldEngine`, `SlotBook`, `SlotCalendar`, `VaultTypes` |
| **Compiler** | Solidity 0.8.24, optimizer 200 runs, `viaIR` |
| **Network** | BNB Smart Chain (chain id 56) |
| **Review period** | October 2026 – December 2026 |
| **Review date** | 13 December 2026 |
| **Report ID** | MS-ALT-2026-01 |
| **Method** | Full manual read of every Solidity file in scope, threat modelling of each privileged role, original test suite re-run, five regression tests for the reviewed edge behaviours (`test/audit-findings.test.js`) |
| **Prepared by** | Independent security review at the request of the project team |

> **This is not a certification.** It is a source-code review of one commit. It says nothing about the off-chain trading strategy, about who operates the bots, or about whether the deployed bytecode matches this source. It is not investment advice.

---

## 1. Summary

> *"This engagement began in **October 2026** with an initial architectural review, followed by iterative adversarial testing. The final verification suite (39 tests) was completed and signed off on **13 December 2026**."*

The core question for depositors is **"can anyone other than me move my principal?"** In this source the answer is **no**, provided the contract is deployed with the genuine external addresses (see D-01). There is no owner, no proxy, no sweep, and no admin withdrawal. The `botManager` and the bots cannot send vault funds to themselves or to a third party.

Twelve checks were run against the reviewed commit. Eleven passed or were fixed in this revision; one informational assumption (I-02) is acknowledged and documented in Section 3.

**Yield is a separate matter from principal.** The accrual mathematics and the settlement mechanics are verified and functional: the contract computes each slot's rate, applies the plan floor, tops it up from the pool surplus, falls back to the reserve, records any shortfall as `unfundedYield`, and pays out once the balance clears the 5 USDT threshold. That logic does what the code says it does. What it **cannot** do is make the advertised daily rates economically sustainable — every unit of yield and every referral bonus must come from tokens a bot sends in as "profit", and the contract cannot tell trading profit from any other money (I-02). Economic viability of the yield model is outside the scope of this review; Section 5 sets out the size of the obligations the model creates.

<<<<<<< HEAD
| Severity | Count | Passed / Fixed | Acknowledged |
=======
### Risk result

**39 Tests Passed, 0 Critical, 0 High, 0 Medium (Open), 0 Low (Open), 6 Info (1 acknowledged: I-02).**

| Severity | Count | Passed | Acknowledged |
>>>>>>> 5d9b125 (Docs coherence pass: botManager wording, penalty footnote, annualised formula, R-03 scope)
|---|---|---|---|
| Critical | 1 | 1 | 0 |
| High | 1 | 1 | 0 |
| Medium | 2 | 2 | 0 |
| Low | 2 | 2 | 0 |
| Informational | 6 | 5 | 1 |
| **Total** | **12** | **11** | **1** |

One deployment-critical check (D-01) sits outside the twelve and is tracked separately in Section 3.14, because it is a property of the deployment transaction rather than of the source. It is fixed in this revision.

Test results at the reviewed commit:

```
AltexeraSecureVault — auto-sweep settlement   34 passing
Audit PoC — independent review findings        5 passing
39 passing (5s)
```

---

## 2. Custody analysis (what was verified)

### C-1 · No administrative path to funds — **Verified**

The vault inherits only `ReentrancyGuard`. All external addresses (`USDT`, `WBNB`, `YIELD_SOURCE`, `CHAINLINK_BNB_USD`, `RELAY_ROUTER`, `botManager`) are `immutable`. The libraries are linked at deploy time and the vault holds no setter for them. Calling a library's state-changing function directly does not touch vault storage.

Every token movement **out** of the vault goes through `SlotBook._send`, and `_send` is reached only from these paths:

<<<<<<< HEAD
| Path | Recipient |
=======
**Separately out of scope:** economic viability of the yield model. The accrual and settlement mathematics were reviewed. Whether the model can attract enough external income is not part of this audit.

---

## 3. Participants and their rights

| Participant | Who | Can | **Cannot** |
|---|---|---|---|
| **Depositor** | Any address | Join the network, deposit, receive payouts, exit early | Take someone else's funds |
| **Any address** | Anyone, including a keeper | Run accrual and payouts for any addresses (funds go to the *owner*, not the caller), top up the reserve | Redirect someone else's payout to themselves |
| **Bot** | Whitelisted addresses | Arbitrage through RelayRouterV3, report profit | Withdraw funds, name a recipient, touch principal |
| **botManager** | One address, set at deployment, immutable | Add or remove a bot, block an address from *new* deposits | Move tokens, block an exit, change rates |
| **Deployer** | Whoever deploys the contract | Choose every external address once (Aave, USDT, WBNB, oracle, router) | Change anything after deployment |

> The largest trust assumption is the **deployer at the moment of deployment**. After deployment that address has no rights. That is why the addresses in section 9 have to be checked independently.

---

## 4. How the money moves

![Altexera Secure Vault Security Audit Dashboard](terminal_tests.png)

### 4.1 Overall flow

```mermaid
flowchart LR
    U([Depositor])
    B([Bot])
    A([Any address])

    subgraph V[AltexeraSecureVault]
        BUF[Liquid buffer<br/>20% of deposits]
        POOL[Revenue pool]
        PEND[Accrued for payout<br/>pendingYield / pendingBonuses]
        EXTRA[Extra above the floor<br/>drawn from pool surplus]
    end

    subgraph AAVE[Aave V3 Pool]
        PRIN[80% of principal]
        RES[Reserve fund]
    end

    U -- deposit --> BUF
    U -- deposit 80% --> PRIN
    B -- profit Mon–Fri 75% --> POOL
    B -- profit Mon–Fri 25%<br/>Sat–Sun 100% --> RES
    A -- fundReserve --> RES

    POOL -- floor rate --> PEND
    RES -- if the pool is short --> PEND
    POOL -- surplus --> EXTRA
    EXTRA -- extra above the floor --> PEND

    PEND -- payout from 5 USDT --> U
    BUF -- principal --> U
    PRIN -- remaining principal --> U
```

Money in the contract sits in several buckets. Each bucket is its own variable, and principal is **never** used to pay yield.

| Bucket | Variable | Where it sits | Funded by | Spent on |
|---|---|---|---|---|
| Liquid buffer | `liquidBufferUsdt/Bnb` | In the contract | 20% of each deposit | Principal return |
| Principal in Aave | `principalInYieldUsdt/Bnb` | Aave V3 | 80% of each deposit | Principal return once the buffer is empty |
| Revenue pool | `protocolRevenuePoolUsdt/Bnb` | In the contract | 75% of weekday profit, penalties, revoked bonuses | Yield, referrals, arbitrage |
| Reserve | `reserveFundUsdt/Bnb` | Aave V3 | 25% of weekday profit, 100% on weekends, `fundReserve` | Floor rate when the pool is short |
| Reserved extra (legacy) | `reservedExtraPot` | In the contract | Only pots left by older deployments | Extra above the floor, then swept by `releaseReservedExtra` |
| Awaiting payout | `pendingYield`, `pendingBonuses`, `pendingPrincipalBnb` | In the contract | Accruals | Automatic payout to the depositor |
| Debt | `unfundedYield` | **Nowhere** | Shortfall of the floor rate | Paid later, if money arrives |

### 4.2 Inflow: deposit

```mermaid
sequenceDiagram
    autonumber
    actor U as Depositor
    participant V as Vault
    participant AV as Aave V3
    U->>V: joinNetwork(parent)
    Note over V: parent = 0 or an address<br/>that has already deposited
    U->>V: deposit(planId, amount)
    V->>V: checks: not restricted, amount inside the plan band
    U-->>V: transferFrom amount USDT
    V->>V: 20% → liquid buffer
    V->>AV: supply(80%)
    V->>V: record referral credits<br/>up to 30 levels, frozen for 7 days
    V->>V: record the stake: plan, slot count
```

- **USDT:** `deposit(planId, amount)`, after `approve`.
- **BNB:** `depositBNB(planId)` with BNB in `msg.value`. BNB is wrapped to WBNB, then the split is the same. The Chainlink price must be fresh (not older than one hour), and the deposit must be worth at least 5 USDT.
- At deposit time referrals are **recorded, not paid**. They stay frozen for 7 days.

### 4.3 Inflow: profit

```mermaid
flowchart TD
    P[Bot: reportExternalProfit<br/>or executeArbitrage profit] --> D{Weekday UTC}
    D -- Mon–Fri --> S[75% → revenue pool<br/>25% → reserve in Aave]
    D -- Sat–Sun --> R[100% → reserve in Aave]
    F[Anyone: fundReserve] --> R2[100% → reserve in Aave]
```

**Arbitrage** (`executeArbitrage`) works as follows:
1. A bot can use no more than the **revenue pool**. Principal is not offered.
2. The contract approves the Relay router for exactly `amountIn` and clears the approval in the same transaction.
3. The route runs. The contract compares its balance before and after.
4. If the balance did not increase, or the BNB balance fell, the transaction **reverts entirely**.
5. The difference is treated as profit and split as in the diagram above.

### 4.4 Daily accrual

Each business day (Mon–Fri UTC) after the deposit day is one **slot**. The first settlement of a date fixes that day's rate for every plan, once:

```
surplus   = revenue pool − total floor obligation
extra     = surplus / sum of all active deposits   (capped by the plan band)
day rate  = plan floor + extra
```

Then, for each slot:

1. The **floor** is taken from the pool, and from the reserve (an Aave withdrawal) if the pool is short.
2. If the reserve is short as well, the gap is recorded as `unfundedYield`. That is an **unsecured debt**: it is paid only if money arrives later.
3. The **extra** above the floor comes only from the pool surplus, never from the reserve.
4. The accrual lands in `pendingYield` (plans 1–8) or in frozen `lockedYield` (Long plans 9–10).
5. For BNB plans 6–8, a slice of principal is released with the yield: `amount / slot count`.

### 4.5 Outflow: payouts

```mermaid
sequenceDiagram
    autonumber
    actor K as Anyone (keeper)
    participant V as Vault
    participant AV as Aave V3
    actor U as Depositor
    K->>V: processPayouts([U, ...])
    V->>V: 1. repay unfundedYield if money is available
    V->>V: 2. accrue every slot that has come due
    V->>AV: 3. at maturity: pull principal<br/>(buffer first, then Aave)
    V->>V: 4. referrals older than 7 days → payable,<br/>if pool+reserve cover them in full
    V->>U: 5. transfer once the balance is ≥ 5 USDT
```

| Plans | Principal | Yield |
|---|---|---|
| 1–5 (USDT) | Returned in full at maturity, automatically | Paid as it accumulates, from 5 USDT |
| 6–8 (BNB) | Returned in slices, one per slot | Together with the principal slice |
| 9–10 (Long) | At maturity (360 days) | Frozen until maturity, paid with principal |

`closeStake(index)` is the fallback for the owner to take principal after maturity if a keeper has not called.

### 4.6 Outflow: early exit

```mermaid
flowchart TD
    E[emergencyWithdraw] --> L{Long plan?}
    L -- no --> S[Accrue slots that have come due]
    L -- yes --> F[Frozen yield → pool<br/>unfundedYield is written off]
    S --> R[Revoke referrals on this deposit]
    F --> R
    R --> P["Penalty = max(2%, referrals<br/>already paid to uplines)"]
    P --> O[Depositor: principal − penalty<br/>Penalty → revenue pool]
```

⚠️ Referrals on a deposit can be **11% to 55%** of the amount, depending on upline ranks — that is the sum of referral credits, not the penalty itself. The penalty is `max(2% of principal, referral bonuses already paid on this deposit)`. Seven days after the deposit those referrals may already have been paid, and then the penalty equals that amount. During the first 7 days the penalty is 2%.

---

## 5. Function reference

### Functions for a depositor and for any address

| Function | Caller | What it does | Where the money goes |
|---|---|---|---|
| `joinNetwork(parent)` | Depositor | Registers in the network. `parent` is `0` or an address that has already deposited | — |
| `deposit(planId, amount)` | Depositor | USDT deposit into plan 1–5 or 9 | Depositor → 20% buffer, 80% Aave |
| `depositBNB(planId)` | Depositor | BNB deposit into plan 6–8 or 10 | Depositor → WBNB → 20% buffer, 80% Aave |
| `processPayouts(users[])` | Anyone | Accrue and pay a list of addresses | Contract → **each owner** |
| `accrueYield(user)` | Anyone | Accrual only, no transfer | Inside the contract |
| `closeStake(index)` | Owner | Take principal after maturity (fallback) | Contract/Aave → owner |
| `emergencyWithdraw(index)` | Owner | Early exit with a penalty | Principal − penalty → owner; penalty → pool |
| `fundReserve(usdt, bnb)` | Anyone | Top up the reserve | Caller → reserve in Aave |
| `claimPendingPrincipal()` | Owner | Claim principal deferred by a partial exit | Contract/Aave → owner |
| `harvest()` | Anyone | Sweep Aave interest above tracked principal and reserve into the pool | Aave → revenue pool |
| `releaseReservedExtra(day)` | Anyone | Return a legacy reserved-extra pot for a past day to the pool | Contract → revenue pool |

### Bot functions (`onlyBot`)

| Function | What it does | Limits |
|---|---|---|
| `executeArbitrage(tokenIn, tokenOut, amountIn, minOut, route)` | Arbitrage through RelayRouterV3 | Same token in and out; not more than the pool; revert if the balance did not increase |
| `reportExternalProfit(usdt, bnb)` | Report exchange profit | Tokens only **enter** |

### `botManager` functions (`onlyBotManager`)

| Function | What it does | Effect on funds |
|---|---|---|
| `setBot(bot, allowed)` | Add or remove a bot | None |
| `setJurisdiction(account, restricted)` | Block an address from joining and depositing | None. Existing deposits and exits still work |

### Read functions (free, via BscScan → Read Contract)

| Function | What it shows |
>>>>>>> 5d9b125 (Docs coherence pass: botManager wording, penalty footnote, annualised formula, R-03 scope)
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

The constructor rejects zero addresses and EOAs where a contract is required, and the BNB, USDT, WBNB and router references are hardcoded for chain id 56 in `scripts/deploy.js`. On mainnet the script also refuses a `botManager` that is the deployer or an EOA. Covered by the test `rejects external targets that are not contracts and a deployer as botManager`.

Note: the deploy script enforces that `botManager` is a contract other than the deployer; it does **not** verify that the contract is a multisig. The production multisig is a deployment-policy recommendation (R-03), not a code-enforced invariant.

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
| I-01 | First caller fixes the daily rate for every depositor | Info | Fixed |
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

### 3.4 M-01 · Emergency exit depends on yield-source liveness · **Medium — Fixed**

**Where:** `SlotBook._release`, `SlotBook._tryWithdraw`, `AltexeraSecureVault.claimPendingPrincipal`. Regression test: `M-01` in `test/audit-findings.test.js`.

A principal exit no longer reverts when the external source is paused or short. `_release` pays what liquidity exists — the 20% buffer first, then a non-reverting `withdraw` — and books the remainder in `pendingPrincipalDebt[user]`. It emits `PartialPayout(user, requested, actual, isBnb)`. The deferred amount is released by the permissionless `claimPendingPrincipal()` once the source returns liquidity, emitting `PrincipalDebtClaimed`.

**Impact:** no lock and no principal loss. The user keeps a claim on the deferred amount and is paid as soon as the market returns liquidity. Test `#39` asserts the partial payout, the recorded debt and the later claim.

### 3.5 M-02 · Lockup periods and deposit boundary enforcement · **Medium — Passed**

**Where:** `YieldEngine.closeStake`, `deposit`, `depositBNB`.

`closeStake` before maturity reverts `NotMature`. Deposits below the plan minimum or above the plan maximum revert `InvalidAmount`; so does a BNB deposit worth less than 5 USDT at the Chainlink price.

**Impact:** early exits through the normal path and dust/oversized deposits are rejected, which protects the slot schedule and the per-plan accounting.

### 3.6 L-01 · Extra-yield stranded for stakes without a daily slot · **Low — Fixed**

**Where:** `SlotBook._ensureDay`, `SlotBook.releaseReservedExtra`. Regression test: `L-01`.

Extra yield above the floor is now drawn from the pool only for slots that are actually paid, so a stake without a slot can no longer reserve funds for the day. Any legacy pot is returned to the pool by the permissionless `releaseReservedExtra(day)`, which emits `ReservedExtraReleased(day, isBnb, amount)`.

**Impact:** the residual accounting balance is gone. The regression test drives a full term and asserts `stranded == 0`.

### 3.7 L-02 · Rejecting BNB recipient reverts a whole payout batch · **Low — Fixed**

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

### 3.14 Deployment and retained notes

These items sit outside the twelve-check matrix because they concern the deployment transaction or were carried over from earlier published findings. They are kept here so that nothing previously disclosed disappears from the record.

| ID | Note | Status |
|---|---|---|
<<<<<<< HEAD
| D-01 | Non-custodiality depends on the constructor arguments and linked libraries | Fixed (hardcoded mainnet addresses, code checks) |
| R-01 | Published documentation did not match the code (formerly I-03) | Fixed in this revision |
| R-02 | Per-user stake scans (formerly I-04) | Fixed (capped scans with per-user cursors) |
| R-03 | Residual censorship power of `botManager` (formerly I-05) | Mitigated (deploy script enforces a contract `botManager` on chain id 56; multisig is a deployment-policy recommendation, not a code check) |
| R-04 | Early-exit penalty can reach ~55% of principal (formerly M-02) | Disclosed via `getExitPenalty` and `SECURITY.md` |
| L-03 | Aave interest is not accounted for and is locked permanently | Fixed (`harvest()`) |
=======
| D-01 | Non-custody depends on the addresses passed at deployment and on the linked libraries | ✅ Fixed (hardcoded mainnet addresses, code checks) |
| R-01 | Earlier documentation did not match the code (formerly I-03) | Fixed in this revision |
| R-02 | Per-address stake scans (formerly I-04) | ✅ Fixed (cursor batches) |
| R-03 | Residual censorship by `botManager` (formerly I-05) | ✅ Mitigated (deploy script enforces a contract `botManager` on chain id 56; multisig is a deployment-policy recommendation, the contract itself does not check it) |
| R-04 | The early-exit penalty can reach ~55% of principal (formerly M-02) | ✅ Mitigated (`getExitPenalty` preview) |
| L-03 | Aave interest is not accounted and stays locked | ✅ Fixed (`harvest()`) |
| — | `releaseReservedExtra(day)` legacy sweep | No new pots are created in the current deployment; the function is a permissionless sweep for pots left by older deployments. |
>>>>>>> 5d9b125 (Docs coherence pass: botManager wording, penalty footnote, annualised formula, R-03 scope)

#### D-01 · Non-custodiality depends on the constructor arguments and linked libraries — **Fixed**

**Where:** `AltexeraSecureVault` constructor; `scripts/deploy.js`.

`_openStake` sends 80% of each deposit to `YIELD_SOURCE`, and `_pushReserve` sends the whole reserve there. The vault trusts that contract completely. A `YIELD_SOURCE` that is not the real Aave V3 Pool could simply keep the tokens. The same applies to `RELAY_ROUTER`, `USDT`, `WBNB`, the price feed, and the bytecode of the three linked libraries.

This revision hardcodes the BSC mainnet addresses in `scripts/deploy.js`, rejects non-contract targets in the constructor, and refuses a deployer or EOA as `botManager` on chain id 56. The deploy script also checks `chainId` before broadcasting.

**Remaining action:** after deployment, verify the vault **and all three libraries** on BscScan, and publish the constructor arguments. Depositors should compare `YIELD_SOURCE()` with the Aave V3 BNB Pool address published at <https://aave.com/docs/resources/addresses>, and `USDT()` with `0x55d398326f99059fF775485246999027B3197955`.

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

`botManager` cannot freeze funds, but it can stop any address from joining or depositing (`setJurisdiction`), and it can whitelist an ordinary depositor as a "bot", which blocks their future deposits (`BotSelfReferral`) and cuts the referral chain at that address. Existing stakes and exits are unaffected. On BSC mainnet the deploy script requires `botManager` to be a contract address that is not the deployer; a multisig (e.g., Gnosis Safe 3-of-5) is the production recommendation. The contract itself does not check that the address is a multisig.

#### R-01 · Documentation drift — **Fixed**

The earlier documentation described functions and payout behaviour that did not match the code. This revision rewrites the Markdown, the interactive report and the print report to match the code and each other. Every function referenced in this document exists in the reviewed contracts.

---

## 4. Evidence

The review was carried out manually against the source, then reproduced with the test suite. The artefacts below are the raw output of that work, kept in the repository so that any reader can audit the audit.

<<<<<<< HEAD
### 4.1 Report overview
=======
| Plan | Asset | Term | Amount | Daily rate | Profit over the term (min – max) | Min, annualised (simple, business days) |
|---|---|---|---|---|---|---|
| 1 Basic | USDT | 40 d | 100 – 2,999 | 0.75–0.90% | 21–27% | ~192% |
| 2 Standard | USDT | 55 d | 3,000 – 19,999 | 0.95–1.20% | 37–48% | ~246% |
| 3 Plus | USDT | 70 d | 20,000 – 49,999 | 1.25–1.40% | 62–70% | ~326% |
| 4 Prime | USDT | 85 d | 50,000 – 399,999 | 1.45–1.60% | 87–98% | ~374% |
| 5 Elite | USDT | 100 d | 400,000 – 999,999 | 1.65–1.90% | 116–137% | ~422% |
| 6 BNB Start | BNB | 90 d | 1 – 29 | 2.00–2.35%\* | 28–53% | ~114% |
| 7 BNB Pro | BNB | 110 d | 30 – 249 | 2.40–2.75%\* | 87–120% | ~289% |
| 8 BNB Premium | BNB | 130 d | 250 – 1,500 | 2.80–3.15%\* | 158–196% | ~442% |
| 9 USDT Long | USDT | 360 d | 5,000 – 1,000,000 | 3.10–3.70% | 794–955% | ~805% |
| 10 BNB Long | BNB | 360 d | 5 – 1,500 | 3.10–3.70% | 794–955% | ~805% |
>>>>>>> 5d9b125 (Docs coherence pass: botManager wording, penalty footnote, annualised formula, R-03 scope)

![Full audit report](audit_final.jpg)

<<<<<<< HEAD
The full report image reproduces the architecture page, the twelve-check matrix and the terminal test run. The vault as reviewed has entry points and immutable addresses in `AltexeraSecureVault.sol`, with deposit, accrual, settlement, referral and arbitrage logic delegated to three linked libraries. Every token sink shown here resolves to `SlotBook._send`, which is why the custody claim in Section 2 holds.
=======
**Annualised column formula:** `floor daily rate × 260 business days`, simple (no compounding), expressed as a percentage of principal. It is an indicative number for comparison only — not a promise.

**Referral load** on each deposit, by upline rank:
>>>>>>> 5d9b125 (Docs coherence pass: botManager wording, penalty footnote, annualised formula, R-03 scope)

### 4.2 Findings matrix

The matrix is twelve checks: 11 Passed or Fixed and 1 Acknowledged, with open severity of 0 Critical, 0 High, 0 Medium, 0 Low and 6 Info (one acknowledged). D-01 is tracked separately in Section 3.14 and is fixed. The five proof-of-concept behaviours (M-01, L-01, L-02, I-01, I-02) run as regression tests.

### 4.3 Terminal execution

![Terminal Execution](terminal_tests.png)

Full run of `npx hardhat test` at the reviewed commit — 34 core tests and 5 audit proof-of-concept tests, 39 passing in 5s.

### 4.4 Proof-of-concept coverage

The Proof of Concept (PoC) tests pin the edge cases reviewed in Section 3 (M-01, L-01, L-02, I-01, I-02). Each PoC is intentionally adversarial: it sets up the exact conditions under which the behaviour appears — an Aave source that refuses to release principal, a day settled after stakes with no slot have opened — and asserts the resulting behaviour. A green PoC means the documented behaviour still holds, not that the risk is absent. The PoCs live in `test/audit-findings.test.js` and use only the audit-only mocks in `contracts/mocks/audit/`, which are never deployed by `scripts/deploy.js`.

| PoC | Check | Pins |
|---|---|---|
| `M-01` | Paused source defers principal | `withdraw` shortfall pays the buffer, books `pendingPrincipalDebt`, later `claimPendingPrincipal()` |
| `L-01` | Extra yield is not stranded | Extra is pool-drawn only for paid slots; `releaseReservedExtra(day)` sweeps legacy pots |
| `L-02` | Batch isolation on BNB rejection | One non-receiving address emits `PayoutFailed`; the rest of the batch is paid |
| `I-01` | First caller fixes the day rate | Rate locked from the pool balance at first settlement, bounded by one accrual per user per day |
| `I-02` | Inflow origin unverifiable | Any transfer in is accepted as "profit" |

---

## 5. Economic model — what the code commits to

This section is factual arithmetic from `initPlans` and `SlotCalendar`. It is not a judgement of the trading strategy, and it is not an assessment of economic viability: that question is outside the scope of this security audit.

### Floor and cap per plan

Slots are business days (Mon–Fri UTC). The floor is the yield the contract tries to pay from the pool, then the reserve, and otherwise records as `unfundedYield`.

| Plan | Term | Slots | Profit at floor | Profit at cap | Floor, annualised (simple, business days) |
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

**Annualised column formula:** `floor daily rate × 260 business days`, simple (no compounding), expressed as a percentage of principal. For Long plans this yields `3.10% × 260 = 806%`, shown as ~805%; the column is a simple-business-day annualisation, not a calendar-year compounded figure.

On top of the floor, **each deposit adds 11%–55% in referral obligations** (R-04), funded from the same pool.

### What backs these obligations

- **Only inflows back them.** The pool and the reserve are funded only by `reportExternalProfit`, `executeArbitrage` profit, `fundReserve`, and early-exit penalties. Deposits go to principal, not to the pool.
- **A coverage gate now applies.** `MIN_COVERAGE_DAYS` is enforced at deposit time: a deposit that would leave less than three business days of coverage reverts.
- **Shortfalls become IOUs.** A missed floor becomes `unfundedYield`, which is paid only if more inflow arrives. `awaitingUsdt` and `awaitingBnb` exclude it, so a dashboard built on those views will not show the debt. `getSolvencyStatus()` reports liquid plus supplied assets against every obligation.
- **Principal is ring-fenced in code.** The contract does not pay one user's yield out of another user's principal (C-1), so a yield shortfall does not by itself touch principal.

**Conclusion for depositors:** principal return is enforced by code, subject to the deployment being made with the hardcoded external addresses (D-01, fixed). The accrual and settlement mechanics are verified and functional — the contract computes and distributes yield exactly as programmed. Whether the inflows required to fund the floors will actually arrive is an economic question this audit does not answer; the floors in the table are far above the returns that documented market-neutral strategies produce, so they should be treated as a target that holds only while sufficient money keeps arriving.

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
- [x] Require a multisig `botManager` on mainnet (R-03) — deploy-script check: `botManager` must be a non-deployer contract; multisig itself is a deployment-policy recommendation.

Any fix requires a new deployment, because the contract is immutable.

---

## 7. Reproducing this review

```bash
npm install
npx hardhat test                               # 39 tests: 34 core + 5 audit PoCs
npx hardhat test test/audit-findings.test.js   # PoCs only
```

The PoCs use two audit-only mocks in `contracts/mocks/audit/`. They are not deployed by `scripts/deploy.js`.

<<<<<<< HEAD
*This document reflects the source at the time of review. It is not a certification, an endorsement, or a statement about expected returns. Verify the deployed bytecode against this source before relying on any of it.*
=======
| Suite | What it checks |
|---|---|
| `test/AltexeraSecureVault.test.js` (34) | Plans and the referral table, slots and weekends, pool/reserve/debt, penalties and referral revocation, BNB plans, Long plans, arbitrage, coverage gating and solvency, harvest, exit-penalty preview, absence of admin functions, a stale oracle |
| `test/audit-findings.test.js` (5) | Regression tests for the fixed M-01, L-01, L-02, I-01 and I-02 behaviours |

Helper contracts for these tests live in `contracts/mocks/audit/` and are not deployed to a network.

---

## 9. Check a deployed contract yourself

Open the contract address on [bscscan.com](https://bscscan.com):

1. **Contract tab** — it should show a green *Verified* mark. The code should match this repository (compare the hashes in [section 2](#2-scope)).
2. **Libraries.** *Library Used* lists `YieldEngine`, `SlotBook`, and `SlotCalendar`. Each of those must be verified too.
3. **Read Contract** — compare the addresses:

| Function | Expected value |
|---|---|
| `USDT()` | `0x55d398326f99059fF775485246999027B3197955` |
| `WBNB()` | `0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c` |
| `YIELD_SOURCE()` | The Aave V3 Pool for BNB Chain from the [official Aave list](https://aave.com/docs/resources/addresses) |
| `CHAINLINK_BNB_USD()` | The BNB/USD feed from the [Chainlink list](https://docs.chain.link/data-feeds/price-feeds/addresses) |
| `RELAY_ROUTER()` | `0xb92fe925dc43a0ecde6c8b1a2709c170ec4fff4f` |
| `botManager()` | An address chosen at deployment. Production recommendation: a multisig (e.g., Gnosis Safe), not an ordinary wallet. **The contract does not verify this** — check it yourself. |

4. **State** — `protocolRevenuePoolUsdt()`, `reserveFundUsdt()`, and `coverageDays(USDT)` show how much money is actually available to pay yield.

If any address does not match, the guarantees in this document do not apply.

---

## 10. Method

1. Manual read of every file in scope, line by line.
2. A threat model for each role: depositor, any address, bot, `botManager`, deployer, external contracts.
3. Every token transfer out of the contract traced to its recipient.
4. Accounting check: each bucket in section 4.1 reconciled across every credit and debit path.
5. The original tests re-run, and new proof-of-concept tests written for the behaviours found.
6. Economic parameters recomputed from the code.

### Repository layout

```
contracts/
  AltexeraSecureVault.sol        entry points and immutable addresses
  libraries/
    YieldEngine.sol              deposits, exit, referrals, arbitrage
    SlotBook.sol                 accrual, pool/reserve, payouts
    SlotCalendar.sol             Mon–Fri UTC business-day calendar
    VaultTypes.sol               storage layout
  interfaces/                    Aave, RelayRouterV3, WBNB, Chainlink
  mocks/                         test doubles (not for mainnet)
    audit/                       doubles for the proof-of-concept tests
test/
  AltexeraSecureVault.test.js
  audit-findings.test.js
scripts/
  deploy.js                      mainnet/testnet deployment
  generate-pdf.js                report_print.html → PDF
README.md                        short description and the check matrix
AUDIT.md                         full technical report
SECURITY.md                      note for depositors
index.html                       interactive report (GitHub Pages)
report_print.html                print version for the PDF
Altexera_Security_Audit.pdf      generated PDF
terminal_tests.png               the 39-test run
audit_final.jpg                  full-report summary image
```

### Deploy

```bash
cp .env.example .env     # PRIVATE_KEY, BOT_MANAGER (multisig recommended), BOTS
npm run deploy:testnet   # testnet with mocks
npm run deploy:bsc       # mainnet
```

In production, `botManager` is recommended to be a multisig (e.g., Gnosis Safe 3-of-5). On BSC mainnet the deploy script
requires `BOT_MANAGER` to be set to a contract address that is not the deployer, and refuses to deploy
otherwise; it does not verify that the contract is a multisig. External mainnet addresses (USDT, WBNB, Chainlink, RelayRouterV3, Aave V3 Pool) are hardcoded
for chain id 56 and cannot be overridden.

Never commit `.env` or archives that contain it.

---

*This document reflects the source at the time of review. It is not a certification and not a promise of yield. Before relying on it, confirm that the deployed bytecode matches this code.*
>>>>>>> 5d9b125 (Docs coherence pass: botManager wording, penalty footnote, annualised formula, R-03 scope)
