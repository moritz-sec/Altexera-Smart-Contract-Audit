// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {AggregatorV3Interface} from "./interfaces/AggregatorV3Interface.sol";
import {IAaveV3Pool} from "./interfaces/IAaveV3Pool.sol";
import {IRelayRouterV3} from "./interfaces/IRelayRouterV3.sol";
import {IYieldSource} from "./interfaces/IYieldSource.sol";
import {IWBNB} from "./interfaces/IWBNB.sol";
import {Env, Ledger, Plan, ReferralNode, Stake} from "./libraries/VaultTypes.sol";
import {YieldEngine} from "./libraries/YieldEngine.sol";

/// @title AltexeraSecureVault
/// @notice Settlement layer for the Altexera desk. There is no user "claim" and no admin withdrawal.
/// @dev Daily rates are a band, not an unconditional promise. Every depositor of a plan shares one rate
///      for a UTC date. The floor is drawn from the revenue pool and then the reserve; a gap stays in
///      `unfundedYield` until funds arrive. Any rate above the floor is paid only from the free pool.
///
///      `YieldEngine` is a library linked into this bytecode at deploy. Its address cannot be changed.
///      There is no proxy and no admin call that chooses a target.
///
///      Rules that are not on the website and that this contract keeps:
///      - Referral credits sit in escrow for 7 days. `emergencyWithdraw` cancels credits that have not
///        been paid. If a credit was already paid, the penalty is the greater of 2% and that paid amount
///        (2% of the original USDT principal, or 2% of the unpaid BNB principal).
///      - Yield that has not yet accrued to a slot is forfeited on an early exit.
///      - The amount that can be paid cannot exceed the pool plus the reserve.
///      - A principal exit that cannot be fully funded by the yield source pays what liquidity exists and
///        records the rest as `pendingPrincipalDebt`, claimable once liquidity returns.
contract AltexeraSecureVault is ReentrancyGuard {
    uint256 private constant DAY = 1 days;

    uint256 public constant BUFFER_BPS = 2_000;
    uint256 public constant RESERVE_BPS = 2_500;
    uint256 public constant EMERGENCY_PENALTY_BPS = 200;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant MIN_PAYOUT_USDT = 5e18;
    uint256 public constant PRICE_STALENESS = 1 hours;
    uint256 public constant SHARE_SCALE = 1e18;
    uint256 public constant MAX_LEVELS = 30;
    /// @notice Slots settled for one user per keeper call. Older slots are paid on the next call.
    uint256 public constant MAX_SLOTS_PER_CALL = 40;
    /// @notice Matured non-amortizing stakes closed per user per keeper call.
    uint256 public constant MAX_STAKES_PER_CALL = 8;
    /// @notice Referral credits vested or marked paid per keeper call. The cursor resumes next call.
    uint256 public constant MAX_PROCESS_PER_CALL = 10;
    /// @notice A deposit needs at least this many business days of floor payouts already funded.
    uint256 public constant MIN_COVERAGE_DAYS = 3;

    IERC20 public immutable USDT;
    IWBNB public immutable WBNB;
    IYieldSource public immutable YIELD_SOURCE;
    AggregatorV3Interface public immutable CHAINLINK_BNB_USD;
    IRelayRouterV3 public immutable RELAY_ROUTER;
    address public immutable botManager;

    Ledger internal L;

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
    event BotUpdated(address indexed bot, bool allowed);
    event ReserveFunded(address indexed from, uint256 usdtAmount, uint256 bnbAmount);
    /// @notice A principal payout came up short; the remainder is claimable once liquidity returns.
    event PartialPayout(address indexed user, uint256 requested, uint256 actual, bool isBnb);
    /// @notice One user's settlement failed and was skipped; the rest of the batch continued.
    event PayoutFailed(address indexed user);
    event Harvested(address indexed asset, uint256 amount, bool isBnb);
    event ReservedExtraReleased(uint256 indexed day, bool isBnb, uint256 amount);
    event PrincipalDebtClaimed(address indexed user, uint256 amount, bool isBnb);

    error InvalidAmount();
    error InvalidAddress();
    error InvalidPlan();
    error InvalidStake();
    error InvalidToken();
    error NotRegistered();
    error AlreadyRegistered();
    error InactiveStake();
    error NotMature();
    error BelowMinimum();
    error Unauthorized();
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
    error NotAContract();
    error AlreadyAccruedToday();

    modifier onlyBot() {
        if (!L.isWhitelistedBot[msg.sender]) revert Unauthorized();
        _;
    }

    modifier onlyBotManager() {
        if (msg.sender != botManager) revert Unauthorized();
        _;
    }

    constructor(
        address _botManager,
        address[] memory _bots,
        address _usdt,
        address _wbnb,
        address _yieldSource,
        address _priceFeed,
        address _relayRouter
    ) {
        if (
            _botManager == address(0) || _usdt == address(0) || _wbnb == address(0) || _yieldSource == address(0)
                || _priceFeed == address(0) || _relayRouter == address(0)
        ) revert InvalidAddress();
        // The manager may not be the deployer key. In production it is a multisig.
        if (_botManager == msg.sender) revert InvalidAddress();
        // External settlement targets must be contracts, never EOAs. A mistyped address cannot be rescued.
        if (
            _usdt.code.length == 0 || _wbnb.code.length == 0 || _yieldSource.code.length == 0
                || _priceFeed.code.length == 0 || _relayRouter.code.length == 0
        ) revert NotAContract();
        botManager = _botManager;
        USDT = IERC20(_usdt);
        WBNB = IWBNB(_wbnb);
        YIELD_SOURCE = IYieldSource(_yieldSource);
        CHAINLINK_BNB_USD = AggregatorV3Interface(_priceFeed);
        RELAY_ROUTER = IRelayRouterV3(_relayRouter);
        uint256 len = _bots.length;
        for (uint256 i; i < len; ++i) {
            if (_bots[i] == address(0)) revert InvalidAddress();
            L.isWhitelistedBot[_bots[i]] = true;
            emit BotUpdated(_bots[i], true);
        }
        YieldEngine.initPlans(L);
    }

    /// @dev Only WBNB may deliver native BNB, and only as the result of an unwrap.
    receive() external payable {
        if (msg.sender != address(WBNB)) revert Unauthorized();
    }

    function setBot(address bot, bool allowed) external onlyBotManager {
        if (bot == address(0)) revert InvalidAddress();
        L.isWhitelistedBot[bot] = allowed;
        emit BotUpdated(bot, allowed);
    }

    function setJurisdiction(address account, bool restricted) external onlyBotManager {
        if (account == address(0)) revert InvalidAddress();
        L.restrictedJurisdictions[account] = restricted;
        if (restricted) emit JurisdictionBlocked(account);
    }

    /// @notice Parent is the zero address or an account that has deposited at least once.
    ///         The link stays valid after that deposit is closed.
    function joinNetwork(address parent) external {
        if (L.restrictedJurisdictions[msg.sender]) {
            emit JurisdictionBlocked(msg.sender);
            revert RestrictedJurisdiction();
        }
        if (L.isWhitelistedBot[msg.sender]) revert BotSelfReferral();
        if (L.nodes[msg.sender].registered) revert AlreadyRegistered();
        if (parent == msg.sender) revert InvalidAmount();
        if (parent != address(0) && !L.hasDeposited[parent]) revert NotRegistered();
        L.nodes[msg.sender] = ReferralNode(parent, true);
    }

    function deposit(uint256 planId, uint256 amount) external nonReentrant {
        YieldEngine.deposit(L, _env(), planId, amount);
    }

    function depositBNB(uint256 planId) external payable nonReentrant {
        YieldEngine.depositBNB(L, _env(), planId);
    }

    function accrueYield(address user) external nonReentrant {
        YieldEngine.accrue(L, _env(), user);
    }

    /// @notice Settles due slots, returns matured USDT and Long principal, and pays `users[i]`.
    /// @dev Each user is isolated: a reverting recipient is skipped and emits `PayoutFailed`.
    function processPayouts(address[] calldata users) external {
        uint256 len = users.length;
        for (uint256 i; i < len; ++i) {
            address user = users[i];
            if (user == address(0)) continue;
            try this.processOneUser(user) {
            } catch {
                emit PayoutFailed(user);
            }
        }
    }

    /// @dev One user's settlement body. Guarded by the reentrancy lock; the outer batch is not.
    function processOneUser(address user) external nonReentrant {
        YieldEngine.processOneUser(L, _env(), user);
    }

    /// @notice Backup path for principal at maturity. BNB plans 6–8 pay only a rounding remainder.
    function closeStake(uint256 index) external nonReentrant {
        YieldEngine.closeStake(L, _env(), index);
    }

    /// @notice Early exit. Due slots are settled first. Slots that are not yet due are forfeited.
    function emergencyWithdraw(uint256 index) external nonReentrant {
        YieldEngine.emergencyWithdraw(L, _env(), index);
    }

    /// @notice Claim any principal that a partial exit could not fund. Pays what the source returns now.
    function claimPendingPrincipal() external nonReentrant {
        YieldEngine.claimPendingPrincipal(L, _env());
    }

    /// @notice Seed the reserve. Anyone may call it. The whole amount is supplied to the yield source.
    function fundReserve(uint256 usdtAmount, uint256 bnbAmount) external payable nonReentrant {
        YieldEngine.fundReserve(L, _env(), usdtAmount, bnbAmount);
    }

    /// @notice Sweep accrued Aave interest above principal plus reserve into the revenue pool.
    /// @dev Permissionless. Never touches principal, pending yield, bonuses, or locked yield.
    function harvest() external nonReentrant {
        YieldEngine.harvest(L, _env());
    }

    /// @notice Return any unallocated extra yield for a past day to the pool. Permissionless.
    function releaseReservedExtra(uint256 day) external {
        YieldEngine.releaseReservedExtra(L, day);
    }

    function executeArbitrage(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        bytes calldata routeData
    ) external nonReentrant onlyBot {
        YieldEngine.executeArbitrage(L, _env(), tokenIn, tokenOut, amountIn, minAmountOut, routeData);
    }

    function reportExternalProfit(uint256 usdtAmount, uint256 bnbAmount) external payable nonReentrant onlyBot {
        YieldEngine.reportExternalProfit(L, _env(), usdtAmount, bnbAmount);
    }

    /// @notice Report profit under a named strategy. Emits `Strategy(strategyId, ...)`.
    function reportExternalProfit(uint256 usdtAmount, uint256 bnbAmount, uint8 strategyId)
        external
        payable
        nonReentrant
        onlyBot
    {
        YieldEngine.reportExternalProfit(L, _env(), usdtAmount, bnbAmount, strategyId);
    }

    function rankOf(address user) external view returns (uint8) {
        return YieldEngine.rankFor(L.structuralTurnover[user]);
    }

    function levelRate(uint8 rank, uint8 level) external pure returns (uint256) {
        return YieldEngine.levelRate(rank, level);
    }

    function awaitingUsdt(address user) external view returns (uint256) {
        return L.pendingYieldUsdt[user] + L.pendingBonusesUsdt[user];
    }

    function awaitingBnb(address user) external view returns (uint256) {
        return L.pendingYieldBnb[user] + L.pendingBonusesBnb[user];
    }

    function userStakes(address user, uint256 index) external view returns (Stake memory) {
        if (index >= L.stakes[user].length) revert InvalidStake();
        return L.stakes[user][index];
    }

    function stakeCount(address user) external view returns (uint256) {
        return L.stakes[user].length;
    }

    function isRegistered(address user) external view returns (bool) {
        return L.nodes[user].registered;
    }

    function referrerOf(address user) external view returns (address) {
        return L.nodes[user].parent;
    }

    function isBusinessDay() public view returns (bool) {
        return (block.timestamp / DAY + 3) % 7 < 5;
    }

    function previewSlots(uint256 start, uint256 duration) external pure returns (uint256) {
        return YieldEngine.previewSlots(start, duration);
    }

    function dailyRate(uint256 planId, uint256 day) external view returns (uint16) {
        uint256 key = (day << 8) | (L.plans[planId].isBnb ? 128 : 0) | planId;
        return L.dailyRateBps[key];
    }

    /// @notice Business days of floor payouts covered by the pool plus the reserve.
    /// @dev Accounting coverage. This remains the deposit gate, even though the reserve sits in Aave.
    function coverageDays(address token) external view returns (uint256) {
        bool isBnb = token == address(WBNB);
        if (!isBnb && token != address(USDT)) revert InvalidToken();
        uint256 load = isBnb ? L.bnbMinLoad : L.usdtMinLoad;
        if (load == 0) return type(uint256).max;
        uint256 funds = isBnb
            ? L.protocolRevenuePoolBnb + L.reserveFundBnb
            : L.protocolRevenuePoolUsdt + L.reserveFundUsdt;
        return funds / load;
    }

    /// @notice Business days of floor payouts covered by the liquid revenue pool only.
    /// @dev ALT-06 monitoring view: excludes `reserveFund`, which is supplied to Aave and may not be
    ///      immediately withdrawable. It is deliberately not used by the deposit coverage gate.
    function liquidCoverageDays(address token) external view returns (uint256) {
        bool isBnb = token == address(WBNB);
        if (!isBnb && token != address(USDT)) revert InvalidToken();
        uint256 load = isBnb ? L.bnbMinLoad : L.usdtMinLoad;
        if (load == 0) return type(uint256).max;
        uint256 funds = isBnb ? L.protocolRevenuePoolBnb : L.protocolRevenuePoolUsdt;
        return funds / load;
    }

    /// @notice Liquid plus supplied assets against principal, pending yield, pending bonuses, and debt.
    function getSolvencyStatus()
        external
        view
        returns (
            uint256 usdtAssets,
            uint256 usdtLiabilities,
            uint256 bnbAssets,
            uint256 bnbLiabilities,
            bool solvent
        )
    {
        usdtAssets = L.liquidBufferUsdt + L.protocolRevenuePoolUsdt + L.totalPendingYieldUsdt
            + L.totalPendingBonusesUsdt + L.totalLockedYieldUsdt + L.reservedExtraUsdt + L.principalInYieldUsdt
            + L.reserveFundUsdt;
        usdtLiabilities = L.totalUsdtPrincipal + L.totalPendingYieldUsdt + L.totalPendingBonusesUsdt
            + L.totalLockedYieldUsdt + L.totalPendingPrincipalDebt + L.totalUnfundedYieldUsdt;

        bnbAssets = L.liquidBufferBnb + L.protocolRevenuePoolBnb + L.totalPendingYieldBnb
            + L.totalPendingBonusesBnb + L.totalPendingPrincipalBnb + L.totalLockedYieldBnb + L.reservedExtraBnb
            + L.principalInYieldBnb + L.reserveFundBnb;
        bnbLiabilities = L.totalBnbPrincipal + L.totalPendingPrincipalBnb + L.totalPendingYieldBnb
            + L.totalPendingBonusesBnb + L.totalLockedYieldBnb + L.totalPendingPrincipalDebtBnb
            + L.totalUnfundedYieldBnb;

        solvent = usdtAssets >= usdtLiabilities && bnbAssets >= bnbLiabilities;
    }

    /// @notice Compares booked supplied assets with the yield source's actual supplied balance.
    /// @dev ALT-03 monitoring view. The actual read uses the same safe fallback as `harvest`:
    ///      adapter `suppliedBalance` first, then the Aave aToken balance. A failed read reports zero.
    ///      `usdtDelta` / `bnbDelta` are `actual - booked`, so a negative value means the external
    ///      protocol holds less than the vault's books claim.
    function getActualSolvency()
        external
        view
        returns (
            uint256 usdtSuppliedActual,
            uint256 usdtSuppliedBooked,
            uint256 bnbSuppliedActual,
            uint256 bnbSuppliedBooked,
            int256 usdtDelta,
            int256 bnbDelta,
            uint256 liquidUsdt,
            uint256 liquidBnb
        )
    {
        usdtSuppliedActual = _actualSuppliedBalance(address(USDT));
        bnbSuppliedActual = _actualSuppliedBalance(address(WBNB));
        usdtSuppliedBooked = L.principalInYieldUsdt + L.reserveFundUsdt;
        bnbSuppliedBooked = L.principalInYieldBnb + L.reserveFundBnb;
        usdtDelta = int256(usdtSuppliedActual) - int256(usdtSuppliedBooked);
        bnbDelta = int256(bnbSuppliedActual) - int256(bnbSuppliedBooked);
        liquidUsdt = L.liquidBufferUsdt + L.protocolRevenuePoolUsdt;
        liquidBnb = L.liquidBufferBnb + L.protocolRevenuePoolBnb;
    }

    /// @dev Mirrors YieldEngine's safe supplied-balance reader without adding a public library entry
    ///      point: an adapter can expose `suppliedBalance`, while the raw Aave Pool requires the
    ///      aToken balance from `getReserveData`. A failed read is reported as zero, not a revert.
    function _actualSuppliedBalance(address asset) internal view returns (uint256) {
        try YIELD_SOURCE.suppliedBalance(asset, address(this)) returns (uint256 b) {
            return b;
        } catch {}
        try IAaveV3Pool(address(YIELD_SOURCE)).getReserveData(asset) returns (IAaveV3Pool.ReserveData memory data) {
            if (data.aTokenAddress == address(0)) return 0;
            return IERC20(data.aTokenAddress).balanceOf(address(this));
        } catch {
            return 0;
        }
    }

    /// @notice Exit penalty for a stake: the greater of 2% of remaining principal and referral already paid.
    function getExitPenalty(address user, uint256 index) external view returns (uint256) {
        return YieldEngine.exitPenalty(L, user, index);
    }

    function getBnbUsdtPrice() external view returns (uint256) {
        return YieldEngine.readPrice(_env());
    }

    function usdtBuckets() external view returns (uint256 liquid, uint256 supplied) {
        liquid = L.liquidBufferUsdt + L.protocolRevenuePoolUsdt + L.totalPendingYieldUsdt + L.totalPendingBonusesUsdt
            + L.totalLockedYieldUsdt + L.reservedExtraUsdt;
        supplied = L.principalInYieldUsdt + L.reserveFundUsdt;
    }

    function bnbBuckets() external view returns (uint256 liquid, uint256 supplied) {
        liquid = L.liquidBufferBnb + L.protocolRevenuePoolBnb + L.totalPendingYieldBnb + L.totalPendingBonusesBnb
            + L.totalPendingPrincipalBnb + L.totalLockedYieldBnb + L.reservedExtraBnb;
        supplied = L.principalInYieldBnb + L.reserveFundBnb;
    }

    function plans(uint256 id) external view returns (Plan memory) {
        return L.plans[id];
    }

    function activeStakeUsdt(address user) external view returns (uint256) { return L.activeStakeUsdt[user]; }
    function activeStakeBnb(address user) external view returns (uint256) { return L.activeStakeBnb[user]; }
    function isWhitelistedBot(address bot) external view returns (bool) { return L.isWhitelistedBot[bot]; }
    function restrictedJurisdictions(address account) external view returns (bool) { return L.restrictedJurisdictions[account]; }
    function pendingYieldUsdt(address user) external view returns (uint256) { return L.pendingYieldUsdt[user]; }
    function pendingYieldBnb(address user) external view returns (uint256) { return L.pendingYieldBnb[user]; }
    function unfundedYieldUsdt(address user) external view returns (uint256) { return L.unfundedYieldUsdt[user]; }
    function unfundedYieldBnb(address user) external view returns (uint256) { return L.unfundedYieldBnb[user]; }
    function pendingBonusesUsdt(address user) external view returns (uint256) { return L.pendingBonusesUsdt[user]; }
    function pendingBonusesBnb(address user) external view returns (uint256) { return L.pendingBonusesBnb[user]; }
    function escrowedBonusesUsdt(address user, uint256 stakeId) external view returns (uint256) {
        return L.escrowedBonusesUsdt[user][stakeId];
    }
    function escrowedBonusesBnb(address user, uint256 stakeId) external view returns (uint256) {
        return L.escrowedBonusesBnb[user][stakeId];
    }
    function protocolRevenuePoolUsdt() external view returns (uint256) { return L.protocolRevenuePoolUsdt; }
    function protocolRevenuePoolBnb() external view returns (uint256) { return L.protocolRevenuePoolBnb; }
    function reserveFundUsdt() external view returns (uint256) { return L.reserveFundUsdt; }
    function reserveFundBnb() external view returns (uint256) { return L.reserveFundBnb; }
    function liquidBufferUsdt() external view returns (uint256) { return L.liquidBufferUsdt; }
    function liquidBufferBnb() external view returns (uint256) { return L.liquidBufferBnb; }
    function principalInYieldUsdt() external view returns (uint256) { return L.principalInYieldUsdt; }
    function principalInYieldBnb() external view returns (uint256) { return L.principalInYieldBnb; }
    function totalPendingYieldUsdt() external view returns (uint256) { return L.totalPendingYieldUsdt; }
    function totalPendingYieldBnb() external view returns (uint256) { return L.totalPendingYieldBnb; }
    function totalPendingBonusesUsdt() external view returns (uint256) { return L.totalPendingBonusesUsdt; }
    function totalPendingBonusesBnb() external view returns (uint256) { return L.totalPendingBonusesBnb; }
    function totalUnfundedYieldUsdt() external view returns (uint256) { return L.totalUnfundedYieldUsdt; }
    function totalUnfundedYieldBnb() external view returns (uint256) { return L.totalUnfundedYieldBnb; }
    function totalUsdtPrincipal() external view returns (uint256) { return L.totalUsdtPrincipal; }
    function totalUsdtStaking() external view returns (uint256) { return L.totalUsdtStaking; }
    function totalBnbPrincipal() external view returns (uint256) { return L.totalBnbPrincipal; }
    function totalBnbStaking() external view returns (uint256) { return L.totalBnbStaking; }
    function hasDeposited(address user) external view returns (bool) { return L.hasDeposited[user]; }
    function structuralTurnover(address user) external view returns (uint256) { return L.structuralTurnover[user]; }
    function lastVestedIndex(address user) external view returns (uint256) { return L.lastVestedIndex[user]; }
    function lastPaidIndex(address user) external view returns (uint256) { return L.lastPaidIndex[user]; }
    function lastProcessedIndex(address user) external view returns (uint256) { return L.lastProcessedIndex[user]; }
    function lastCoveredIndex(address user, bool isBnb) external view returns (uint256) {
        return L.lastCoveredIndex[user][isBnb];
    }
    function lastAccruedDay(address user) external view returns (uint256) { return L.lastAccruedDay[user]; }
    function pendingPrincipalBnb(address user) external view returns (uint256) { return L.pendingPrincipalBnb[user]; }
    function pendingPrincipalDebt(address user) external view returns (uint256) { return L.pendingPrincipalDebt[user]; }
    function pendingPrincipalDebtBnb(address user) external view returns (uint256) { return L.pendingPrincipalDebtBnb[user]; }
    function reservedExtraUsdt() external view returns (uint256) { return L.reservedExtraUsdt; }
    function reservedExtraBnb() external view returns (uint256) { return L.reservedExtraBnb; }
    function usdtEarning() external view returns (uint256) { return L.usdtEarning; }
    function bnbEarning() external view returns (uint256) { return L.bnbEarning; }
    function usdtMinLoad() external view returns (uint256) { return L.usdtMinLoad; }
    function bnbMinLoad() external view returns (uint256) { return L.bnbMinLoad; }

    function _env() internal view returns (Env memory) {
        return Env(address(USDT), address(WBNB), address(YIELD_SOURCE), address(CHAINLINK_BNB_USD), address(RELAY_ROUTER));
    }
}
