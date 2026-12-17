// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AggregatorV3Interface} from "../interfaces/AggregatorV3Interface.sol";
import {IAaveV3Pool} from "../interfaces/IAaveV3Pool.sol";
import {IRelayRouterV3} from "../interfaces/IRelayRouterV3.sol";
import {IYieldSource} from "../interfaces/IYieldSource.sol";
import {IWBNB} from "../interfaces/IWBNB.sol";
import {SlotCalendar} from "./SlotCalendar.sol";
import {Credit, Env, EscrowInfo, Ledger, Plan, Stake} from "./VaultTypes.sol";
import {SlotBook} from "./SlotBook.sol";


/// @title YieldEngine
/// @notice Immutable settlement logic for AltexeraSecureVault. Linked once, at deploy, and never swapped.
/// @dev Daily rates are a band. The floor is drawn from the pool and then the reserve. Anything above the
///      floor comes only from the free pool. A gap is `unfundedYield` and is not payable until funded.
///      Referral credits escrow for 7 days. An early exit cancels unpaid credits and, once a credit has
///      been paid, raises the penalty from 2% up to that amount. Yield not yet accrued to a slot is forfeited.
///      Saturday and Sunday UTC profit is booked entirely to the reserve.
library YieldEngine {
    using SafeERC20 for IERC20;

    uint256 private constant DAY = 1 days;
    uint256 private constant WEEK = 7 days;
    uint8 private constant CREDIT_ESCROW = 1;
    uint8 private constant CREDIT_PENDING = 2;
    uint8 private constant CREDIT_PAID = 3;
    uint8 private constant CREDIT_REVOKED = 4;
    uint256 private constant BUFFER_BPS = 2_000;
    uint256 private constant RESERVE_BPS = 2_500;
    uint256 private constant EMERGENCY_PENALTY_BPS = 200;
    uint256 private constant BPS = 10_000;
    uint256 private constant MIN_PAYOUT = 5e18;
    uint256 private constant PRICE_STALENESS = 1 hours;
    uint256 private constant SCALE = 1e18;
    uint256 private constant MAX_LEVELS = 30;
    uint256 private constant MAX_SLOTS = 40;
    uint256 private constant MAX_STAKES = 8;
    /// @notice Referral credits vested for one referrer per keeper call.
    uint256 private constant MAX_PROCESS_PER_CALL = 10;
    /// @notice A new deposit needs at least this many business days of floor payouts already funded.
    uint256 private constant MIN_COVERAGE_DAYS = 3;

    event Deposit(address indexed user, uint256 indexed planId, uint256 amount, bool isBnb);
    event PrincipalReturned(address indexed user, uint256 indexed stakeIndex, uint256 principal, bool isBnb);
    event AutoPayout(address indexed user, uint256 amount, bool isBnb);
    event YieldAccrued(address indexed user, uint256 amount, bool isBnb);
    event ArbitrageProfitCaptured(
        address indexed bot, address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut, uint256 profit
    );
    event ExternalProfitReported(address indexed bot, uint256 usdtAmount, uint256 bnbAmount);
    event Strategy(uint8 indexed strategyId, address indexed bot, uint256 usdtAmount, uint256 bnbAmount);
    event ReferralPaid(address indexed referrer, address indexed depositor, uint256 amount, uint8 level, bool isBnb);
    event EmergencyWithdraw(
        address indexed user, uint256 indexed stakeIndex, uint256 refund, uint256 penalty, bool isBnb
    );
    event JurisdictionBlocked(address indexed account);
    event ReserveFunded(address indexed from, uint256 usdtAmount, uint256 bnbAmount);
    event PartialPayout(address indexed user, uint256 requested, uint256 actual, bool isBnb);
    event Harvested(address indexed asset, uint256 amount, bool isBnb);

    error InvalidAmount();
    error InvalidPlan();
    error InvalidStake();
    error InvalidToken();
    error NotRegistered();
    error InactiveStake();
    error NotMature();
    error BelowMinimum();
    error AccountingInvariant();
    error RestrictedJurisdiction();
    error ArbitrageLoss();
    error InsufficientOutput();
    error InsufficientLiquidity();
    error StalePrice();
    error InvalidPrice();
    error BotSelfReferral();
    error TransferFailed();
    error CoverageShortfall();
    error AlreadyAccruedToday();

    function initPlans(Ledger storage L) public {
        L.plans[1] = Plan(100e18, 2999e18, 40 days, 75, 90, false);
        L.plans[2] = Plan(3000e18, 19999e18, 55 days, 95, 120, false);
        L.plans[3] = Plan(20000e18, 49999e18, 70 days, 125, 140, false);
        L.plans[4] = Plan(50000e18, 399999e18, 85 days, 145, 160, false);
        L.plans[5] = Plan(400000e18, 999999e18, 100 days, 165, 190, false);
        L.plans[6] = Plan(1 ether, 29 ether, 90 days, 200, 235, true);
        L.plans[7] = Plan(30 ether, 249 ether, 110 days, 240, 275, true);
        L.plans[8] = Plan(250 ether, 1500 ether, 130 days, 280, 315, true);
        L.plans[9] = Plan(5000e18, 1000000e18, 360 days, 310, 370, false);
        L.plans[10] = Plan(5 ether, 1500 ether, 360 days, 310, 370, true);
    }

    function deposit(Ledger storage L, Env memory e, uint256 planId, uint256 amount) public {
        _guard(L, msg.sender);
        Plan memory plan = L.plans[planId];
        if (plan.duration == 0 || plan.isBnb) revert InvalidPlan();
        if (amount < plan.minAmount || amount > plan.maxAmount) revert InvalidAmount();
        if (!L.nodes[msg.sender].registered) revert NotRegistered();
        uint256 slots = SlotCalendar.slotCount(block.timestamp, plan.duration);
        if (slots == 0 || slots > type(uint16).max) revert AccountingInvariant();
        uint256 newLoad = _minLoad(amount, plan, slots, _amort(planId));
        _requireCoverage(L, false, newLoad);
        IERC20(e.usdt).safeTransferFrom(msg.sender, address(this), amount);
        _openStake(L, e, msg.sender, planId, amount, false);
    }

    function depositBNB(Ledger storage L, Env memory e, uint256 planId) public {
        _guard(L, msg.sender);
        Plan memory plan = L.plans[planId];
        if (plan.duration == 0 || !plan.isBnb) revert InvalidPlan();
        if (msg.value < plan.minAmount || msg.value > plan.maxAmount) revert InvalidAmount();
        if (!L.nodes[msg.sender].registered) revert NotRegistered();
        if (_bnbToUsdt(e, msg.value) < MIN_PAYOUT) revert BelowMinimum();
        uint256 slots = SlotCalendar.slotCount(block.timestamp, plan.duration);
        if (slots == 0 || slots > type(uint16).max) revert AccountingInvariant();
        uint256 newLoad = _minLoad(msg.value, plan, slots, _amort(planId));
        _requireCoverage(L, true, newLoad);
        IWBNB(e.wbnb).deposit{value: msg.value}();
        _openStake(L, e, msg.sender, planId, msg.value, true);
    }

    /// @dev One public accrual per user per UTC day. Blocks repeated calls that could move a rate.
    function accrue(Ledger storage L, Env memory e, address user) public {
        if (user == address(0)) revert InvalidAmount();
        uint256 today = block.timestamp / DAY;
        if (L.lastAccruedDay[user] == today) revert AlreadyAccruedToday();
        L.lastAccruedDay[user] = today;
        SlotBook.accrue(L, e, user);
    }

    /// @dev The per-user body of `processPayouts`. The vault wraps each call in try/catch so one bad
    ///      recipient cannot block the batch.
    function processOneUser(Ledger storage L, Env memory e, address user) public {
        SlotBook.accrue(L, e, user);
        SlotBook.closeMatured(L, e, user, MAX_STAKES);
        _vest(L, e, user);
        SlotBook.payout(L, e, user, false, false);
        SlotBook.payout(L, e, user, true, false);
    }

    function closeStake(Ledger storage L, Env memory e, uint256 index) public {
        Stake storage s = _stake(L, msg.sender, index);
        if (!s.active) revert InactiveStake();
        Plan memory plan = L.plans[s.planId];
        if (block.timestamp < uint256(s.startTime) + plan.duration) revert NotMature();
        SlotBook.cover(L, e, msg.sender, false);
        SlotBook.cover(L, e, msg.sender, true);
        SlotBook.settleFully(L, e, msg.sender, s);
        if (_amort(s.planId)) {
            SlotBook.payAmortRemainder(L, e, msg.sender, index, s);
            SlotBook.payout(L, e, msg.sender, true, true);
            return;
        }
        if (s.active) SlotBook.finishTerm(L, e, msg.sender, index, s, plan);
    }

    function emergencyWithdraw(Ledger storage L, Env memory e, uint256 index) public {
        Stake storage s = _stake(L, msg.sender, index);
        if (!s.active) revert InactiveStake();
        Plan memory plan = L.plans[s.planId];
        bool isBnb = plan.isBnb;
        bool long = s.planId >= 9;

        if (block.timestamp >= uint256(s.startTime) + plan.duration) {
            SlotBook.cover(L, e, msg.sender, false);
            SlotBook.cover(L, e, msg.sender, true);
            SlotBook.settleFully(L, e, msg.sender, s);
            if (_amort(s.planId)) SlotBook.payAmortRemainder(L, e, msg.sender, index, s);
            else if (s.active) SlotBook.finishTerm(L, e, msg.sender, index, s, plan);
            SlotBook.payout(L, e, msg.sender, false, true);
            SlotBook.payout(L, e, msg.sender, true, true);
            return;
        }

        if (!long) {
            SlotBook.cover(L, e, msg.sender, false);
            SlotBook.cover(L, e, msg.sender, true);
            SlotBook.settleFully(L, e, msg.sender, s);
            if (!s.active) {
                SlotBook.payout(L, e, msg.sender, isBnb, true);
                return;
            }
        } else {
            SlotBook.seizeLong(L, msg.sender, s, isBnb);
        }

        uint256 paidReferral = _revoke(L, s.bonusId, isBnb);
        uint256 base = isBnb ? uint256(s.amount) - s.principalPaid : uint256(s.amount);
        s.active = false;
        SlotBook.forget(L, s, isBnb);
        // A deposit that never reaches maturity must not leave its volume in the upline's rank.
        SlotBook.reverseTurnover(L, s.bonusId);
        (uint256 refund, uint256 penaltyBooked) =
            SlotBook.settleEarlyExit(L, e, msg.sender, base, paidReferral, isBnb);
        emit EmergencyWithdraw(msg.sender, index, refund, penaltyBooked, isBnb);
    }

    function claimPendingPrincipal(Ledger storage L, Env memory e) public {
        SlotBook.claimDebt(L, e, msg.sender, false, L.pendingPrincipalDebt[msg.sender]);
        SlotBook.claimDebt(L, e, msg.sender, true, L.pendingPrincipalDebtBnb[msg.sender]);
    }

    function releaseReservedExtra(Ledger storage L, uint256 day) public {
        SlotBook.releaseReservedExtra(L, day);
    }

    /// @notice Moves accrued Aave interest above tracked principal plus reserve into the revenue pool.
    /// @dev Never touches principal or pending obligations: only the surplus above `principalInYield + reserveFund`.
    function harvest(Ledger storage L, Env memory e) public {
        _harvestToken(L, e, e.usdt, false);
        _harvestToken(L, e, e.wbnb, true);
    }

    function fundReserve(Ledger storage L, Env memory e, uint256 usdtAmount, uint256 bnbAmount) public {
        if (usdtAmount == 0 && bnbAmount == 0) revert InvalidAmount();
        if (usdtAmount != 0) {
            IERC20(e.usdt).safeTransferFrom(msg.sender, address(this), usdtAmount);
            SlotBook.pushReserve(e, e.usdt, usdtAmount, false, L);
        }
        if (bnbAmount != 0) {
            if (msg.value > bnbAmount) revert InvalidAmount();
            if (msg.value != 0) IWBNB(e.wbnb).deposit{value: msg.value}();
            uint256 fromWbnb = bnbAmount - msg.value;
            if (fromWbnb != 0) IERC20(e.wbnb).safeTransferFrom(msg.sender, address(this), fromWbnb);
            SlotBook.pushReserve(e, e.wbnb, bnbAmount, true, L);
        } else if (msg.value != 0) {
            revert InvalidAmount();
        }
        emit ReserveFunded(msg.sender, usdtAmount, bnbAmount);
    }

    function executeArbitrage(
        Ledger storage L,
        Env memory e,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        bytes calldata routeData
    ) public {
        if (amountIn == 0) revert InvalidAmount();
        if (!_supported(e, tokenIn) || !_supported(e, tokenOut) || tokenIn != tokenOut) revert InvalidToken();
        bool isBnb = tokenIn == e.wbnb;
        uint256 poolBal = isBnb ? L.protocolRevenuePoolBnb : L.protocolRevenuePoolUsdt;
        if (amountIn > poolBal) revert InsufficientLiquidity();

        uint256 nativeBefore = address(this).balance;
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));
        IERC20(tokenIn).forceApprove(e.relay, amountIn);
        IRelayRouterV3(e.relay).multicall(abi.decode(routeData, (IRelayRouterV3.Call3Value[])), address(this), address(0), bytes(""));
        IERC20(tokenIn).forceApprove(e.relay, 0);
        if (address(this).balance < nativeBefore) revert AccountingInvariant();
        uint256 outAfter = IERC20(tokenOut).balanceOf(address(this));
        if (outAfter <= outBefore) revert ArbitrageLoss();
        uint256 profit = outAfter - outBefore;
        uint256 amountOut = profit + amountIn;
        if (amountOut < minAmountOut) revert InsufficientOutput();
        SlotBook.recognize(L, e, tokenOut, profit, isBnb);
        emit ArbitrageProfitCaptured(msg.sender, tokenIn, tokenOut, amountIn, amountOut, profit);
        emit Strategy(1, msg.sender, isBnb ? 0 : profit, isBnb ? profit : 0);
    }

    function reportExternalProfit(Ledger storage L, Env memory e, uint256 usdtAmount, uint256 bnbAmount) public {
        _reportExternalProfit(L, e, usdtAmount, bnbAmount, 0);
    }

    function reportExternalProfit(
        Ledger storage L,
        Env memory e,
        uint256 usdtAmount,
        uint256 bnbAmount,
        uint8 strategyId
    ) public {
        _reportExternalProfit(L, e, usdtAmount, bnbAmount, strategyId);
    }

    function readPrice(Env memory e) public view returns (uint256) {
        (bool ok, uint256 price, bool invalid) = SlotBook.tryPrice(e);
        if (invalid) revert InvalidPrice();
        if (!ok) revert StalePrice();
        return price;
    }

    function levelRate(uint8 rank, uint8 level) public pure returns (uint256) {
        return _levelRate(rank, level);
    }

    function rankFor(uint256 volume) public pure returns (uint8) {
        return _rankFor(volume);
    }

    function previewSlots(uint256 start, uint256 duration) public pure returns (uint256) {
        return SlotCalendar.slotCount(start, duration);
    }

    /// @notice Exit penalty: the greater of 2% of the remaining principal and the referral already paid on it.
    function exitPenalty(Ledger storage L, address user, uint256 index) public view returns (uint256) {
        if (index >= L.stakes[user].length) revert InvalidStake();
        Stake storage s = L.stakes[user][index];
        Plan memory plan = L.plans[s.planId];
        uint256 base = plan.isBnb ? uint256(s.amount) - s.principalPaid : uint256(s.amount);
        uint256 floorPenalty = Math.mulDiv(base, EMERGENCY_PENALTY_BPS, BPS);
        uint256 paid = _paidReferral(L, s.bonusId);
        uint256 penalty = paid > floorPenalty ? paid : floorPenalty;
        return penalty > base ? base : penalty;
    }

    function _openStake(Ledger storage L, Env memory e, address user, uint256 planId, uint256 amount, bool isBnb)
        internal
    {
        uint256 buffer = Math.mulDiv(amount, BUFFER_BPS, BPS);
        uint256 toSupply = amount - buffer;
        if (toSupply != 0) {
            address token = isBnb ? e.wbnb : e.usdt;
            IERC20(token).forceApprove(e.yieldSource, toSupply);
            IYieldSource(e.yieldSource).supply(token, toSupply, address(this), 0);
            IERC20(token).forceApprove(e.yieldSource, 0);
        }
        if (isBnb) {
            L.liquidBufferBnb += buffer;
            L.principalInYieldBnb += toSupply;
            L.totalBnbPrincipal += amount;
            L.totalBnbStaking += amount;
            L.activeStakeBnb[user] += amount;
        } else {
            L.liquidBufferUsdt += buffer;
            L.principalInYieldUsdt += toSupply;
            L.totalUsdtPrincipal += amount;
            L.totalUsdtStaking += amount;
            L.activeStakeUsdt[user] += amount;
        }

        Plan memory plan = L.plans[planId];
        uint256 slots = SlotCalendar.slotCount(block.timestamp, plan.duration);
        if (slots == 0 || slots > type(uint16).max) revert AccountingInvariant();
        if (_amort(planId) && uint256(plan.dailyMinBps) * slots <= BPS) revert AccountingInvariant();

        uint256 stakeId = L.nextBonusStakeId++;
        if (stakeId > type(uint32).max) revert AccountingInvariant();
        L.escrowInfo[stakeId] = EscrowInfo(uint64(block.timestamp + WEEK), isBnb);
        L.hasDeposited[user] = true;
        _distribute(L, e, user, amount, isBnb, stakeId);

        uint256 load = _minLoad(amount, plan, slots, _amort(planId));
        L.activeAmountByPlan[planId] += amount;
        if (isBnb) {
            L.bnbEarning += amount;
            L.bnbMinLoad += load;
        } else {
            L.usdtEarning += amount;
            L.usdtMinLoad += load;
        }
        L.stakes[user].push(
            Stake({
                amount: uint128(amount),
                startTime: uint128(block.timestamp),
                principalPaid: 0,
                lockedYield: 0,
                stakeUnfunded: 0,
                paidSlots: 0,
                slotCount: uint16(slots),
                planId: uint8(planId),
                active: true,
                bonusId: uint32(stakeId)
            })
        );
        emit Deposit(user, planId, amount, isBnb);
    }


    function _distribute(Ledger storage L, Env memory e, address user, uint256 amount, bool isBnb, uint256 stakeId)
        internal
    {
        if (L.isWhitelistedBot[user]) revert BotSelfReferral();
        address current = L.nodes[user].parent;
        address[30] memory trail;
        uint8 depth;
        uint256 usdAmount = isBnb ? _bnbToUsdt(e, amount) : amount;
        // Recorded once per stake so an early exit can take the same USD amount back out of every upline.
        L.stakeTurnoverUsd[uint32(stakeId)] = usdAmount;
        for (uint8 level = 1; level <= MAX_LEVELS && current != address(0); ++level) {
            if (current == user || L.isWhitelistedBot[current]) break;
            bool seen;
            for (uint8 j; j < depth; ++j) if (trail[j] == current) seen = true;
            if (seen) break;
            trail[depth++] = current;
            L.structuralTurnover[current] += usdAmount;
            uint256 reward = Math.mulDiv(amount, _levelRate(_rankFor(L.structuralTurnover[current]), level), BPS);
            if (reward != 0) {
                if (reward > type(uint128).max) revert AccountingInvariant();
                if (isBnb) L.escrowedBonusesBnb[current][stakeId] = reward;
                else L.escrowedBonusesUsdt[current][stakeId] = reward;
                L.credits[stakeId].push(Credit(current, uint128(reward), CREDIT_ESCROW));
                L.referrerStakeIds[current].push(stakeId);
                emit ReferralPaid(current, user, reward, level, isBnb);
            }
            current = L.nodes[current].parent;
        }
    }

    function _vest(Ledger storage L, Env memory e, address referrer) internal {
        uint256[] storage ids = L.referrerStakeIds[referrer];
        uint256 n = ids.length;
        if (n == 0) return;
        uint256 i = L.lastVestedIndex[referrer];
        if (i >= n) i = 0;
        uint256 processed;
        while (processed < MAX_PROCESS_PER_CALL && i < n) {
            uint256 stakeId = ids[i];
            EscrowInfo memory info = L.escrowInfo[stakeId];
            if (block.timestamp >= info.unlockTime) {
                Credit[] storage credits = L.credits[stakeId];
                uint256 cLen = credits.length;
                for (uint256 c; c < cLen; ++c) {
                    Credit storage credit = credits[c];
                    if (credit.referrer != referrer || credit.status != CREDIT_ESCROW) continue;
                    uint256 amount = credit.amount;
                    uint256 got = SlotBook.draw(L, e, amount, info.isBnb, true);
                    if (got == 0) continue;
                    bool isPartial = got < amount;
                    if (isPartial) {
                        // Split the credit: the unpaid remainder stays in escrow and the paid part
                        // becomes its own PENDING credit so `_markPaid` can settle it in this payout.
                        credit.amount = uint128(amount - got);
                        credits.push(Credit(referrer, uint128(got), CREDIT_PENDING));
                        cLen = credits.length;
                    } else {
                        credit.status = CREDIT_PENDING;
                    }
                    if (info.isBnb) {
                        L.escrowedBonusesBnb[referrer][stakeId] = amount - got;
                        L.pendingBonusesBnb[referrer] += got;
                        L.totalPendingBonusesBnb += got;
                    } else {
                        L.escrowedBonusesUsdt[referrer][stakeId] = amount - got;
                        L.pendingBonusesUsdt[referrer] += got;
                        L.totalPendingBonusesUsdt += got;
                    }
                    if (isPartial) {
                        // Do not move the cursor past a stake with an escrow remainder.
                        L.lastVestedIndex[referrer] = i;
                        return;
                    }
                }
            }
            unchecked {
                ++i;
                ++processed;
            }
        }
        L.lastVestedIndex[referrer] = i >= n ? 0 : i;
    }


    function _revoke(Ledger storage L, uint256 stakeId, bool isBnb) internal returns (uint256 paid) {
        Credit[] storage credits = L.credits[stakeId];
        uint256 n = credits.length;
        for (uint256 i; i < n; ++i) {
            Credit storage credit = credits[i];
            uint256 amount = credit.amount;
            if (credit.status == CREDIT_PAID) paid += amount;
            else if (credit.status == CREDIT_PENDING) {
                credit.status = CREDIT_REVOKED;
                if (isBnb) {
                    L.pendingBonusesBnb[credit.referrer] -= amount;
                    L.totalPendingBonusesBnb -= amount;
                    L.protocolRevenuePoolBnb += amount;
                } else {
                    L.pendingBonusesUsdt[credit.referrer] -= amount;
                    L.totalPendingBonusesUsdt -= amount;
                    L.protocolRevenuePoolUsdt += amount;
                }
            } else if (credit.status == CREDIT_ESCROW) {
                credit.status = CREDIT_REVOKED;
            }
            if (isBnb) L.escrowedBonusesBnb[credit.referrer][stakeId] = 0;
            else L.escrowedBonusesUsdt[credit.referrer][stakeId] = 0;
        }
    }

    function _paidReferral(Ledger storage L, uint32 stakeId) internal view returns (uint256 paid) {
        Credit[] storage credits = L.credits[stakeId];
        uint256 n = credits.length;
        for (uint256 i; i < n; ++i) {
            if (credits[i].status == CREDIT_PAID) paid += credits[i].amount;
        }
    }

    function _reportExternalProfit(Ledger storage L, Env memory e, uint256 usdtAmount, uint256 bnbAmount, uint8 strategyId)
        internal
    {
        if (usdtAmount == 0 && bnbAmount == 0) revert InvalidAmount();
        if (usdtAmount != 0) {
            IERC20(e.usdt).safeTransferFrom(msg.sender, address(this), usdtAmount);
            SlotBook.recognize(L, e, e.usdt, usdtAmount, false);
        }
        if (bnbAmount != 0) {
            if (msg.value > bnbAmount) revert InvalidAmount();
            if (msg.value != 0) IWBNB(e.wbnb).deposit{value: msg.value}();
            uint256 fromWbnb = bnbAmount - msg.value;
            if (fromWbnb != 0) IERC20(e.wbnb).safeTransferFrom(msg.sender, address(this), fromWbnb);
            SlotBook.recognize(L, e, e.wbnb, bnbAmount, true);
        } else if (msg.value != 0) {
            revert InvalidAmount();
        }
        emit ExternalProfitReported(msg.sender, usdtAmount, bnbAmount);
        emit Strategy(strategyId, msg.sender, usdtAmount, bnbAmount);
    }

    function _harvestToken(Ledger storage L, Env memory e, address asset, bool isBnb) internal {
        uint256 balance = _suppliedBalance(e, asset);
        if (balance == 0) return;
        uint256 tracked = isBnb
            ? L.principalInYieldBnb + L.reserveFundBnb
            : L.principalInYieldUsdt + L.reserveFundUsdt;
        if (balance <= tracked) return;
        uint256 interest = balance - tracked;
        uint256 before = IERC20(asset).balanceOf(address(this));
        try IYieldSource(e.yieldSource).withdraw(asset, interest, address(this)) returns (uint256) {
            // measured below
        } catch {
            return;
        }
        uint256 afterBal = IERC20(asset).balanceOf(address(this));
        uint256 got = afterBal > before ? afterBal - before : 0;
        if (got == 0) return;
        if (isBnb) L.protocolRevenuePoolBnb += got;
        else L.protocolRevenuePoolUsdt += got;
        emit Harvested(asset, got, isBnb);
    }

    /// @dev Supplied balance of `asset` for this vault. Adapters expose it directly; the raw Aave V3
    ///      Pool does not, so fall back to the aToken balance held by the vault. Returns 0 if neither
    ///      works, which makes `harvest` a no-op rather than a revert.
    function _suppliedBalance(Env memory e, address asset) internal view returns (uint256) {
        try IYieldSource(e.yieldSource).suppliedBalance(asset, address(this)) returns (uint256 b) {
            return b;
        } catch {}
        try IAaveV3Pool(e.yieldSource).getReserveData(asset) returns (IAaveV3Pool.ReserveData memory data) {
            if (data.aTokenAddress == address(0)) return 0;
            return IERC20(data.aTokenAddress).balanceOf(address(this));
        } catch {
            return 0;
        }
    }

    function _requireCoverage(Ledger storage L, bool isBnb, uint256 newLoad) internal view {
        if (MIN_COVERAGE_DAYS == 0) return;
        uint256 existingLoad = isBnb ? L.bnbMinLoad : L.usdtMinLoad;
        uint256 load = existingLoad + newLoad;
        if (load == 0) return;
        uint256 funds = isBnb
            ? L.protocolRevenuePoolBnb + L.reserveFundBnb
            : L.protocolRevenuePoolUsdt + L.reserveFundUsdt;
        if (funds < MIN_COVERAGE_DAYS * load) revert CoverageShortfall();
    }

    function _bnbToUsdt(Env memory e, uint256 bnbAmount) internal view returns (uint256) {
        if (bnbAmount == 0) return 0;
        return Math.mulDiv(bnbAmount, readPrice(e), SCALE);
    }

    function _guard(Ledger storage L, address account) internal {
        if (L.restrictedJurisdictions[account]) {
            emit JurisdictionBlocked(account);
            revert RestrictedJurisdiction();
        }
    }

    function _stake(Ledger storage L, address user, uint256 index) internal view returns (Stake storage s) {
        if (index >= L.stakes[user].length) revert InvalidStake();
        return L.stakes[user][index];
    }

    function _supported(Env memory e, address token) internal pure returns (bool) {
        return token == e.usdt || token == e.wbnb;
    }

    function _minLoad(uint256 amount, Plan memory plan, uint256 slots, bool amort) internal pure returns (uint256) {
        uint256 minGross = Math.mulDiv(amount, plan.dailyMinBps, BPS);
        if (amort) return minGross - amount / slots;
        return minGross;
    }

    function _amort(uint256 planId) internal pure returns (bool) {
        return planId >= 6 && planId <= 8;
    }


    function _rankFor(uint256 volume) internal pure returns (uint8) {
        if (volume >= 100_000_000e18) return 11;
        if (volume >= 50_000_000e18) return 10;
        if (volume >= 25_000_000e18) return 9;
        if (volume >= 10_000_000e18) return 8;
        if (volume >= 5_000_000e18) return 7;
        if (volume >= 3_500_000e18) return 6;
        if (volume >= 1_000_000e18) return 5;
        if (volume >= 500_000e18) return 4;
        if (volume >= 250_000e18) return 3;
        if (volume >= 85_000e18) return 2;
        if (volume >= 25_000e18) return 1;
        return 0;
    }

    bytes private constant LEVEL_RATES = hex"01f4012c00640064006400000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000258012c00c800640064003200000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002bc019000c800c8006400640032003200000000000000000000000000000000000000000000000000000000000000000000000000000000000000000320019000c800c8006400640064006400320032000000000000000000000000000000000000000000000000000000000000000000000000000000000384019000c800c800c8006400640064003200320032003200000000000000000000000000000000000000000000000000000000000000000000000003e80190012c012c00c800c8006400640064003200320032001400140014000000000000000000000000000000000000000000000000000000000000044c0190012c012c00c800c800c8006400640064006400320032001e001e00140014000000000000000000000000000000000000000000000000000004b001f4012c012c00c800c800c800c8006400640064006400320032001e001400140014001400000000000000000000000000000000000000000000051402580190012c00c800c800c800c80064006400640064006400320032003200320032001e001e0014000000000000000000000000000000000000057802bc01900190012c012c00c800c800c800c800640064006400320032003200320032001e00140014001400140014001400000000000000000000057802bc01900190012c012c012c00c800c800c800640064006400640064003200320032001e0014001400140014001400140014001400000000000005dc02bc01900190012c012c012c00c800c800c8006400640064006400640064003200320028001e0014001400140014001400140014001400140014";

    function _levelRate(uint8 rank, uint8 level) internal pure returns (uint256) {
        if (rank > 11 || level == 0 || level > 30) return 0;
        uint256 i = (uint256(rank) * 30 + uint256(level - 1)) * 2;
        return (uint256(uint8(LEVEL_RATES[i])) << 8) | uint8(LEVEL_RATES[i + 1]);
    }
}
