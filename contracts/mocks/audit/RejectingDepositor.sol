// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IVaultLike {
    function joinNetwork(address parent) external;
    function depositBNB(uint256 planId) external payable;
}

/// @dev Audit PoC (finding L-02). A depositor contract that refuses native BNB.
///      Any keeper batch that includes it in `processPayouts` reverts as a whole.
contract RejectingDepositor {
    function joinAndDeposit(address vault, uint256 planId) external payable {
        IVaultLike(vault).joinNetwork(address(0));
        IVaultLike(vault).depositBNB{value: msg.value}(planId);
    }

    receive() external payable {
        revert("no BNB");
    }
}
