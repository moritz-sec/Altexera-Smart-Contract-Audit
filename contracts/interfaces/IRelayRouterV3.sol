// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Subset of Relay Protocol Router V3 (0xb92fe925dc43a0ecde6c8b1a2709c170ec4fff4f).
/// @dev The settlement bot constructs the Call3Value[] route off-chain (PancakeSwap hops + cleanup).
interface IRelayRouterV3 {
    struct Call3Value {
        address target;
        bool allowFailure;
        uint256 value;
        bytes callData;
    }

    struct Result {
        bool success;
        bytes returnData;
    }

    function multicall(
        Call3Value[] calldata calls,
        address refundTo,
        address nftRecipient,
        bytes calldata metadata
    ) external payable returns (Result[] memory returnData);
}
