// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Test yield source with a per-call withdrawal ceiling and a pause switch. It models a market
///      that can return less than requested (partial fill) or nothing at all, without reverting, so the
///      vault's partial-settlement paths can be exercised. Not deployed by `scripts/deploy.js`.
contract LimitedYieldSource {
    mapping(address => mapping(address => uint256)) public supplied;
    uint256 public withdrawCap = type(uint256).max;
    bool public paused;

    function setWithdrawCap(uint256 cap) external {
        withdrawCap = cap;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
        IERC20(asset).transferFrom(msg.sender, address(this), amount);
        supplied[asset][onBehalfOf] += amount;
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        if (paused) return 0;
        uint256 bal = IERC20(asset).balanceOf(address(this));
        if (amount > bal) amount = bal;
        if (amount > withdrawCap) amount = withdrawCap;
        uint256 credited = supplied[asset][msg.sender];
        if (amount > credited) amount = credited;
        supplied[asset][msg.sender] = credited - amount;
        IERC20(asset).transfer(to, amount);
        return amount;
    }

    function suppliedBalance(address asset, address account) external view returns (uint256) {
        return supplied[asset][account];
    }
}
