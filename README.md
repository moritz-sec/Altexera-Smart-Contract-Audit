# Altexera Secure Vault

> 🔗 **[View the interactive web version](https://moritz-sec.github.io/Altexera-Smart-Contract-Audit/)**
> 📄 **[Download the PDF report](./Altexera_Security_Audit.pdf)**

**Smart-contract review and a description of how funds move**

[![Tests](https://img.shields.io/badge/tests-48%20passing-brightgreen)](#8-tests)
[![Solidity](https://img.shields.io/badge/solidity-0.8.24-363636)](./hardhat.config.js)
[![Critical](https://img.shields.io/badge/critical-0-brightgreen)](#6-findings)
[![High](https://img.shields.io/badge/high-0-brightgreen)](#6-findings)
[![Medium](https://img.shields.io/badge/medium-0-brightgreen)](#6-findings)
[![Low](https://img.shields.io/badge/low-0-brightgreen)](#6-findings)
[![Info](https://img.shields.io/badge/info-6-lightgrey)](#6-findings)
[![Non-custodial](https://img.shields.io/badge/custody-non--custodial-brightgreen)](#1-summary)
[![Network](https://img.shields.io/badge/network-BNB%20Smart%20Chain-F0B90B)](https://bscscan.com/)

![Hardhat terminal output: 48 tests passing](terminal_tests.png)

*Altexera Secure Vault - self-published security review by the repository maintainer (48 tests passing; not a third-party audit)*

> This document explains, in plain language, how the contract is built, where money goes at each step, and what each participant can and cannot do. The full technical report, with code references, is in [`AUDIT.md`](./AUDIT.md). The depositor note is in [`SECURITY.md`](./SECURITY.md).
>
> **This is not a certification and not investment advice.** The review covers the reviewed source state described below. The off-chain trading strategy was not reviewed.
>
> **Disclosure — not an independent audit.** This review is written and published by the maintainer of this repository (`moritz-sec` / Moritz Schneider), the same account that owns the repository and authored its commits. It is a self-review, not an engagement by a third-party firm, and not a certification.

---

## Contents

1. [Summary](#1-summary)
2. [Scope](#2-scope)
3. [Participants and their rights](#3-participants-and-their-rights)
4. [How the money moves](#4-how-the-money-moves)
5. [Function reference](#5-function-reference)
6. [Findings](#6-findings)
7. [Economics: what is promised and what backs it](#7-economics-what-is-promised-and-what-backs-it)
8. [Tests](#8-tests)
9. [Check a deployed contract yourself](#9-check-a-deployed-contract-yourself)
10. [Method](#10-method)

---

## 1. Summary

**Altexera Secure Vault is fully non-custodial.** It has no owner, no admin withdrawal, no `sweep`, no proxy, and no way to change the code after deployment. Funds leave the contract only to the stake owner: at maturity, through daily payouts, or on an early exit. Neither `botManager`, nor the bots, nor the deployer can send money to themselves or to a third party.

> *"This review began in **October 2026** with an initial architectural review, followed by iterative adversarial testing. The final verification suite (48 tests) was completed on **17 December 2026**."*

| Parameter | Value |
|---|---|
| Project | Altexera Secure Vault |
| Type | Fixed-term USDT/BNB deposits with daily accrual and a referral network |
| Network | BNB Smart Chain (chain id 56) |
| Language | Solidity 0.8.24, optimizer 200, `viaIR` |
| Custody | **Fully non-custodial** (no admin withdrawal) |
| Upgradeability | **None** (no proxy; libraries are linked once at deployment) |
| Owner (`owner`) | **None** |
| Admin withdrawal | **None** |
| Review Period | October 2026 – December 2026 |
| Review date | 17 December 2026 |
| Base commit | `df3d5717126e0a0e43e5c5e3fe173baa0cd03a52` plus the R-1–R-3 settlement fixes (commit `5009efc`) |

### What was confirmed, and what is out of scope

> **Confirmed:** the accrual mathematics and the yield-distribution mechanics work as written. The contract computes each slot's yield and distributes it by the rules in the code — the floor from the pool, then from the reserve, the extra from the pool surplus, and a payout once the balance reaches 5 USDT. That is confirmed by the 34-test core suite, by 5 proof-of-concept tests, by 6 ALT regression tests and by 3 settlement-regression tests.
>
> **Out of scope:** economic sustainability of the yield model. This review does not judge whether outside inflows are enough to fund the advertised rates, or whether the trading strategy is profitable. It confirms that the code calculates and pays as programmed. It does not confirm that the advertised rates are achievable in the market.

### Risk result

**48 Tests Passed, 0 Critical, 0 High, 0 Medium (Open), 0 Low (Open), 6 Info (1 acknowledged: I-02).**

| Severity | Count | Passed | Acknowledged |
|---|---|---|---|
| 🔴 Critical | 1 | 1 | 0 |
| 🟠 High | 1 | 1 | 0 |
| 🟡 Medium | 5 | 5 | 0 |
| 🔵 Low | 2 | 2 | 0 |
| ⚪ Informational | 6 | 5 | 1 |
| **Total** | **15** | **14** | **1** |

Outside the check matrix: ✅ **D-01 — deployment check** (fixed at the deploy-script level). For chain id 56, `scripts/deploy.js` pins the mainnet addresses (USDT, WBNB, Chainlink, RelayRouterV3, Aave pool). The contract stores them as immutable constructor arguments — not as constants in the contract body — so the same bytecode could be deployed with other addresses by a different script. The constructor rejects non-contracts, and the deploy script refuses a deployer or EOA as `botManager`. Verify the deployed contract on BscScan. Details are in [section 6](#6-findings).

### Three points that matter

1. ✅ **Nobody except the depositor can take the principal.** There is no owner, no admin withdrawal, no `sweep`, and no upgrade. Bots can only *add* money.
2. ⚠️ **That holds only if the deployment is honest and Aave is live.** 80% of every deposit is stored in Aave V3 at the address set at deployment. If that address is not the real pool, principal is at risk; if Aave stops withdrawals, an exit pays the liquid buffer and books the rest as `pendingPrincipalDebt`, claimable when liquidity returns. See [D-01](#6-findings) and [M-01](#6-findings).
3. ℹ️ **Scope note: economic sustainability of the yield is outside this review.** The code accrues and distributes yield correctly, but payouts come from tokens the bots send in, and the contract cannot check that those tokens are trading profit. See [section 7](#7-economics-what-is-promised-and-what-backs-it).

---

## 2. Scope

| File | Lines | SHA-256 |
|---|---|---|
| `contracts/AltexeraSecureVault.sol` | 493 | `9e786a09262ea55fd83eff89f2cf1084225c2a0e5174bfcd0e79d6ea61cc32ea` |
| `contracts/libraries/YieldEngine.sol` | 618 | `f45be0cfda626afa98f05ad1dbdf0673423901828a81b7b119182c1344f16951` |
| `contracts/libraries/SlotBook.sol` | 708 | `7ac46f9ef3f21261617c001db12df563ffb5aa1b4e69558d0f7edbdfabe1fa00` |
| `contracts/libraries/SlotCalendar.sol` | 51 | `074da604269189caf7a7c688fd8453dd5cc155ef58782f809f062434c547d397` |
| `contracts/libraries/VaultTypes.sol` | 126 | `0e1aac106e1621f1e2f4a3ba4d0e4ad46ee47727b18420eaa00472c6df7ef07e` |
| `contracts/interfaces/AggregatorV3Interface.sol` | 17 | `e95289aef6e83e413dd759b2b2923aebb029653456c11751e3ce53cf38078389` |
| `contracts/interfaces/IAaveV3Pool.sol` | 27 | `ae8c57b416ab52265e0feec95809c3baf3da3579461ab400d1d44d6bf1131d14` |
| `contracts/interfaces/IRelayRouterV3.sol` | 25 | `1606b459e59c12e8a02b0796d4c258ced427814ff966b4880d4e133f7ad23b22` |
| `contracts/interfaces/IWBNB.sol` | 11 | `de3d294eea287025d4d68fe4cd4d5b1ab3ca382e23d85b8b219d9276d1f8d3fe` |
| `contracts/interfaces/IYieldSource.sol` | 14 | `b0626a4418ec96f536529d99b58282a843862721bb643f2bd5ad54b3c5697a3c` |

The hashes let you confirm you are reading the same code that was reviewed: `sha256sum contracts/AltexeraSecureVault.sol contracts/libraries/*.sol contracts/interfaces/*.sol` on Linux or macOS (LF checkout). All values above are SHA-256 of the LF-normalized source — the exact bytes stored in git blobs — and the line counts are the LF line counts. On Windows, where the working tree may be checked out with CRLF, hash the committed blobs instead: `git cat-file blob HEAD:<file> | sha256sum` (Git Bash) or `git show HEAD:<file> | sha256sum` (Git Bash / WSL).

**Out of scope:** the trading strategy and the bots; the Aave V3, RelayRouterV3, Chainlink, WBNB, and USDT contracts themselves; key management; whether deployed bytecode matches this source (checked separately — see [section 9](#9-check-a-deployed-contract-yourself)).

**Separately out of scope:** economic viability of the yield model. The accrual and settlement mathematics were reviewed. Whether the model can attract enough external income is not part of this review.

**Contract size risk:** the compiled `YieldEngine` library is 24,153 bytes of deployed bytecode against the EIP-170 limit of 24,576 bytes — 423 bytes (~1.7%) of headroom. Adding logic to `YieldEngine` risks exceeding the limit and requiring a refactor; check the compiled size before changing it.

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

![Hardhat terminal output: 48 tests passing](terminal_tests.png)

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

⚠️ Referrals on a deposit can be **11% to 55%** of the amount, depending on upline ranks — the 11–55% figure is the sum of referral credits, not the penalty itself. The penalty is `max(2% of principal, referral bonuses already paid on this deposit)`. Seven days after the deposit those referrals may already have been paid, and then the penalty equals that amount. During the first 7 days the penalty is 2%.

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
|---|---|
| `plans(id)` | Plan parameters: min/max amount, term, rate band |
| `userStakes(user, i)`, `stakeCount(user)` | An address's deposits |
| `awaitingUsdt(user)`, `awaitingBnb(user)` | Accrued and ready to pay. **Does not include** `unfundedYield` |
| `unfundedYieldUsdt(user)`, `unfundedYieldBnb(user)` | Floor-rate debt that cannot be paid yet |
| `protocolRevenuePoolUsdt()`, `reserveFundUsdt()` | How much is in the pool and the reserve |
| `coverageDays(token)` | Business days covered by the pool plus the Aave reserve (accounting coverage; the deposit gate) |
| `liquidCoverageDays(token)` | Business days covered by the liquid revenue pool only — excludes the reserve supplied to Aave |
| `MIN_COVERAGE_DAYS()` | Minimum funded business days required before a new deposit |
| `getSolvencyStatus()` | Liquid plus supplied assets against principal, pending yield, pending bonuses, debt and `unfundedYield` |
| `getActualSolvency()` | Booked Aave supplied assets versus the actual balance, with per-asset deltas and liquid balances |
| `getExitPenalty(user, index)` | Exact early-exit penalty for a stake |
| `pendingPrincipalDebt(user)`, `pendingPrincipalDebtBnb(user)` | Principal deferred by a partial exit |
| `dailyRate(planId, day)` | The rate fixed for a plan on a date |
| `rankOf(user)`, `structuralTurnover(user)`, `levelRate(rank, level)` | Rank and referral rates |
| `YIELD_SOURCE()`, `USDT()`, `WBNB()`, `CHAINLINK_BNB_USD()`, `RELAY_ROUTER()`, `botManager()` | External addresses — **check them** |

### What the contract does not have

Confirmed by a search of the source and by the test `has no admin withdrawal and no manual claim functions`:

`owner` · `transferOwnership` · `upgradeTo` · `sweep` · `withdrawAll` · `withdrawAdmin` · `emergencyAdminWithdraw` · `pause` · `setYieldSource` · `setRate` · `selfdestruct` · `delegatecall` to an arbitrary address

---

## 6. Findings

The full write-up of each check, with code and recommendations, is in [`AUDIT.md`](./AUDIT.md). The matrix below matches the interactive report (`index.html`), the print version (`report_print.html`), and the PDF.

### 6.1 Check matrix — 15 items, 14 Passed / 1 Acknowledged

| ID | Check | Severity | Result |
|---|---|---|---|
| C-01 | Administrative drain / rug-pull surface | 🔴 Critical | ✅ Passed |
| H-01 | Cross-user stake theft & unregistered deposits | 🟠 High | ✅ Passed |
| M-01 | Emergency exit depends on yield-source liveness | 🟡 Medium | ✅ Fixed (partial payout + principal debt) |
| M-02 | Lockup periods and deposit boundary enforcement | 🟡 Medium | ✅ Passed |
| L-01 | Extra-yield stranded for stakes without a daily slot | 🔵 Low | ✅ Fixed (pool-drawn extra, sweep) |
| L-02 | Rejecting BNB recipient reverts a whole payout batch | 🔵 Low | ✅ Fixed (per-user try/catch) |
| R-1 | Wash deposits inflated an upline's rank and turnover | 🟡 Medium | ✅ Fixed (per-stake USD volume reversed on early exit) |
| R-2 | A partially vested referral left the paid part stuck | 🟡 Medium | ✅ Fixed (split credit, escrow remainder, cursor hold) |
| R-3 | Penalty was not booked when the liquid buffer was empty | 🟡 Medium | ✅ Fixed (penalty withheld from principal debt) |
| I-01 | First caller fixes the daily rate for every depositor | ⚪ Info | ✅ Fixed (one accrual per user per day) |
| I-02 | `reportExternalProfit` accepts any bot-supplied token | ⚪ Info | ⚠️ Acknowledged (bots are trusted) |
| I-03 | USDT / BNB asset segregation | ⚪ Info | ✅ Passed |
| I-04 | Immutable oracle and Aave references | ⚪ Info | ✅ Passed |
| I-05 | Business-day yield accrual | ⚪ Info | ✅ Passed |
| I-06 | Referral, rank and batch-credit accounting | ⚪ Info | ✅ Passed |

> **ALT cross-reference.** ALT-01…ALT-10 — findings identified during the author's self-review, numbered for reference in commits and test names. Their resolution status is documented in [`AUDIT.md`, section 3.15](./AUDIT.md). They are not part of the fifteen-check matrix. **7 Fixed** (ALT-01…ALT-06 with regression tests, ALT-09 at the deployment-script level), **1 Accepted** (ALT-07, backlog), **2 Acknowledged by design** (**ALT-08 ↔ I-01**, first settlement of the day fixes the rate, which is why the rate is now frozen per plan per day; **ALT-10 ↔ I-02**, the contract cannot prove that inbound tokens are trading profit).

### 6.2 Notes kept outside the matrix

These items are not part of the fifteen checks. Some belong to the deployment transaction, some to findings published earlier. They stay here so nothing already published disappears from the report. The legacy note identifiers below (`R-01`…`R-04`) are distinct from the settlement regressions `R-1`…`R-3` in the matrix.

| ID | Note | Status |
|---|---|---|
| D-01 | Non-custody depends on the addresses passed at deployment and on the linked libraries | ✅ Fixed at script level (deploy.js pins mainnet addresses; constructor checks) |
| R-01 | Earlier documentation did not match the code (formerly I-03) | Fixed in this revision |
| R-02 | Per-address stake scans (formerly I-04) | ✅ Fixed (cursor batches) |
| R-03 | Residual censorship by `botManager` (formerly I-05) | ✅ Mitigated (deploy script enforces a non-deployer contract `botManager` on chain id 56 and verifies its Gnosis Safe owners/threshold — ALT-09; the vault itself does not check this) |
| R-04 | The early-exit penalty can reach ~55% of principal (formerly M-02) | ✅ Mitigated (`getExitPenalty` preview) |
| L-03 | Aave interest is not accounted and stays locked | ✅ Fixed (`harvest()`) |
| — | `releaseReservedExtra(day)` legacy sweep | No new pots are created in the current deployment; the function is a permissionless sweep for pots left by older deployments. |

> The contract is not upgradeable. Any fix requires a new deployment.

---

## 7. Economics: what is promised and what backs it

The figures are computed from the plan parameters in the code (`initPlans`) and from the business-day calendar. Each daily rate is a nominal percentage **per business day (Mon–Fri UTC)**, not per calendar day and not a guarantee. This is arithmetic from the code, not an assessment of the trading strategy.

| Plan | Asset | Term | Amount | Daily rate (per business day) | Profit over the term (min - max) | Min, annualised (simple, floor profit × 365 / term days) |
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

\* For plans 6–8 the daily figure includes a principal slice. Profit is stated without principal.

**Annualised column formula:** `floor profit over the term ÷ term in calendar days × 365`, simple (no compounding), expressed as a percentage of principal. The floor profit is computed from the plan's actual business-day slots and rounded to the nearest whole percent; for example, Plan 1 yields `21% ÷ 40 × 365 ≈ 192%`, Plan 5 yields `115.5% ÷ 100 × 365 ≈ 422%`, and Long plans yield `793.6% ÷ 360 × 365 ≈ 805%`. It is an indicative number for comparison only — not a promise.

**Referral load** on each deposit, by upline rank:

| Rank of every upline | Levels | Total from one deposit |
|---|---|---|
| 0 | 5 | 11.0% |
| 5 | 15 | 29.1% |
| 9 | 25 | 50.0% |
| 11 | 30 | 54.7% |

**What backs it:**
- New deposits need at least `MIN_COVERAGE_DAYS = 3` business days of floor payouts already funded. A deposit that would leave less reverts with `CoverageShortfall()`.
- The pool and the reserve are filled **only** by bot-reported profit, `fundReserve`, and penalties. Deposits do not enter the pool. The contract cannot verify that incoming tokens are trading profit rather than any other transfer (I-02, acknowledged).
- A shortfall becomes `unfundedYield` debt, which is **not shown** in `awaitingUsdt` / `awaitingBnb`.
- A principal exit that the yield source cannot fully fund pays what liquidity exists and books the rest as `pendingPrincipalDebt`, claimable later.
- One depositor's principal is not used to pay another depositor's yield.

**Review boundary:** return of principal is enforced by the code, subject to the deployment being made with the intended external addresses (immutable constructor arguments pinned by `scripts/deploy.js` for chain id 56; verify on BscScan — D-01, fixed at script level). Accrual and distribution mechanics were reviewed and work as written. Economic sustainability — whether external inflows can cover the advertised rates — is outside this review and has to be judged separately. Treat the advertised rates as a target, not a guarantee.

---

## 8. Tests

```bash
npm install
npx hardhat test
```

```
  AltexeraSecureVault — core suite               34 passing
  Audit PoC — regression findings                 5 passing
  ALT regressions — ALT-01…ALT-06                 6 passing
  Settlement regressions — R-1…R-3                3 passing
  48 passing
```

| Suite | What it checks |
|---|---|
| `test/AltexeraSecureVault.test.js` (39 = 34 core + 5 ALT) | 34 core tests plus ALT-01, ALT-02, ALT-03, ALT-04 and ALT-06: plans and the referral table, slots and weekends, pool/reserve/debt, penalties and referral revocation, BNB plans, Long plans, arbitrage, coverage gating and solvency, harvest, exit-penalty preview, absence of admin functions, a stale oracle |
| `test/audit-findings.test.js` (6) | Five proof-of-concept regressions (M-01, L-01, L-02, I-01, I-02) plus the ALT-05 regression test |
| `test/regressions.test.js` (3) | R-1 turnover reversal on early exit, R-2 split of a partially vested referral, R-3 penalty booking when the liquid buffer is empty |

| ALT | Regression test |
|---|---|
| ALT-01 | `rejects the first deposit when coverage is below three business days`, plus `rejects a deposit that leaves less than three business days of coverage` |
| ALT-02 | `solvency includes accumulated unfundedYield` |
| ALT-03 | `ALT-03: getActualSolvency compares actual Aave balance with booked` |
| ALT-04 | `ALT-04: _closeMatured scans bounded records per call with cursor` |
| ALT-05 | `ALT-05: partial Aave reserve withdrawal defers the shortfall instead of reverting` |
| ALT-06 | `ALT-06: liquidCoverageDays excludes the Aave reserve` |

| Settlement regression | Test |
|---|---|
| R-1 | `R-1: an early exit reverses the turnover a wash deposit added to the upline` |
| R-2 | `R-2: a partially vested referral is split and the remainder is paid later` |
| R-3 | `R-3: with an empty buffer the penalty is taken from the deferred principal` |

Helper contracts for these tests live in `contracts/mocks/audit/` and `contracts/mocks/LimitedYieldSource.sol`; they are not deployed to a network. ALT-09 is checked at the script level in `scripts/deploy.js` (no unit test). The full ALT-01…ALT-10 resolution table is in [`AUDIT.md`, section 3.15](./AUDIT.md).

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

4. **State** — `protocolRevenuePoolUsdt()`, `reserveFundUsdt()`, `coverageDays(USDT)` and `liquidCoverageDays(USDT)` show how much money is actually available to pay yield. `getSolvencyStatus()` and `getActualSolvency()` compare the books with the assets actually held, including the Aave supplied balance.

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
deploy_manifest.json             written by deploy.js: vault, botManager Safe owners and threshold
terminal_tests.png               the 48-test Hardhat run
audit_final.jpg                  historical full-report summary image from an earlier revision
```

### Deploy

```bash
cp .env.example .env     # PRIVATE_KEY, BOT_MANAGER (multisig recommended), BOTS
npm run deploy:testnet   # testnet with mocks
npm run deploy:bsc       # mainnet
```

In production, `botManager` is recommended to be a multisig (e.g., Gnosis Safe 3-of-5). On BSC mainnet the deploy script
requires `BOT_MANAGER` to be a contract address that is not the deployer, calls `getOwners()`/`getThreshold()` on it,
requires a Gnosis Safe with at least two signers, and writes the owners and threshold to `deploy_manifest.json`;
it refuses to deploy otherwise. `BOTS` must also be set on BSC mainnet — the deployer key is not used as a fallback bot. External mainnet addresses (USDT, WBNB, Chainlink, RelayRouterV3, Aave V3 Pool) are pinned in
`scripts/deploy.js` for chain id 56 and cannot be overridden there. The contract receives them as immutable constructor
arguments, so a different deploy script could deploy the same bytecode with other addresses — verify the deployment on BscScan.

Never commit `.env` or archives that contain it.

---

*This document reflects the source at the time of review. It is not a certification and not a promise of yield. Before relying on it, confirm that the deployed bytecode matches this code.*
