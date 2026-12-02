// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {WeepholeReview} from "../src/WeepholeReview.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {Rejector} from "./mocks/Actors.sol";

/// @notice Payer that tries to pay again (or sweep) when its refund arrives.
contract ReviewReenterer {
    WeepholeReview public review;
    uint8 public mode; // 1 = pay the same order, 2 = pay another order, 3 = sweep
    bool public reentered;
    bool public reentrySucceeded;

    constructor(WeepholeReview review_, uint8 mode_) {
        review = review_;
        mode = mode_;
    }

    function payFor(bytes32 orderId, uint8 packageId, uint256 maxWei) external payable {
        review.pay{value: msg.value}(orderId, packageId, maxWei);
    }

    receive() external payable {
        if (reentered) return;
        reentered = true;
        bool ok;
        if (mode == 1) {
            (ok,) = address(review).call{value: msg.value}(abi.encodeCall(WeepholeReview.pay, (keccak256("a"), 1, type(uint256).max)));
        } else if (mode == 2) {
            (ok,) = address(review).call{value: msg.value}(abi.encodeCall(WeepholeReview.pay, (keccak256("b"), 1, type(uint256).max)));
        } else {
            (ok,) = address(review).call(abi.encodeCall(WeepholeReview.sweep, ()));
        }
        reentrySucceeded = ok;
        if (!ok) revert("reentry refused");
    }
}

contract ForceSend {
    constructor(address to) payable {
        selfdestruct(payable(to));
    }
}

contract WeepholeReviewTest is Test {
    WeepholeReview review;
    MockFeed feed;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address buyer = makeAddr("buyer");

    int256 constant HYPE_USD = 34_25000000; // $34.25
    uint256[3] PRICES = [uint256(49e8), 149e8, 399e8];
    bytes32 constant ORDER = keccak256("weephole:review:00000000-0000-4000-8000-000000000001");

    function setUp() public {
        vm.warp(1_800_000_000);
        feed = new MockFeed(8, HYPE_USD);
        review = new WeepholeReview(owner, treasury, address(feed), PRICES);
        vm.deal(buyer, 1_000 ether);
    }

    function _ceil(uint256 price, uint256 answer) internal pure returns (uint256) {
        return (price * 1e18 + answer - 1) / answer;
    }

    // ---------------------------------------------------------------- constructor

    function test_constructor() public view {
        assertEq(review.treasury(), treasury);
        assertEq(address(review.usdFeed()), address(feed));
        assertEq(review.owner(), owner);
        assertEq(review.priceUsd8(1), 49e8);
        assertEq(review.priceUsd8(2), 149e8);
        assertEq(review.priceUsd8(3), 399e8);
        assertEq(review.priceChangedAt(1), 0);
    }

    function test_constructor_ZeroAddress() public {
        vm.expectRevert(WeepholeReview.ZeroAddress.selector);
        new WeepholeReview(owner, address(0), address(feed), PRICES);
        vm.expectRevert(WeepholeReview.ZeroAddress.selector);
        new WeepholeReview(owner, treasury, address(0), PRICES);
    }

    function test_constructor_BadFeed() public {
        MockFeed f18 = new MockFeed(18, 1);
        vm.expectRevert(WeepholeReview.BadFeed.selector);
        new WeepholeReview(owner, treasury, address(f18), PRICES);
    }

    function test_constructor_PriceOutOfRange() public {
        vm.expectRevert(WeepholeReview.PriceOutOfRange.selector);
        new WeepholeReview(owner, treasury, address(feed), [uint256(9e8), 149e8, 399e8]);
        vm.expectRevert(WeepholeReview.PriceOutOfRange.selector);
        new WeepholeReview(owner, treasury, address(feed), [uint256(49e8), 149e8, 5_001e8]);
    }

    function test_renounceOwnership_disabled() public {
        vm.prank(owner);
        vm.expectRevert(WeepholeReview.RenounceDisabled.selector);
        review.renounceOwnership();
        assertEq(review.owner(), owner);
    }

    // ---------------------------------------------------------------- views

    function test_quote_matchesFormula() public view {
        for (uint8 p = 1; p <= 3; p++) {
            assertEq(review.quote(p), _ceil(PRICES[p - 1], uint256(HYPE_USD)));
        }
        // $49 at $34.25 is about 1.43 HYPE
        assertGt(review.quote(1), 1.43 ether);
        assertLt(review.quote(1), 1.44 ether);
    }

    function test_badPackage_everywhere() public {
        vm.expectRevert(WeepholeReview.BadPackage.selector);
        review.quote(0);
        vm.expectRevert(WeepholeReview.BadPackage.selector);
        review.quote(4);
        vm.expectRevert(WeepholeReview.BadPackage.selector);
        review.priceUsd8(0);
        vm.expectRevert(WeepholeReview.BadPackage.selector);
        review.priceChangedAt(4);
        vm.prank(buyer);
        vm.expectRevert(WeepholeReview.BadPackage.selector);
        review.pay{value: 1 ether}(ORDER, 4, type(uint256).max);
        vm.prank(owner);
        vm.expectRevert(WeepholeReview.BadPackage.selector);
        review.setPrice(0, 49e8);
    }

    function test_quote_feedRules() public {
        feed.set(HYPE_USD, 0);
        vm.expectRevert(WeepholeReview.BadPrice.selector);
        review.quote(1);
        feed.set(0, block.timestamp);
        vm.expectRevert(WeepholeReview.BadPrice.selector);
        review.quote(1);
        feed.set(-1, block.timestamp);
        vm.expectRevert(WeepholeReview.BadPrice.selector);
        review.quote(1);
        feed.set(HYPE_USD, block.timestamp + 1);
        vm.expectRevert(WeepholeReview.BadPrice.selector);
        review.quote(1);
        feed.setMissing(true);
        vm.expectRevert(WeepholeReview.BadPrice.selector);
        review.quote(1);
        feed.set(HYPE_USD, block.timestamp - 26 hours - 1);
        vm.expectRevert(WeepholeReview.StalePrice.selector);
        review.quote(1);
        feed.set(HYPE_USD, block.timestamp - 26 hours);
        assertEq(review.quote(1), _ceil(49e8, uint256(HYPE_USD)));
    }

    // ---------------------------------------------------------------- pay

    function test_pay_recordsAndForwards() public {
        uint256 cost = review.quote(2);
        uint256 before = buyer.balance;
        vm.expectEmit(true, true, true, true, address(review));
        emit WeepholeReview.ReviewPaid(ORDER, buyer, 2, cost, 149e8, HYPE_USD);
        vm.prank(buyer);
        review.pay{value: cost + 1 ether}(ORDER, 2, cost);

        WeepholeReview.Payment memory p = review.paymentOf(ORDER);
        assertEq(p.payer, buyer);
        assertEq(p.packageId, 2);
        assertEq(p.paidAt, block.timestamp);
        assertEq(p.costWei, cost);
        assertEq(p.priceUsd8, 149e8);
        assertEq(treasury.balance, cost);
        assertEq(buyer.balance, before - cost, "the extra is refunded");
        assertEq(address(review).balance, 0);
    }

    function test_pay_unpaidOrderReadsZero() public view {
        WeepholeReview.Payment memory p = review.paymentOf(ORDER);
        assertEq(p.payer, address(0));
        assertEq(p.packageId, 0);
    }

    function test_pay_AlreadyPaid() public {
        uint256 cost = review.quote(1);
        vm.prank(buyer);
        review.pay{value: cost}(ORDER, 1, cost);
        address other = makeAddr("other");
        vm.deal(other, 100 ether);
        uint256 cost3 = review.quote(3);
        vm.prank(other);
        vm.expectRevert(WeepholeReview.AlreadyPaid.selector);
        review.pay{value: cost3}(ORDER, 3, cost3);
        assertEq(review.paymentOf(ORDER).payer, buyer);
        assertEq(review.paymentOf(ORDER).packageId, 1);
    }

    function test_pay_ZeroOrder() public {
        vm.prank(buyer);
        vm.expectRevert(WeepholeReview.ZeroOrder.selector);
        review.pay{value: 10 ether}(bytes32(0), 1, type(uint256).max);
    }

    function test_pay_Slippage_and_Insufficient() public {
        uint256 cost = review.quote(1);
        vm.prank(buyer);
        vm.expectRevert(WeepholeReview.SlippageExceeded.selector);
        review.pay{value: cost}(ORDER, 1, cost - 1);
        vm.prank(buyer);
        vm.expectRevert(WeepholeReview.InsufficientPayment.selector);
        review.pay{value: cost - 1}(ORDER, 1, cost);
        assertEq(review.paymentOf(ORDER).payer, address(0));
    }

    function test_pay_stalePriceRefused() public {
        feed.set(HYPE_USD, block.timestamp - 27 hours);
        vm.prank(buyer);
        vm.expectRevert(WeepholeReview.StalePrice.selector);
        review.pay{value: 10 ether}(ORDER, 1, type(uint256).max);
    }

    function test_pay_treasuryRejects() public {
        Rejector r = new Rejector();
        WeepholeReview a = new WeepholeReview(owner, address(r), address(feed), PRICES);
        uint256 cost = a.quote(1);
        vm.prank(buyer);
        vm.expectRevert(WeepholeReview.TransferFailed.selector);
        a.pay{value: cost}(ORDER, 1, cost);
        assertEq(a.paymentOf(ORDER).payer, address(0), "nothing recorded when the money does not move");
    }

    function test_pay_refundRejected() public {
        Rejector r = new Rejector();
        vm.deal(address(r), 10 ether);
        uint256 cost = review.quote(1);
        vm.prank(address(r));
        vm.expectRevert(WeepholeReview.TransferFailed.selector);
        review.pay{value: cost + 1}(ORDER, 1, cost);
        // the exact amount needs no refund and goes through
        vm.prank(address(r));
        review.pay{value: cost}(ORDER, 1, cost);
        assertEq(review.paymentOf(ORDER).payer, address(r));
    }

    function test_pay_reentryRefused() public {
        for (uint8 mode = 1; mode <= 3; mode++) {
            ReviewReenterer r = new ReviewReenterer(review, mode);
            vm.deal(address(r), 0);
            bytes32 order = keccak256(abi.encode("mode", mode));
            uint256 cost = review.quote(1);
            vm.deal(buyer, 100 ether);
            vm.prank(buyer);
            vm.expectRevert(WeepholeReview.TransferFailed.selector);
            r.payFor{value: cost * 2}(order, 1, cost);
            assertEq(review.paymentOf(order).payer, address(0));
        }
    }

    function testFuzz_pay_conservesAndCeils(uint256 price8, int256 answer, uint256 extra, uint8 pkg) public {
        pkg = uint8(bound(pkg, 1, 3));
        answer = int256(bound(uint256(answer), 1e6, 1e14)); // $0.01 .. $1,000,000
        extra = bound(extra, 0, 5 ether);
        price8 = bound(price8, 10e8, 5_000e8);
        WeepholeReview a = new WeepholeReview(owner, treasury, address(feed), [price8, price8, price8]);
        feed.set(answer, block.timestamp);
        uint256 cost = a.quote(pkg);
        // ceil: cost * answer covers the price, one wei less does not
        assertGe(cost * uint256(answer), price8 * 1e18);
        assertLt((cost - 1) * uint256(answer), price8 * 1e18);
        vm.assume(cost + extra <= 1_000_000 ether);
        vm.deal(buyer, cost + extra);
        uint256 t0 = treasury.balance;
        vm.prank(buyer);
        a.pay{value: cost + extra}(ORDER, pkg, cost);
        assertEq(treasury.balance - t0, cost);
        assertEq(buyer.balance, extra);
        assertEq(address(a).balance, 0);
    }

    // ---------------------------------------------------------------- admin

    function test_setPrice_rules() public {
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, buyer));
        review.setPrice(1, 59e8);

        vm.startPrank(owner);
        vm.expectRevert(WeepholeReview.PriceOutOfRange.selector);
        review.setPrice(1, 9e8);
        vm.expectRevert(WeepholeReview.PriceOutOfRange.selector);
        review.setPrice(3, 5_001e8);
        vm.expectRevert(WeepholeReview.PriceStepTooLarge.selector);
        review.setPrice(1, 99e8); // more than double 49
        vm.expectRevert(WeepholeReview.PriceStepTooLarge.selector);
        review.setPrice(3, 199e8); // less than half of 399

        vm.expectEmit(true, false, false, true, address(review));
        emit WeepholeReview.PriceChanged(1, 49e8, 59e8);
        review.setPrice(1, 59e8);
        assertEq(review.priceUsd8(1), 59e8);
        assertEq(review.priceChangedAt(1), block.timestamp);

        vm.expectRevert(WeepholeReview.TooEarly.selector);
        review.setPrice(1, 69e8);
        // each package has its own cooldown
        review.setPrice(2, 199e8);
        vm.warp(block.timestamp + 7 days);
        review.setPrice(1, 69e8);
        vm.stopPrank();
        feed.set(HYPE_USD, block.timestamp);
        assertEq(review.quote(1), _ceil(69e8, uint256(HYPE_USD)));
    }

    function test_sweep_forcedBalance() public {
        new ForceSend{value: 2 ether}(address(review));
        assertEq(address(review).balance, 2 ether);
        vm.prank(makeAddr("anyone"));
        review.sweep();
        assertEq(address(review).balance, 0);
        assertEq(treasury.balance, 2 ether);
    }

    /// The owner's whole surface is setPrice, the two-step transfer and the disabled renounce: no treasury, feed or
    /// payment setter (read from the build artifact).
    function test_abi_hasNoOtherAdminSurface() public view {
        string[] memory names = vm.parseJsonKeys(vm.readFile("out/WeepholeReview.sol/WeepholeReview.json"), ".methodIdentifiers");
        string[19] memory expected = [
            "MAX_STALENESS()", "PACKAGES()", "PRICE_COOLDOWN()", "PRICE_MAX()", "PRICE_MIN()", "acceptOwnership()",
            "owner()", "pay(bytes32,uint8,uint256)", "paymentOf(bytes32)", "pendingOwner()", "priceChangedAt(uint8)",
            "priceUsd8(uint8)", "quote(uint8)", "renounceOwnership()", "setPrice(uint8,uint256)", "sweep()",
            "transferOwnership(address)", "treasury()", "usdFeed()"
        ];
        assertEq(names.length, expected.length, "function count");
        for (uint256 i = 0; i < expected.length; i++) {
            bool found;
            for (uint256 j = 0; j < names.length; j++) {
                if (keccak256(bytes(names[j])) == keccak256(bytes(expected[i]))) found = true;
            }
            assertTrue(found, expected[i]);
        }
    }

    function test_ownership_twoStep() public {
        address next = makeAddr("next");
        vm.prank(owner);
        review.transferOwnership(next);
        assertEq(review.owner(), owner);
        vm.prank(next);
        review.acceptOwnership();
        assertEq(review.owner(), next);
    }
}
