// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title WeepholeFeed
/// @notice A USD price for the chain's native coin, in the Chainlink AggregatorV3 shape the Pro pass reads, kept by one
///         keeper key. Built for Elysium (99901), where no push oracle serves HYPE/USD yet: the keeper copies the
///         HyperCore oracle price of HYPE, read on HyperEVM, into it. The pass refuses an answer older than 26 hours,
///         so a keeper that stops only stops new passes; it can never move funds.
///         Until the first push every read is all zeros, which the pass refuses (BadPrice).
contract WeepholeFeed is Ownable2Step {
    uint8 public constant decimals = 8;
    uint256 public constant version = 1;
    string public description;
    address public keeper;

    uint80 private _roundId;
    int256 private _answer;
    uint256 private _updatedAt;

    event KeeperSet(address indexed keeper);
    event AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt);

    error ZeroAddress();
    error NotKeeper();
    error BadAnswer();
    error RenounceDisabled();

    constructor(address initialOwner, address keeper_, string memory description_) Ownable(initialOwner) {
        if (keeper_ == address(0)) revert ZeroAddress();
        keeper = keeper_;
        description = description_;
        emit KeeperSet(keeper_);
    }

    /// @notice The keeper writes a new answer (8 decimals); it is dated with this block.
    function push(int256 answer_) external {
        if (msg.sender != keeper) revert NotKeeper();
        if (answer_ <= 0) revert BadAnswer();
        uint80 round = _roundId + 1;
        _roundId = round;
        _answer = answer_;
        _updatedAt = block.timestamp;
        emit AnswerUpdated(answer_, round, block.timestamp);
    }

    /// @notice The owner replaces a lost or retired keeper key.
    function setKeeper(address keeper_) external onlyOwner {
        if (keeper_ == address(0)) revert ZeroAddress();
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (_roundId, _answer, _updatedAt, _updatedAt, _roundId);
    }

    /// @dev Without an owner no keeper could ever be replaced.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }
}
