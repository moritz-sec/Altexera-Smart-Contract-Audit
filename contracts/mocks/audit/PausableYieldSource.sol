// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Audit PoC (finding M-01). A yield source that can stop honouring withdrawals,
///      the way a lending market does when utilisation hits 100% or the pool is paused.
contract PausableYieldSource {
    mapping(address => mapping(address => uint256)) public supplied;
    bool public paused;

    function setPaused(bool p) external {
        paused = p;
    }

    function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
        IERC20(asset).transferFrom(msg.sender, address(this), amount);
        supplied[asset][onBehalfOf] += amount;
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        require(!paused, "paused");
        supplied[asset][msg.sender] -= amount;
        IERC20(asset).transfer(to, amount);
        return amount;
    }

    function suppliedBalance(address asset, address account) external view returns (uint256) {
        return supplied[asset][account];
    }
}
