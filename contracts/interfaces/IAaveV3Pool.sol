// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice The slice of the Aave V3 Pool ABI the vault needs for accounting.
/// @dev `supply`/`withdraw` already match `IYieldSource`, but the pool has no
///      `suppliedBalance` view. The aToken address comes from `getReserveData`.
interface IAaveV3Pool {
    struct ReserveData {
        uint256 configuration;
        uint128 liquidityIndex;
        uint128 currentLiquidityRate;
        uint128 variableBorrowIndex;
        uint128 currentVariableBorrowRate;
        uint128 currentStableBorrowRate;
        uint40 lastUpdateTimestamp;
        uint16 id;
        address aTokenAddress;
        address stableDebtTokenAddress;
        address variableDebtTokenAddress;
        address interestRateStrategyAddress;
        uint128 accruedToTreasury;
        uint128 unbacked;
        uint128 isolationModeTotalDebt;
    }

    function getReserveData(address asset) external view returns (ReserveData memory);
}
