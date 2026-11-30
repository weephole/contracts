// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Settable ETH/USD feed. `missing` mimics a Chainlink proxy whose round is absent: all zeros, no revert.
contract MockFeed {
    uint8 public decimals;
    int256 public answer;
    uint256 public updatedAt;
    bool public missing;
    uint80 public roundId = 1;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        answer = answer_;
        updatedAt = block.timestamp;
    }

    function set(int256 answer_, uint256 updatedAt_) external {
        answer = answer_;
        updatedAt = updatedAt_;
        missing = false;
        roundId++;
    }

    function setMissing(bool m) external {
        missing = m;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        if (missing) return (0, 0, 0, 0, 0);
        return (roundId, answer, updatedAt, updatedAt, roundId);
    }
}
