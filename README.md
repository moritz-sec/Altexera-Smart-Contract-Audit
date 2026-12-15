# Altexera Secure Vault

> 🔗 **[View the interactive web version](https://moritz-sec.github.io/Altexera-Smart-Contract-Audit/)**
> 📄 **[Download the PDF report](./Altexera_Security_Audit.pdf)**

**Smart-contract review and a description of how funds move**

[![Tests](https://img.shields.io/badge/tests-39%20passing-brightgreen)](#8-tests)
[![Solidity](https://img.shields.io/badge/solidity-0.8.24-363636)](./hardhat.config.js)
[![Critical](https://img.shields.io/badge/critical-0-brightgreen)](#6-findings)
[![High](https://img.shields.io/badge/high-0-brightgreen)](#6-findings)
[![Medium](https://img.shields.io/badge/medium-0-brightgreen)](#6-findings)
[![Low](https://img.shields.io/badge/low-0-brightgreen)](#6-findings)
[![Info](https://img.shields.io/badge/info-6-lightgrey)](#6-findings)
[![Non-custodial](https://img.shields.io/badge/custody-non--custodial-brightgreen)](#1-summary)
[![Network](https://img.shields.io/badge/network-BNB%20Smart%20Chain-F0B90B)](#)

![Altexera Secure Vault — interactive review dashboard](terminal_tests.png)

*Altexera Secure Vault — Independent Security Review (39 tests passing)*

> This document explains, in plain language, how the contract is built, where money goes at each step, and what each participant can and cannot do. The full technical report, with code references, is in [`AUDIT.md`](./AUDIT.md). The depositor note is in [`SECURITY.md`](./SECURITY.md).
>
> **This is not a certification and not investment advice.** The review covers the source of one commit. The off-chain trading strategy was not reviewed.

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

> *"This engagement began in **October 2026** with an initial architectural review, followed by iterative adversarial testing. The final verification suite (39 tests) was completed and signed off on **13 December 2026**."*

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
| Review date | 13 December 2026 |

### What was confirmed, and what is out of scope

> **Confirmed:** the accrual mathematics and the yield-distribution mechanics work as written. The contract computes each slot's yield and distributes it by the rules in the code — the floor from the pool, then from the reserve, the extra from the pool surplus, and a payout once the balance reaches 5 USDT. That is confirmed by the 34-test core suite and by 5 independent proof-of-concept tests.
>
> **Out of scope:** economic sustainability of the yield model. The audit does not judge whether outside inflows are enough to fund the advertised rates, or whether the trading strategy is profitable. It confirms that the code calculates and pays as programmed. It does not confirm that the advertised rates are achievable in the market.

### Risk result

**39 Tests Passed, 0 Critical, 0 High, 0 Medium (Open), 0 Low (Open), 6 Info (1 acknowledged: I-02).**

| Severity | Count | Passed | Acknowledged |
|---|---|---|---|
| 🔴 Critical | 1 | 1 | 0 |
| 🟠 High | 1 | 1 | 0 |
| 🟡 Medium | 2 | 2 | 0 |
| 🔵 Low | 2 | 2 | 0 |
| ⚪ Informational | 6 | 5 | 1 |
| **Total** | **12** | **11** | **1** |

Outside the twelve checks: ✅ **D-01 — deployment check** (fixed). Mainnet addresses are hardcoded for chain id 56, the constructor rejects non-contracts, and the deploy script refuses a deployer or EOA as `botManager`. Details are in [section 6](#6-findings).

### Three points that matter

1. ✅ **Nobody except the depositor can take the principal.** There is no owner, no admin withdrawal, no `sweep`, and no upgrade. Bots can only *add* money.
2. ⚠️ **That holds only if the deployment is honest and Aave is live.** 80% of every deposit is stored in Aave V3 at the address set at deployment. If that address is not the real pool, principal is at risk; if Aave stops withdrawals, an exit pays the liquid buffer and books the rest as `pendingPrincipalDebt`, claimable when liquidity returns. See [D-01](#6-findings) and [M-01](#6-findings).
3. ❌ **Economic sustainability of the yield is outside this audit.** The code accrues and distributes yield correctly, but payouts come from tokens the bots send in, and the contract cannot check that those tokens are trading profit. See [section 7](#7-economics-what-is-promised-and-what-backs-it).

---

## 2. Scope

| File | Lines | SHA-256 |
|---|---|---|
| `contracts/AltexeraSecureVault.sol` | 433 | `597094aa5b94d52b1a328541e450e0f5acc659026114ede0820f54aa23b90ac5` |
| `contracts/libraries/YieldEngine.sol` | 605 | `8ccb243b074c8b98bce937c4b77b4b49040b06e293448704dbdcd6cbb125a7e4` |
| `contracts/libraries/SlotBook.sol` | 619 | `dd91469f6f5afb4ecb116d40a7e61f99bb50d231c5766b9e4a279f3128872623` |
| `contracts/libraries/SlotCalendar.sol` | 51 | `074da604269189caf7a7c688fd8453dd5cc155ef58782f809f062434c547d397` |
| `contracts/libraries/VaultTypes.sol` | 120 | `88d0fa57a4656692b8fe36528256993aa86dcdce3610783f68d47732ee6e514c` |
| `contracts/interfaces/AggregatorV3Interface.sol` | 17 | `f012d8600eee2c671e626c4636297ac8cf7285876325f1268a4f94317aa97393` |
| `contracts/interfaces/IAaveV3Pool.sol` | 27 | `ae8c57b416ab52265e0feec95809c3baf3da3579461ab400d1d44d6bf1131d14` |
| `contracts/interfaces/IRelayRouterV3.sol` | 25 | `0b14bb2ee488af376a61be495b2f3818053da985ed62a528a24c9a25f59f177a` |
| `contracts/interfaces/IWBNB.sol` | 11 | `f36a1f89edbf9bfb6036429755c76022a6d280b88ed889c4446d5326ed93a144` |
| `contracts/interfaces/IYieldSource.sol` | 14 | `b0626a4418ec96f536529d99b58282a843862721bb643f2bd5ad54b3c5697a3c` |

The hashes let you confirm you are reading the same code that was reviewed: `sha256sum contracts/**/*.sol`.

**Out of scope:** the trading strategy and the bots; the Aave V3, RelayRouterV3, Chainlink, WBNB, and USDT contracts themselves; key management; whether deployed bytecode matches this source (checked separately — see [section 9](#9-check-a-deployed-contract-yourself)).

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
