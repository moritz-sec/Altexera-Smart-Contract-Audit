// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IVaultLike {
    function joinNetwork(address parent) external;
    function depositBNB(uint256 planId) external payable;
}

/// @dev Audit PoC (finding L-02). A depositor contract that refuses native BNB.
///      Before the fix, any keeper batch that included it in `processPayouts` reverted as a whole.
///      The vault now catches the per-user failure, emits `PayoutFailed`, and continues the batch.
contract RejectingDepositor {
    function joinAndDeposit(address vault, uint256 planId) external payable {
        IVaultLike(vault).joinNetwork(address(0));
        IVaultLike(vault).depositBNB{value: msg.value}(planId);
    }

    receive() external payable {
        revert("no BNB");
    }
}
