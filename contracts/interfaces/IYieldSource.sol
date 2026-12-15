// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Minimal Aave V3 / Venus-style yield adapter used for the 80% working-capital sleeve.
/// @dev `supply` and `withdraw` match the Aave V3 Pool ABI. `suppliedBalance` is optional: an adapter
///      can expose it directly, and `harvest()` falls back to the aToken balance from
///      `IAaveV3Pool.getReserveData` when it is absent (the raw Aave Pool case).
interface IYieldSource {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;

    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    function suppliedBalance(address asset, address account) external view returns (uint256);
}
