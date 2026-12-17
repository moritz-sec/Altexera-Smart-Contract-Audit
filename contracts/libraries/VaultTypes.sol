// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice External addresses. The vault passes its immutables; the engine cannot replace them.
struct Env {
    address usdt;
    address wbnb;
    address yieldSource;
    address priceFeed;
    address relay;
}

struct Plan {
    uint128 minAmount;
    uint128 maxAmount;
    uint32 duration;
    uint16 dailyMinBps;
    uint16 dailyMaxBps;
    bool isBnb;
}

struct Stake {
    uint128 amount;
    uint128 startTime;
    uint128 principalPaid;
    uint128 lockedYield;
    uint128 stakeUnfunded;
    uint16 paidSlots;
    uint16 slotCount;
    uint8 planId;
    bool active;
    uint32 bonusId;
}

struct ReferralNode {
    address parent;
    bool registered;
}

struct EscrowInfo {
    uint64 unlockTime;
    bool isBnb;
}

struct Credit {
    address referrer;
    uint128 amount;
    uint8 status;
}

/// @notice All accounting lives in the vault. The engine only borrows this layout via delegatecall.
struct Ledger {
    mapping(uint256 => Plan) plans;
    mapping(address => Stake[]) stakes;
    mapping(address => ReferralNode) nodes;
    mapping(address => uint256) activeStakeUsdt;
    mapping(address => uint256) activeStakeBnb;
    mapping(address => bool) isWhitelistedBot;
    mapping(address => bool) restrictedJurisdictions;
    mapping(address => uint256) pendingYieldUsdt;
    mapping(address => uint256) pendingYieldBnb;
    mapping(address => uint256) unfundedYieldUsdt;
    mapping(address => uint256) unfundedYieldBnb;
    mapping(address => uint256) pendingBonusesUsdt;
    mapping(address => uint256) pendingBonusesBnb;
    mapping(address => mapping(uint256 => uint256)) escrowedBonusesUsdt;
    mapping(address => mapping(uint256 => uint256)) escrowedBonusesBnb;
    uint256 protocolRevenuePoolUsdt;
    uint256 protocolRevenuePoolBnb;
    uint256 reserveFundUsdt;
    uint256 reserveFundBnb;
    uint256 liquidBufferUsdt;
    uint256 liquidBufferBnb;
    uint256 principalInYieldUsdt;
    uint256 principalInYieldBnb;
    uint256 totalPendingYieldUsdt;
    uint256 totalPendingYieldBnb;
    uint256 totalPendingBonusesUsdt;
    uint256 totalPendingBonusesBnb;
    uint256 totalUnfundedYieldUsdt;
    uint256 totalUnfundedYieldBnb;
    uint256 totalUsdtPrincipal;
    uint256 totalUsdtStaking;
    uint256 totalBnbPrincipal;
    uint256 totalBnbStaking;
    uint256 usdtEarning;
    uint256 bnbEarning;
    uint256 usdtMinLoad;
    uint256 bnbMinLoad;
    mapping(uint256 => uint256) activeAmountByPlan;
    uint256 totalLockedYieldUsdt;
    uint256 totalLockedYieldBnb;
    mapping(address => uint256) pendingPrincipalBnb;
    uint256 totalPendingPrincipalBnb;
    /// @notice Principal the vault could not pull from the yield source. Claimable when liquidity returns.
    mapping(address => uint256) pendingPrincipalDebt;
    mapping(address => uint256) pendingPrincipalDebtBnb;
    uint256 totalPendingPrincipalDebt;
    uint256 totalPendingPrincipalDebtBnb;
    mapping(uint256 => uint256) reservedExtraPot;
    uint256 reservedExtraUsdt;
    uint256 reservedExtraBnb;
    mapping(uint256 => bool) tokenDayReady;
    mapping(uint256 => uint16) dailyRateBps;
    mapping(address => bool) forceBnbPayout;
    mapping(address => bool) hasDeposited;
    mapping(address => uint256) structuralTurnover;
    /// @notice USD value counted into each upline's turnover for one stake, so an early exit can reverse it.
    mapping(uint32 => uint256) stakeTurnoverUsd;
    uint256 nextBonusStakeId;
    mapping(uint256 => EscrowInfo) escrowInfo;
    mapping(uint256 => Credit[]) credits;
    mapping(address => uint256[]) referrerStakeIds;
    /// @notice Next index in `referrerStakeIds` for escrow vesting. Wraps after the last credit.
    mapping(address => uint256) lastVestedIndex;
    /// @notice Next index in `referrerStakeIds` for marking a paid bonus batch.
    mapping(address => uint256) lastPaidIndex;
    /// @notice Next stake index for the bounded accrual scan. Wraps after the last stake.
    mapping(address => uint256) lastProcessedIndex;
    /// @notice Next stake index for the bounded unfunded-yield scan, per asset rail.
    mapping(address => mapping(bool => uint256)) lastCoveredIndex;
    /// @notice Next stake index for the bounded matured-stake scan. Wraps after the last stake.
    mapping(address => uint256) lastClosedIndex;
    /// @notice UTC day of the last public `accrueYield` call. Blocks repeated calls in one day.
    mapping(address => uint256) lastAccruedDay;
}
