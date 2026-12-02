// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {WeepholeReview} from "../../src/WeepholeReview.sol";
import {MockFeed} from "../mocks/MockFeed.sol";

/// @notice Random buyers pay random orders at random prices; the owner moves prices.
contract ReviewHandler is Test {
    WeepholeReview public review;
    MockFeed public feed;
    address public owner;
    uint256 public paidTotal; // sum of costWei recorded
    uint256 public paidCount;
    bytes32[] public orders;

    constructor(WeepholeReview review_, MockFeed feed_, address owner_) {
        review = review_;
        feed = feed_;
        owner = owner_;
    }

    function pay(uint256 orderSeed, uint8 pkg, uint256 extra, uint256 buyerSeed) external {
        pkg = uint8(bound(pkg, 1, 3));
        extra = bound(extra, 0, 3 ether);
        bytes32 order = keccak256(abi.encode(bound(orderSeed, 1, 40)));
        address buyer = address(uint160(bound(buyerSeed, 1000, 1010)));
        uint256 cost = review.quote(pkg);
        vm.deal(buyer, cost + extra);
        vm.prank(buyer);
        try review.pay{value: cost + extra}(order, pkg, cost) {
            paidTotal += cost;
            paidCount++;
            orders.push(order);
        } catch {}
    }

    function movePrice(int256 answer) external {
        answer = int256(bound(uint256(answer), 1e7, 1e12));
        feed.set(answer, block.timestamp);
    }

    function setPrice(uint8 pkg, uint256 price) external {
        pkg = uint8(bound(pkg, 1, 3));
        price = bound(price, 10e8, 5_000e8);
        vm.warp(block.timestamp + 7 days);
        feed.set(feed.answer(), block.timestamp);
        vm.prank(owner);
        try review.setPrice(pkg, price) {} catch {}
    }

    function ordersLength() external view returns (uint256) {
        return orders.length;
    }
}

contract ReviewInvariantTest is Test {
    WeepholeReview review;
    MockFeed feed;
    ReviewHandler handler;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");

    function setUp() public {
        vm.warp(1_800_000_000);
        feed = new MockFeed(8, 34_25000000);
        review = new WeepholeReview(owner, treasury, address(feed), [uint256(49e8), 149e8, 399e8]);
        handler = new ReviewHandler(review, feed, owner);
        targetContract(address(handler));
    }

    /// The contract never keeps money: every cost reached the treasury, every extra went back.
    function invariant_holdsNothing() public view {
        assertEq(address(review).balance, 0);
        assertEq(treasury.balance, handler.paidTotal());
    }

    /// An order is paid once: each recorded order has a payer and a package, and no order was recorded twice.
    function invariant_eachOrderPaidOnce() public view {
        uint256 n = handler.ordersLength();
        for (uint256 i = 0; i < n; i++) {
            WeepholeReview.Payment memory p = review.paymentOf(handler.orders(i));
            assertTrue(p.payer != address(0));
            assertTrue(p.packageId >= 1 && p.packageId <= 3);
            for (uint256 j = i + 1; j < n; j++) assertTrue(handler.orders(i) != handler.orders(j));
        }
    }

    /// Prices stay inside the capped range.
    function invariant_pricesInRange() public view {
        for (uint8 p = 1; p <= 3; p++) {
            uint256 v = review.priceUsd8(p);
            assertGe(v, review.PRICE_MIN());
            assertLe(v, review.PRICE_MAX());
        }
    }
}
