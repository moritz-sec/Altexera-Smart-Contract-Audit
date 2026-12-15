// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Pass-through Aave/Venus mock. Holds the 80% working-capital sleeve.
contract MockYieldSource {
    mapping(address => mapping(address => uint256)) public supplied;

    function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
        IERC20(asset).transferFrom(msg.sender, address(this), amount);
        supplied[asset][onBehalfOf] += amount;
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        uint256 bal = IERC20(asset).balanceOf(address(this));
        if (amount > bal) amount = bal;
        uint256 credited = supplied[asset][msg.sender];
        if (amount > credited) amount = credited;
        supplied[asset][msg.sender] = credited - amount;
        IERC20(asset).transfer(to, amount);
        return amount;
    }

    /// @notice Principal plus interest the account has in this market.
    function suppliedBalance(address asset, address account) external view returns (uint256) {
        return supplied[asset][account];
    }

    /// @notice Test hook: model interest by crediting a position. The mock must already hold the tokens.
    function accrueInterest(address asset, address account, uint256 amount) external {
        supplied[asset][account] += amount;
    }
}
