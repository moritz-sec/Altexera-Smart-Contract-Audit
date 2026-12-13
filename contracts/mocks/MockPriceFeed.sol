// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @dev Chainlink-compatible BNB/USD feed. `updatedAt == 0` means "now" so time-warps stay fresh.
contract MockPriceFeed {
    uint8 public decimals = 8;
    int256 public answer = 600e8; // $600
    uint256 public updatedAt; // 0 => block.timestamp
    uint80 public roundId = 1;
    uint80 public answeredInRound = 1;

    function setPrice(int256 _answer) external {
        answer = _answer;
        updatedAt = 0;
    }

    function setDecimals(uint8 _decimals) external {
        decimals = _decimals;
    }

    function setRound(uint80 _roundId, int256 _answer, uint256, uint256 _updatedAt, uint80 _answeredInRound)
        external
    {
        roundId = _roundId;
        answer = _answer;
        updatedAt = _updatedAt;
        answeredInRound = _answeredInRound;
    }

    function latestRoundData()
        external
        view
        returns (uint80, int256, uint256, uint256, uint80)
    {
        uint256 t = updatedAt == 0 ? block.timestamp : updatedAt;
        return (roundId, answer, t, t, answeredInRound);
    }
}
