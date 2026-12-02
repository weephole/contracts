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

/// @title WeepholeReview
/// @notice Sells the automated review packages for a USD price paid in the chain's native coin (owner, 2026-12-02:
///         Token, Project and Protocol Review, paid in HYPE on Elysium beside the Pro pass; named Review, never audit, by
///         the owner's choice the same day under copy rule A-9). The API creates an order and
///         its id; the buyer pays that id here once, and the API reads `paymentOf(orderId)` to start the review. Every
///         payment is forwarded to the treasury in the same call, so the contract holds no native coin.
/// @dev Owner powers are the same capped set as WeepholePass: a package price moves within [$10, $5,000], at most
///      double or half per step, once per package every 7 days; ownership cannot be renounced. Nothing else.
contract WeepholeReview is Ownable2Step, ReentrancyGuard {
    struct Payment {
        address payer;
        uint8 packageId;
        uint40 paidAt;
        uint256 costWei;
        uint256 priceUsd8;
    }

    AggregatorV3Interface public immutable usdFeed;
    address public immutable treasury;

    uint8 public constant PACKAGES = 3; // 1 Token, 2 Project, 3 Protocol
    uint256 public constant MAX_STALENESS = 26 hours; // feed heartbeat 24 h plus margin, as the pass
    uint256 public constant PRICE_MIN = 10e8; // $10, 8 decimals
    uint256 public constant PRICE_MAX = 5_000e8; // $5,000
    uint256 public constant PRICE_COOLDOWN = 7 days;

    /// @dev Index 0 is unused so a package id reads as its own index.
    uint256[4] private _priceUsd8;
    uint40[4] private _priceChangedAt;
    mapping(bytes32 orderId => Payment) private _payments;

    event ReviewPaid(
        bytes32 indexed orderId,
        address indexed payer,
        uint8 indexed packageId,
        uint256 costWei,
        uint256 priceUsd8,
        int256 usdPrice
    );
    event PriceChanged(uint8 indexed packageId, uint256 oldPrice, uint256 newPrice);
    event Swept(uint256 amount);

    error ZeroAddress();
    error ZeroOrder();
    error BadFeed();
    error BadPackage();
    error BadPrice();
    error StalePrice();
    error AlreadyPaid();
    error SlippageExceeded();
    error InsufficientPayment();
    error TransferFailed();
    error PriceOutOfRange();
    error PriceStepTooLarge();
    error TooEarly();
    error RenounceDisabled();

    constructor(address initialOwner, address treasury_, address feed_, uint256[3] memory pricesUsd8)
        Ownable(initialOwner)
    {
        if (treasury_ == address(0) || feed_ == address(0)) revert ZeroAddress();
        if (AggregatorV3Interface(feed_).decimals() != 8) revert BadFeed();
        treasury = treasury_;
        usdFeed = AggregatorV3Interface(feed_);
        for (uint8 i = 0; i < PACKAGES; i++) {
            uint256 p = pricesUsd8[i];
            if (p < PRICE_MIN || p > PRICE_MAX) revert PriceOutOfRange();
            _priceUsd8[i + 1] = p;
        }
    }

    // ------------------------------------------------------------------ views

    function priceUsd8(uint8 packageId) external view returns (uint256) {
        _checkPackage(packageId);
        return _priceUsd8[packageId];
    }

    function priceChangedAt(uint8 packageId) external view returns (uint40) {
        _checkPackage(packageId);
        return _priceChangedAt[packageId];
    }

    function quote(uint8 packageId) external view returns (uint256 costWei) {
        _checkPackage(packageId);
        (costWei,) = _cost(packageId);
    }

    /// @notice The payment of an order; `payer` is zero while it is unpaid.
    function paymentOf(bytes32 orderId) external view returns (Payment memory) {
        return _payments[orderId];
    }

    // ------------------------------------------------------------------ pay

    /// @param orderId the id the API gave the order (keccak256 of "weephole:review:" and the order uuid)
    /// @param maxWei the most the buyer accepts to pay; the feed may move between the quote and inclusion
    function pay(bytes32 orderId, uint8 packageId, uint256 maxWei) external payable nonReentrant {
        if (orderId == bytes32(0)) revert ZeroOrder();
        _checkPackage(packageId);
        if (_payments[orderId].payer != address(0)) revert AlreadyPaid();
        (uint256 costWei, int256 answer) = _cost(packageId);
        if (costWei > maxWei) revert SlippageExceeded();
        if (msg.value < costWei) revert InsufficientPayment();

        uint256 price = _priceUsd8[packageId];
        _payments[orderId] = Payment({
            payer: msg.sender,
            packageId: packageId,
            // casting to uint40 cannot truncate: unix seconds fit in 40 bits until year 36812
            // forge-lint: disable-next-line(unsafe-typecast)
            paidAt: uint40(block.timestamp),
            costWei: costWei,
            priceUsd8: price
        });
        emit ReviewPaid(orderId, msg.sender, packageId, costWei, price, answer);

        (bool ok,) = treasury.call{value: costWei}("");
        if (!ok) revert TransferFailed();
        uint256 refund = msg.value - costWei;
        if (refund != 0) {
            (bool refunded,) = msg.sender.call{value: refund}("");
            if (!refunded) revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------ admin

    function setPrice(uint8 packageId, uint256 newPriceUsd8) external onlyOwner {
        _checkPackage(packageId);
        if (newPriceUsd8 < PRICE_MIN || newPriceUsd8 > PRICE_MAX) revert PriceOutOfRange();
        uint256 old = _priceUsd8[packageId];
        if (newPriceUsd8 * 2 < old || newPriceUsd8 > old * 2) revert PriceStepTooLarge();
        if (block.timestamp < uint256(_priceChangedAt[packageId]) + PRICE_COOLDOWN) revert TooEarly();
        _priceUsd8[packageId] = newPriceUsd8;
        // casting to uint40 cannot truncate: unix seconds fit in 40 bits until year 36812
        // forge-lint: disable-next-line(unsafe-typecast)
        _priceChangedAt[packageId] = uint40(block.timestamp);
        emit PriceChanged(packageId, old, newPriceUsd8);
    }

    /// @notice Ownership cannot be renounced: without an owner no package price could move with the market.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /// @notice Sends any native balance (only possible by force-send) to the treasury.
    function sweep() external nonReentrant {
        uint256 amount = address(this).balance;
        emit Swept(amount);
        if (amount != 0) {
            (bool ok,) = treasury.call{value: amount}("");
            if (!ok) revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------ internal

    function _checkPackage(uint8 packageId) internal pure {
        if (packageId == 0 || packageId > PACKAGES) revert BadPackage();
    }

    /// @dev costWei = ceil(priceUsd8 * 1e18 / answer); price and answer both 8 decimals.
    function _cost(uint8 packageId) internal view returns (uint256 costWei, int256 answer) {
        uint256 updatedAt;
        // Only answer and updatedAt are used; round ids are not part of the freshness rule (as the pass).
        // forge-lint: disable-next-line(unused-return)
        (, answer,, updatedAt,) = usdFeed.latestRoundData();
        if (answer <= 0 || updatedAt == 0 || updatedAt > block.timestamp) revert BadPrice();
        if (block.timestamp - updatedAt > MAX_STALENESS) revert StalePrice();
        uint256 numerator = _priceUsd8[packageId] * 1e18;
        // casting to uint256 cannot truncate because answer > 0 was checked above
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 a = uint256(answer);
        costWei = (numerator + a - 1) / a;
    }
}
