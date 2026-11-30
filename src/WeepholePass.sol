// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title WeepholePass
/// @notice Sells 30-day Pro passes for a USD price paid in ETH (08-contract-spec section 3).
///         Every payment is forwarded in the same call, so the contract holds no ETH.
contract WeepholePass is Ownable2Step, ReentrancyGuard {
    AggregatorV3Interface public immutable ethUsdFeed;
    address public immutable treasury;

    uint256 public constant PERIOD = 30 days;
    uint8 public constant MAX_PERIODS = 12;
    uint256 public constant MAX_STALENESS = 26 hours; // heartbeat 24 h plus margin
    uint256 public constant PRICE_MIN = 5e8; // $5, 8 decimals
    uint256 public constant PRICE_MAX = 50e8; // $50
    uint256 public constant PRICE_COOLDOWN = 7 days;

    uint256 public priceUsd8 = 15e8; // $15
    uint40 public priceChangedAt;
    mapping(address => uint64) public expiry;

    event PassBought(
        address indexed payer,
        address indexed beneficiary,
        uint8 periods,
        uint256 costWei,
        int256 ethUsd,
        uint64 newExpiry
    );
    event PriceChanged(uint256 oldPrice, uint256 newPrice);
    event Swept(uint256 amount);

    error ZeroAddress();
    error BadFeed();
    error BadPeriods();
    error BadPrice();
    error StalePrice();
    error SlippageExceeded();
    error InsufficientPayment();
    error TransferFailed();
    error PriceOutOfRange();
    error PriceStepTooLarge();
    error TooEarly();
    error RenounceDisabled();

    constructor(address initialOwner, address treasury_, address feed_) Ownable(initialOwner) {
        if (treasury_ == address(0) || feed_ == address(0)) revert ZeroAddress();
        if (AggregatorV3Interface(feed_).decimals() != 8) revert BadFeed();
        treasury = treasury_;
        ethUsdFeed = AggregatorV3Interface(feed_);
    }

    // ------------------------------------------------------------------ views

    function quote(uint8 periods) external view returns (uint256 costWei) {
        if (periods == 0 || periods > MAX_PERIODS) revert BadPeriods();
        (costWei,) = _cost(periods);
    }

    function isPro(address account) external view returns (bool) {
        return expiry[account] > block.timestamp;
    }

    // ------------------------------------------------------------------ buy

    function buy(address beneficiary, uint8 periods, uint256 maxWei) external payable nonReentrant {
        if (beneficiary == address(0)) revert ZeroAddress();
        if (periods == 0 || periods > MAX_PERIODS) revert BadPeriods();
        (uint256 costWei, int256 answer) = _cost(periods);
        if (costWei > maxWei) revert SlippageExceeded();
        if (msg.value < costWei) revert InsufficientPayment();

        uint256 current = expiry[beneficiary];
        uint256 start = current > block.timestamp ? current : block.timestamp;
        // casting to uint64 cannot truncate: start is a unix time and periods * PERIOD is at most 360 days
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 newExpiry = uint64(start + uint256(periods) * PERIOD);
        expiry[beneficiary] = newExpiry;
        emit PassBought(msg.sender, beneficiary, periods, costWei, answer, newExpiry);

        (bool ok,) = treasury.call{value: costWei}("");
        if (!ok) revert TransferFailed();
        uint256 refund = msg.value - costWei;
        if (refund != 0) {
            (bool refunded,) = msg.sender.call{value: refund}("");
            if (!refunded) revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------ admin

    function setPrice(uint256 newPriceUsd8) external onlyOwner {
        if (newPriceUsd8 < PRICE_MIN || newPriceUsd8 > PRICE_MAX) revert PriceOutOfRange();
        uint256 old = priceUsd8;
        if (newPriceUsd8 * 2 < old || newPriceUsd8 > old * 2) revert PriceStepTooLarge();
        if (block.timestamp < uint256(priceChangedAt) + PRICE_COOLDOWN) revert TooEarly();
        priceUsd8 = newPriceUsd8;
        // casting to uint40 cannot truncate: unix seconds fit in 40 bits until year 36812
        // forge-lint: disable-next-line(unsafe-typecast)
        priceChangedAt = uint40(block.timestamp);
        emit PriceChanged(old, newPriceUsd8);
    }

    /// @notice Sends any ETH balance (only possible by force-send) to the treasury.
/// @notice Ownership cannot be renounced: without an owner nobody could disable or rotate a leaked attester or
    /// change the price (A9 review; 08 section 4 lists the owner powers and renouncing is not one of them).
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

        function sweep() external nonReentrant {
        uint256 amount = address(this).balance;
        emit Swept(amount);
        if (amount != 0) {
            (bool ok,) = treasury.call{value: amount}("");
            if (!ok) revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------ internal

    /// @dev costWei = ceil(priceUsd8 * periods * 1e18 / answer); price and answer both 8 decimals.
    function _cost(uint8 periods) internal view returns (uint256 costWei, int256 answer) {
        uint256 updatedAt;
        // Only answer and updatedAt are used; round ids are not part of the freshness rule (I5).
        // forge-lint: disable-next-line(unused-return)
        (, answer,, updatedAt,) = ethUsdFeed.latestRoundData();
        if (answer <= 0 || updatedAt == 0 || updatedAt > block.timestamp) revert BadPrice();
        if (block.timestamp - updatedAt > MAX_STALENESS) revert StalePrice();
        uint256 numerator = priceUsd8 * uint256(periods) * 1e18;
        // casting to uint256 cannot truncate because answer > 0 was checked above
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 a = uint256(answer);
        costWei = (numerator + a - 1) / a;
    }
}
