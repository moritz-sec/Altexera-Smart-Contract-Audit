// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AggregatorV3Interface} from "../interfaces/AggregatorV3Interface.sol";
import {IYieldSource} from "../interfaces/IYieldSource.sol";
import {IWBNB} from "../interfaces/IWBNB.sol";
import {SlotCalendar} from "./SlotCalendar.sol";
import {Credit, Env, Ledger, Plan, Stake} from "./VaultTypes.sol";

/// @notice Slot rates, backed payouts, and principal movements. Linked once, at deploy.
library SlotBook {
    using SafeERC20 for IERC20;

    uint256 private constant DAY = 1 days;
    uint256 private constant RESERVE_BPS = 2_500;
    uint256 private constant BPS = 10_000;
    uint256 private constant MIN_PAYOUT = 5e18;
    uint256 private constant PRICE_STALENESS = 1 hours;
    uint256 private constant SCALE = 1e18;
    uint256 private constant EMERGENCY_PENALTY_BPS = 200;
    uint256 private constant MAX_SLOTS = 40;
    /// @notice Stake entries visited by one accrual or unfunded-yield scan. The cursor resumes next call.
    uint256 private constant MAX_STAKES_PER_CALL = 8;
    /// @notice Referral credits marked paid for one referrer per token payout.
    uint256 private constant MAX_PROCESS_PER_CALL = 10;
    uint8 private constant CREDIT_PENDING = 2;
    uint8 private constant CREDIT_PAID = 3;

    event PrincipalReturned(address indexed user, uint256 indexed stakeIndex, uint256 principal, bool isBnb);
    event AutoPayout(address indexed user, uint256 amount, bool isBnb);
    event YieldAccrued(address indexed user, uint256 amount, bool isBnb);
    /// @notice A principal withdrawal came up short. The remainder is claimable later.
    event PartialPayout(address indexed user, uint256 requested, uint256 actual, bool isBnb);
    /// @notice Unallocated extra yield for a day returned to the pool.
    event ReservedExtraReleased(uint256 indexed day, bool isBnb, uint256 amount);
    /// @notice Previously deferred principal paid after liquidity returned.
    event PrincipalDebtClaimed(address indexed user, uint256 amount, bool isBnb);

    error AccountingInvariant();
    error InsufficientLiquidity();
    error TransferFailed();

    function accrue(Ledger storage L, Env memory e, address user) public { _accrue(L, e, user); }
    function closeMatured(Ledger storage L, Env memory e, address user, uint256 limit) public { _closeMatured(L, e, user, limit); }
    function settleFully(Ledger storage L, Env memory e, address user, Stake storage s) public { _settleFully(L, e, user, s); }
    function payout(Ledger storage L, Env memory e, address user, bool isBnb, bool ignoreDust) public { _payout(L, e, user, isBnb, ignoreDust); }
    function cover(Ledger storage L, Env memory e, address user, bool isBnb) public { _cover(L, e, user, isBnb); }
    function payAmortRemainder(Ledger storage L, Env memory e, address user, uint256 index, Stake storage s) public { _payAmortRemainder(L, e, user, index, s); }
    function finishTerm(Ledger storage L, Env memory e, address user, uint256 index, Stake storage s, Plan memory plan) public { _finishTerm(L, e, user, index, s, plan); }
    function seizeLong(Ledger storage L, address user, Stake storage s, bool isBnb) public { _seizeLong(L, user, s, isBnb); }
    function forget(Ledger storage L, Stake storage s, bool isBnb) public { _forget(L, s, isBnb); }
    function release(Ledger storage L, Env memory e, address user, uint256 amount, bool isBnb) public returns (uint256 released) { return _release(L, e, user, amount, isBnb); }
    function recognize(Ledger storage L, Env memory e, address token, uint256 amount, bool isBnb) public { _recognize(L, e, token, amount, isBnb); }
    function pushReserve(Env memory e, address token, uint256 amount, bool isBnb, Ledger storage L) public { _pushReserve(e, token, amount, isBnb, L); }
    function draw(Ledger storage L, Env memory e, uint256 amount, bool isBnb, bool full) public returns (uint256) { return _draw(L, e, amount, isBnb, full); }
    function tryPrice(Env memory e) public view returns (bool, uint256, bool) { return _tryPrice(e); }
    function send(Env memory e, address to, uint256 amount, bool isBnb) public { _send(e, to, amount, isBnb); }
    function claimDebt(Ledger storage L, Env memory e, address user, bool isBnb, uint256 debt) public { _claimDebt(L, e, user, isBnb, debt); }
    function releaseReservedExtra(Ledger storage L, uint256 day) public { _releaseReservedExtra(L, day); }
    function reverseTurnover(Ledger storage L, uint32 stakeId) public { _reverseTurnover(L, stakeId); }
    function settleEarlyExit(Ledger storage L, Env memory e, address user, uint256 base, uint256 paidReferral, bool isBnb)
        public
        returns (uint256 refund, uint256 penaltyBooked)
    {
        uint256 floorPenalty = Math.mulDiv(base, EMERGENCY_PENALTY_BPS, BPS);
        uint256 penalty = paidReferral > floorPenalty ? paidReferral : floorPenalty;
        if (penalty > base) penalty = base;
        uint256 released = _release(L, e, user, base, isBnb);
        uint256 cashPenalty = penalty <= released ? penalty : released;
        refund = released - cashPenalty;
        penaltyBooked = cashPenalty;
        uint256 penaltyUnpaid = penalty - cashPenalty;
        if (penaltyUnpaid != 0) {
            uint256 debtReduction = penaltyUnpaid < base - released ? penaltyUnpaid : base - released;
            if (debtReduction != 0) {
                if (isBnb) {
                    L.pendingPrincipalDebtBnb[user] -= debtReduction;
                    L.totalPendingPrincipalDebtBnb -= debtReduction;
                    L.protocolRevenuePoolBnb += debtReduction;
                } else {
                    L.pendingPrincipalDebt[user] -= debtReduction;
                    L.totalPendingPrincipalDebt -= debtReduction;
                    L.protocolRevenuePoolUsdt += debtReduction;
                }
                penaltyBooked += debtReduction;
            }
        }
        if (cashPenalty != 0) {
            if (isBnb) L.protocolRevenuePoolBnb += cashPenalty;
            else L.protocolRevenuePoolUsdt += cashPenalty;
        }
        if (refund != 0) _send(e, user, refund, isBnb);
        _payout(L, e, user, isBnb, true);
    }

    /// @dev Removes the one-off USD volume that an early-exited stake added to each upline's turnover.
    ///      The stake's credits are the authoritative upline list: `_revoke` keeps them, and a partial
    ///      vest can split one credit into two, so each referrer is reversed exactly once.
    function _reverseTurnover(Ledger storage L, uint32 stakeId) internal {
        uint256 volume = L.stakeTurnoverUsd[stakeId];
        if (volume == 0) return;
        L.stakeTurnoverUsd[stakeId] = 0;
        Credit[] storage credits = L.credits[stakeId];
        uint256 n = credits.length;
        for (uint256 i; i < n; ++i) {
            address referrer = credits[i].referrer;
            bool seen;
            for (uint256 j; j < i; ++j) {
                if (credits[j].referrer == referrer) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            uint256 current = L.structuralTurnover[referrer];
            L.structuralTurnover[referrer] = current > volume ? current - volume : 0;
        }
    }

    function _accrue(Ledger storage L, Env memory e, address user) internal {
        _cover(L, e, user, false);
        _cover(L, e, user, true);
        Stake[] storage list = L.stakes[user];
        uint256 n = list.length;
        if (n == 0) {
            L.lastProcessedIndex[user] = 0;
            return;
        }
        uint256 start = L.lastProcessedIndex[user];
        if (start >= n) start = 0;
        uint256 end = start + MAX_STAKES_PER_CALL;
        if (end > n) end = n;
        for (uint256 i = start; i < end; ++i) _settle(L, e, user, list[i], MAX_SLOTS);
        L.lastProcessedIndex[user] = end >= n ? 0 : end;
    }

    function _settleFully(Ledger storage L, Env memory e, address user, Stake storage s) internal {
        for (uint256 round; round < 8; ++round) {
            uint256 before = s.paidSlots;
            _settle(L, e, user, s, MAX_SLOTS);
            if (s.paidSlots == before || !s.active || s.paidSlots == s.slotCount) return;
        }
    }

    function _settle(Ledger storage L, Env memory e, address user, Stake storage s, uint256 maxSlots) internal {
        if (!s.active) return;
        Plan memory plan = L.plans[s.planId];
        uint256 due = SlotCalendar.slotsDue(s.startTime, plan.duration, block.timestamp);
        if (due > s.slotCount) due = s.slotCount;
        if (s.paidSlots >= due) return;
        uint256 payCount = due - s.paidSlots;
        if (payCount > maxSlots) payCount = maxSlots;
        uint256 next = uint256(s.paidSlots) + 1;
        uint256 last = uint256(s.paidSlots) + payCount;
        for (uint256 k = next; k <= last; ++k) _ensureDay(L, plan.isBnb, SlotCalendar.slotDay(s.startTime, k));
        for (uint256 k = next; k <= last; ++k) _paySlot(L, e, user, s, plan, k);
        s.paidSlots = uint16(last);
        if (_amort(s.planId) && s.paidSlots == s.slotCount) {
            s.active = false;
            _forget(L, s, true);
        }
    }

    function _paySlot(Ledger storage L, Env memory e, address user, Stake storage s, Plan memory plan, uint256 k)
        internal
    {
        uint256 day = SlotCalendar.slotDay(s.startTime, k);
        uint256 rate = L.dailyRateBps[_rateKey(day, plan.isBnb, s.planId)];
        uint256 gross = Math.mulDiv(s.amount, rate, BPS);
        uint256 minGross = Math.mulDiv(s.amount, plan.dailyMinBps, BPS);
        uint256 extra = gross > minGross ? gross - minGross : 0;
        if (_amort(s.planId)) {
            uint256 principalPart =
                k == s.slotCount ? uint256(s.amount) - s.principalPaid : uint256(s.amount) / s.slotCount;
            if (principalPart != 0) {
                // The full slice is settled for the user; only what the source returned becomes payable now.
                // Any shortfall is already recorded as principal debt inside `_release`.
                uint256 pulled = _release(L, e, user, principalPart, true);
                s.principalPaid += uint128(principalPart);
                if (pulled != 0) {
                    L.pendingPrincipalBnb[user] += pulled;
                    L.totalPendingPrincipalBnb += pulled;
                }
            }
            uint256 minProfit = minGross > principalPart ? minGross - principalPart : 0;
            _fund(L, e, user, s, minProfit, extra, day, true, false);
            if (k == s.slotCount) L.forceBnbPayout[user] = true;
        } else {
            _fund(L, e, user, s, minGross, extra, day, plan.isBnb, s.planId >= 9);
        }
    }

    function _fund(
        Ledger storage L,
        Env memory e,
        address user,
        Stake storage s,
        uint256 floorAmount,
        uint256 extra,
        uint256 day,
        bool isBnb,
        bool locked
    ) internal {
        uint256 floorGot = _draw(L, e, floorAmount, isBnb, false);
        if (floorGot < floorAmount) {
            uint256 shortfall = floorAmount - floorGot;
            s.stakeUnfunded += uint128(shortfall);
            if (isBnb) {
                L.unfundedYieldBnb[user] += shortfall;
                L.totalUnfundedYieldBnb += shortfall;
            } else {
                L.unfundedYieldUsdt[user] += shortfall;
                L.totalUnfundedYieldUsdt += shortfall;
            }
        }
        uint256 got = floorGot + _takeExtra(L, day, isBnb, extra);
        if (got == 0) return;
        if (locked) _addLocked(L, s, got, isBnb);
        else _addYield(L, user, got, isBnb);
        emit YieldAccrued(user, got, isBnb);
    }

    function _cover(Ledger storage L, Env memory e, address user, bool isBnb) internal {
        if ((isBnb ? L.unfundedYieldBnb[user] : L.unfundedYieldUsdt[user]) == 0) return;
        Stake[] storage list = L.stakes[user];
        uint256 n = list.length;
        if (n == 0) return;
        uint256 start = L.lastCoveredIndex[user][isBnb];
        if (start >= n) start = 0;
        uint256 end = start + MAX_STAKES_PER_CALL;
        if (end > n) end = n;
        L.lastCoveredIndex[user][isBnb] = end >= n ? 0 : end;
        for (uint256 i = start; i < end; ++i) {
            Stake storage s = list[i];
            if (s.stakeUnfunded == 0 || L.plans[s.planId].isBnb != isBnb) continue;
            uint256 due = s.stakeUnfunded;
            uint256 funded = _draw(L, e, due, isBnb, false);
            if (funded == 0) return;
            s.stakeUnfunded = uint128(due - funded);
            if (isBnb) {
                L.unfundedYieldBnb[user] -= funded;
                L.totalUnfundedYieldBnb -= funded;
            } else {
                L.unfundedYieldUsdt[user] -= funded;
                L.totalUnfundedYieldUsdt -= funded;
            }
            if (s.planId >= 9) _addLocked(L, s, funded, isBnb);
            else _addYield(L, user, funded, isBnb);
            emit YieldAccrued(user, funded, isBnb);
            if (funded < due) return;
        }
    }

    /// @dev Freezes the day's rate. The surplus is deliberately NOT moved into a per-day pot here:
    ///      only slots that are actually paid can consume the extra, so a position with no slot on
    ///      this day can never strand funds. `_releaseReservedExtra` sweeps any legacy pot.
    function _ensureDay(Ledger storage L, bool isBnb, uint256 day) internal {
        uint256 tokenKey = _tokenKey(day, isBnb);
        if (L.tokenDayReady[tokenKey]) return;
        L.tokenDayReady[tokenKey] = true;
        uint256 pool = isBnb ? L.protocolRevenuePoolBnb : L.protocolRevenuePoolUsdt;
        uint256 liability = isBnb ? L.bnbEarning : L.usdtEarning;
        uint256 minLoad = isBnb ? L.bnbMinLoad : L.usdtMinLoad;
        uint256 surplus = pool > minLoad ? pool - minLoad : 0;
        uint256 extraBps = liability == 0 || surplus == 0 ? 0 : Math.mulDiv(surplus, BPS, liability);
        for (uint8 id = 1; id <= 10; ++id) {
            Plan memory p = L.plans[id];
            if (p.duration == 0 || p.isBnb != isBnb) continue;
            uint256 room = uint256(p.dailyMaxBps) - p.dailyMinBps;
            uint256 applied = extraBps > room ? room : extraBps;
            L.dailyRateBps[_rateKey(day, isBnb, id)] = uint16(p.dailyMinBps + applied);
        }
    }

    /// @dev Pays the part of today's rate above the floor. Any leftover pot is used first; the rest
    ///      comes straight from the revenue pool, so unallocated extra is never stranded.
    function _takeExtra(Ledger storage L, uint256 day, bool isBnb, uint256 amount) internal returns (uint256 take) {
        if (amount == 0) return 0;
        uint256 key = _tokenKey(day, isBnb);
        uint256 pot = L.reservedExtraPot[key];
        if (pot != 0) {
            take = amount <= pot ? amount : pot;
            L.reservedExtraPot[key] = pot - take;
            if (isBnb) L.reservedExtraBnb -= take;
            else L.reservedExtraUsdt -= take;
            amount -= take;
            if (amount == 0) return take;
        }
        uint256 pool = isBnb ? L.protocolRevenuePoolBnb : L.protocolRevenuePoolUsdt;
        uint256 fromPool = amount <= pool ? amount : pool;
        if (fromPool != 0) {
            if (isBnb) L.protocolRevenuePoolBnb = pool - fromPool;
            else L.protocolRevenuePoolUsdt = pool - fromPool;
            take += fromPool;
        }
    }

    function _releaseReservedExtra(Ledger storage L, uint256 day) internal {
        for (uint256 t; t < 2; ++t) {
            bool isBnb = t == 1;
            uint256 key = _tokenKey(day, isBnb);
            uint256 pot = L.reservedExtraPot[key];
            if (pot == 0) continue;
            L.reservedExtraPot[key] = 0;
            if (isBnb) {
                L.reservedExtraBnb -= pot;
                L.protocolRevenuePoolBnb += pot;
            } else {
                L.reservedExtraUsdt -= pot;
                L.protocolRevenuePoolUsdt += pot;
            }
            emit ReservedExtraReleased(day, isBnb, pot);
        }
    }

    function _addYield(Ledger storage L, address user, uint256 amount, bool isBnb) internal {
        if (isBnb) {
            L.pendingYieldBnb[user] += amount;
            L.totalPendingYieldBnb += amount;
        } else {
            L.pendingYieldUsdt[user] += amount;
            L.totalPendingYieldUsdt += amount;
        }
    }

    function _addLocked(Ledger storage L, Stake storage s, uint256 amount, bool isBnb) internal {
        s.lockedYield += uint128(amount);
        if (isBnb) L.totalLockedYieldBnb += amount;
        else L.totalLockedYieldUsdt += amount;
    }

    function _closeMatured(Ledger storage L, Env memory e, address user, uint256 limit) internal {
        Stake[] storage list = L.stakes[user];
        uint256 n = list.length;
        if (n == 0) {
            L.lastClosedIndex[user] = 0;
            return;
        }
        uint256 start = L.lastClosedIndex[user];
        if (start >= n) start = 0;
        uint256 end = start + MAX_STAKES_PER_CALL;
        if (end > n) end = n;
        uint256 closed;
        uint256 i = start;
        for (; i < end && closed < limit; ++i) {
            Stake storage s = list[i];
            Plan memory plan = L.plans[s.planId];
            if (!s.active) {
                if (s.planId >= 9 && s.lockedYield != 0) _sendLocked(L, e, user, s, plan.isBnb);
                continue;
            }
            if (_amort(s.planId)) continue;
            if (block.timestamp < uint256(s.startTime) + plan.duration) continue;
            if (s.paidSlots < s.slotCount) continue;
            _finishTerm(L, e, user, i, s, plan);
            ++closed;
        }
        L.lastClosedIndex[user] = i >= n ? 0 : i;
    }

    function _finishTerm(Ledger storage L, Env memory e, address user, uint256 index, Stake storage s, Plan memory plan)
        internal
    {
        uint256 principal = s.amount;
        uint256 locked = s.lockedYield;
        s.lockedYield = 0;
        s.active = false;
        _forget(L, s, plan.isBnb);
        uint256 releasedPrincipal = _release(L, e, user, principal, plan.isBnb);
        if (locked != 0) {
            if (plan.isBnb) L.totalLockedYieldBnb -= locked;
            else L.totalLockedYieldUsdt -= locked;
        }
        uint256 sendNow = releasedPrincipal + locked;
        if (sendNow != 0) _send(e, user, sendNow, plan.isBnb);
        emit PrincipalReturned(user, index, releasedPrincipal, plan.isBnb);
        if (locked != 0) emit AutoPayout(user, locked, plan.isBnb);
    }

    function _sendLocked(Ledger storage L, Env memory e, address user, Stake storage s, bool isBnb) internal {
        uint256 locked = s.lockedYield;
        s.lockedYield = 0;
        if (isBnb) L.totalLockedYieldBnb -= locked;
        else L.totalLockedYieldUsdt -= locked;
        _send(e, user, locked, isBnb);
        emit AutoPayout(user, locked, isBnb);
    }

    function _payAmortRemainder(Ledger storage L, Env memory e, address user, uint256 index, Stake storage s) internal {
        uint256 dust = uint256(s.amount) - s.principalPaid;
        bool wasActive = s.active;
        if (dust != 0) {
            uint256 pulled = _release(L, e, user, dust, true);
            s.principalPaid += uint128(dust);
            if (pulled != 0) _send(e, user, pulled, true);
        }
        if (wasActive) {
            s.active = false;
            _forget(L, s, true);
        }
        if (wasActive || dust != 0) emit PrincipalReturned(user, index, dust, true);
    }

    function _seizeLong(Ledger storage L, address user, Stake storage s, bool isBnb) internal {
        uint256 locked = s.lockedYield;
        if (locked != 0) {
            s.lockedYield = 0;
            if (isBnb) {
                L.totalLockedYieldBnb -= locked;
                L.protocolRevenuePoolBnb += locked;
            } else {
                L.totalLockedYieldUsdt -= locked;
                L.protocolRevenuePoolUsdt += locked;
            }
        }
        uint256 debt = s.stakeUnfunded;
        if (debt != 0) {
            s.stakeUnfunded = 0;
            if (isBnb) {
                L.unfundedYieldBnb[user] -= debt;
                L.totalUnfundedYieldBnb -= debt;
            } else {
                L.unfundedYieldUsdt[user] -= debt;
                L.totalUnfundedYieldUsdt -= debt;
            }
        }
    }

    function _forget(Ledger storage L, Stake storage s, bool isBnb) internal {
        Plan memory plan = L.plans[s.planId];
        uint256 load = _minLoad(s.amount, plan, s.slotCount, _amort(s.planId));
        L.activeAmountByPlan[s.planId] -= s.amount;
        if (isBnb) {
            L.bnbEarning -= s.amount;
            L.bnbMinLoad -= load;
        } else {
            L.usdtEarning -= s.amount;
            L.usdtMinLoad -= load;
        }
    }

    function _draw(Ledger storage L, Env memory e, uint256 amount, bool isBnb, bool full) internal returns (uint256 take) {
        if (amount == 0) return 0;
        uint256 poolBal = isBnb ? L.protocolRevenuePoolBnb : L.protocolRevenuePoolUsdt;
        uint256 reserveBal = isBnb ? L.reserveFundBnb : L.reserveFundUsdt;
        if (poolBal + reserveBal < amount) {
            if (full) return 0;
            take = poolBal + reserveBal;
        } else {
            take = amount;
        }
        if (take == 0) return 0;
        uint256 fromPool = take <= poolBal ? take : poolBal;
        if (isBnb) L.protocolRevenuePoolBnb = poolBal - fromPool;
        else L.protocolRevenuePoolUsdt = poolBal - fromPool;
        uint256 fromReserve = take - fromPool;
        if (fromReserve != 0) {
            uint256 got = _pullReserve(L, e, fromReserve, isBnb);
            if (got < fromReserve) take = fromPool + got;
        }
    }

    function _pullReserve(Ledger storage L, Env memory e, uint256 amount, bool isBnb) internal returns (uint256 got) {
        if (amount == 0) return 0;
        address token = isBnb ? e.wbnb : e.usdt;
        got = _tryWithdraw(e, token, amount);
        if (got > amount) got = amount;
        if (isBnb) L.reserveFundBnb -= got;
        else L.reserveFundUsdt -= got;
    }

    function _pushReserve(Env memory e, address token, uint256 amount, bool isBnb, Ledger storage L) internal {
        IERC20(token).forceApprove(e.yieldSource, amount);
        IYieldSource(e.yieldSource).supply(token, amount, address(this), 0);
        IERC20(token).forceApprove(e.yieldSource, 0);
        if (isBnb) L.reserveFundBnb += amount;
        else L.reserveFundUsdt += amount;
    }

    function _recognize(Ledger storage L, Env memory e, address token, uint256 amount, bool isBnb) internal {
        if (amount == 0) return;
        if ((block.timestamp / DAY + 3) % 7 >= 5) {
            _pushReserve(e, token, amount, isBnb, L);
            return;
        }
        uint256 toReserve = Math.mulDiv(amount, RESERVE_BPS, BPS);
        uint256 toPool = amount - toReserve;
        if (isBnb) L.protocolRevenuePoolBnb += toPool;
        else L.protocolRevenuePoolUsdt += toPool;
        if (toReserve != 0) _pushReserve(e, token, toReserve, isBnb, L);
    }

    function _payout(Ledger storage L, Env memory e, address user, bool isBnb, bool ignoreDust) internal {
        if (isBnb) _payoutBnb(L, e, user, ignoreDust);
        else _payoutUsdt(L, e, user, ignoreDust);
    }

    function _payoutUsdt(Ledger storage L, Env memory e, address user, bool ignoreDust) internal {
        uint256 yieldAmount = L.pendingYieldUsdt[user];
        uint256 bonusAmount = L.pendingBonusesUsdt[user];
        uint256 total = yieldAmount + bonusAmount;
        if (total == 0 || (!ignoreDust && total < MIN_PAYOUT)) return;
        uint256 bonusPay = bonusAmount == 0 ? 0 : _markPaid(L, user, false);
        uint256 pay = yieldAmount + bonusPay;
        if (pay == 0) return;
        L.pendingYieldUsdt[user] = 0;
        L.pendingBonusesUsdt[user] = bonusAmount - bonusPay;
        L.totalPendingYieldUsdt -= yieldAmount;
        L.totalPendingBonusesUsdt -= bonusPay;
        _send(e, user, pay, false);
        emit AutoPayout(user, pay, false);
    }

    function _payoutBnb(Ledger storage L, Env memory e, address user, bool ignoreDust) internal {
        uint256 principal = L.pendingPrincipalBnb[user];
        uint256 yieldAmount = L.pendingYieldBnb[user];
        uint256 bonusAmount = L.pendingBonusesBnb[user];
        if (principal == 0 && yieldAmount == 0 && bonusAmount == 0) return;
        bool force = ignoreDust || L.forceBnbPayout[user];
        if (!force) {
            (bool ok, uint256 price,) = _tryPrice(e);
            if (!ok) {
                if (principal == 0) return;
                L.pendingPrincipalBnb[user] = 0;
                L.totalPendingPrincipalBnb -= principal;
                _send(e, user, principal, true);
                emit AutoPayout(user, principal, true);
                return;
            }
            uint256 bundle = Math.mulDiv(principal + yieldAmount, price, SCALE);
            uint256 bonusUsd = Math.mulDiv(bonusAmount, price, SCALE);
            if (bundle < MIN_PAYOUT && bonusUsd < MIN_PAYOUT) return;
        }
        uint256 bonusPay = bonusAmount == 0 ? 0 : _markPaid(L, user, true);
        uint256 total = principal + yieldAmount + bonusPay;
        if (total == 0) return;
        L.forceBnbPayout[user] = false;
        L.pendingPrincipalBnb[user] = 0;
        L.pendingYieldBnb[user] = 0;
        L.pendingBonusesBnb[user] = bonusAmount - bonusPay;
        L.totalPendingPrincipalBnb -= principal;
        L.totalPendingYieldBnb -= yieldAmount;
        L.totalPendingBonusesBnb -= bonusPay;
        _send(e, user, total, true);
        emit AutoPayout(user, total, true);
    }

    /// @dev Marks at most MAX_PROCESS_PER_CALL pending credits and returns their sum.
    ///      The next call resumes at `lastPaidIndex`. A finished pass wraps to zero
    ///      so a later credit is not skipped forever.
    function _markPaid(Ledger storage L, address referrer, bool isBnb) internal returns (uint256 marked) {
        uint256[] storage ids = L.referrerStakeIds[referrer];
        uint256 n = ids.length;
        if (n == 0) return 0;
        uint256 i = L.lastPaidIndex[referrer];
        if (i >= n) i = 0;
        uint256 processed;
        while (processed < MAX_PROCESS_PER_CALL && i < n) {
            uint256 stakeId = ids[i];
            if (L.escrowInfo[stakeId].isBnb == isBnb) {
                Credit[] storage credits = L.credits[stakeId];
                uint256 cLen = credits.length;
                for (uint256 c; c < cLen; ++c) {
                    Credit storage credit = credits[c];
                    if (credit.referrer != referrer || credit.status != CREDIT_PENDING) continue;
                    credit.status = CREDIT_PAID;
                    marked += credit.amount;
                }
            }
            unchecked {
                ++i;
                ++processed;
            }
        }
        L.lastPaidIndex[referrer] = i >= n ? 0 : i;
    }

    /// @dev Returns the principal liquidity obtained now. When the yield source cannot return the
    ///      full amount, the liquid buffer covers what it can and the rest is booked as
    ///      `pendingPrincipalDebt` instead of reverting. The user keeps a claim on the shortfall.
    function _release(Ledger storage L, Env memory e, address user, uint256 amount, bool isBnb)
        internal
        returns (uint256 released)
    {
        if (amount == 0) return 0;
        if (isBnb) {
            L.activeStakeBnb[user] -= amount;
            L.totalBnbPrincipal -= amount;
            L.totalBnbStaking -= amount;
        } else {
            L.activeStakeUsdt[user] -= amount;
            L.totalUsdtPrincipal -= amount;
            L.totalUsdtStaking -= amount;
        }

        uint256 buffer = isBnb ? L.liquidBufferBnb : L.liquidBufferUsdt;
        uint256 fromBuffer = buffer < amount ? buffer : amount;
        if (fromBuffer != 0) {
            if (isBnb) L.liquidBufferBnb = buffer - fromBuffer;
            else L.liquidBufferUsdt = buffer - fromBuffer;
        }
        released = fromBuffer;

        uint256 fromYield = amount - fromBuffer;
        if (fromYield != 0) {
            address token = isBnb ? e.wbnb : e.usdt;
            uint256 pulled = _tryWithdraw(e, token, fromYield);
            if (pulled != 0) {
                if (isBnb) L.principalInYieldBnb = L.principalInYieldBnb > pulled ? L.principalInYieldBnb - pulled : 0;
                else L.principalInYieldUsdt = L.principalInYieldUsdt > pulled ? L.principalInYieldUsdt - pulled : 0;
                released += pulled;
            }
        }

        if (released < amount) {
            uint256 shortfall = amount - released;
            if (isBnb) {
                L.pendingPrincipalDebtBnb[user] += shortfall;
                L.totalPendingPrincipalDebtBnb += shortfall;
            } else {
                L.pendingPrincipalDebt[user] += shortfall;
                L.totalPendingPrincipalDebt += shortfall;
            }
            emit PartialPayout(user, amount, released, isBnb);
        }
    }

    function _claimDebt(Ledger storage L, Env memory e, address user, bool isBnb, uint256 debt) internal {
        if (debt == 0) return;
        address token = isBnb ? e.wbnb : e.usdt;
        uint256 pulled = _tryWithdraw(e, token, debt);
        if (pulled == 0) return;
        if (isBnb) {
            L.pendingPrincipalDebtBnb[user] = debt - pulled;
            L.totalPendingPrincipalDebtBnb -= pulled;
            L.principalInYieldBnb = L.principalInYieldBnb > pulled ? L.principalInYieldBnb - pulled : 0;
        } else {
            L.pendingPrincipalDebt[user] = debt - pulled;
            L.totalPendingPrincipalDebt -= pulled;
            L.principalInYieldUsdt = L.principalInYieldUsdt > pulled ? L.principalInYieldUsdt - pulled : 0;
        }
        _send(e, user, pulled, isBnb);
        emit PrincipalDebtClaimed(user, pulled, isBnb);
    }

    /// @dev Pulls from the yield source without reverting. Measures the real balance delta so a
    ///      partial fill or a paused market is treated as "less liquidity available", not a failure.
    function _tryWithdraw(Env memory e, address token, uint256 requested) internal returns (uint256 got) {
        if (requested == 0) return 0;
        uint256 before = IERC20(token).balanceOf(address(this));
        try IYieldSource(e.yieldSource).withdraw(token, requested, address(this)) returns (uint256) {
            // measured below
        } catch {
            return 0;
        }
        uint256 afterBal = IERC20(token).balanceOf(address(this));
        got = afterBal > before ? afterBal - before : 0;
        if (got > requested) got = requested;
    }

    function _send(Env memory e, address to, uint256 amount, bool isBnb) internal {
        if (isBnb) {
            IWBNB(e.wbnb).withdraw(amount);
            (bool ok,) = payable(to).call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            IERC20(e.usdt).safeTransfer(to, amount);
        }
    }

    function _tryPrice(Env memory e) internal view returns (bool ok, uint256 price, bool invalid) {
        try AggregatorV3Interface(e.priceFeed).latestRoundData() returns (
            uint80 roundId, int256 answer, uint256, uint256 updatedAt, uint80 answeredInRound
        ) {
            if (answer <= 0) return (false, 0, true);
            if (answeredInRound < roundId || updatedAt == 0 || block.timestamp - updatedAt > PRICE_STALENESS) {
                return (false, 0, false);
            }
            uint8 dec = AggregatorV3Interface(e.priceFeed).decimals();
            price = uint256(answer);
            if (dec < 18) price *= 10 ** (18 - dec);
            else if (dec > 18) price /= 10 ** (dec - 18);
            ok = true;
        } catch {
            return (false, 0, false);
        }
    }

    function _minLoad(uint256 amount, Plan memory plan, uint256 slots, bool amort) internal pure returns (uint256) {
        uint256 minGross = Math.mulDiv(amount, plan.dailyMinBps, BPS);
        if (amort) return minGross - amount / slots;
        return minGross;
    }

    function _amort(uint256 planId) internal pure returns (bool) {
        return planId >= 6 && planId <= 8;
    }

    function _tokenKey(uint256 day, bool isBnb) internal pure returns (uint256) {
        return (day << 1) | (isBnb ? 1 : 0);
    }

    function _rateKey(uint256 day, bool isBnb, uint256 planId) internal pure returns (uint256) {
        return (day << 8) | (isBnb ? 128 : 0) | planId;
    }
}
