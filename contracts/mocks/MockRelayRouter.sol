// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IRelayRouterV3} from "../interfaces/IRelayRouterV3.sol";

/// @dev Mimics RelayRouterV3.multicall so vault tests can simulate Pancake hops.
contract MockRelayRouter is IRelayRouterV3 {
    error CallFailed();

    receive() external payable {}

    function multicall(
        Call3Value[] calldata calls,
        address,
        address,
        bytes calldata
    ) external payable returns (Result[] memory returnData) {
        returnData = new Result[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory data) = calls[i].target.call{value: calls[i].value}(calls[i].callData);
            if (!ok && !calls[i].allowFailure) revert CallFailed();
            returnData[i] = Result(ok, data);
        }
    }

    /// @notice Target of a mock Call3Value: pull `amountIn` from `vault` (pre-approved to this router)
    ///         and pay `amountOut` of `tokenOut` back to the vault.
    function pullAndPay(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        address vault
    ) external {
        IERC20(tokenIn).transferFrom(vault, address(this), amountIn);
        IERC20(tokenOut).transfer(vault, amountOut);
    }
}
