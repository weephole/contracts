// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {WeepholePass} from "../src/WeepholePass.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {Rejector, Reenterer} from "./mocks/Actors.sol";

contract WeepholePassTest is Test {
    WeepholePass pass;
    MockFeed feed;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address buyer = makeAddr("buyer");
    address friend = makeAddr("friend");

    int256 constant ETH_USD = 1_666_70000000; // $1,666.70, the 2026-11-25 read

    function setUp() public {
        vm.warp(1_800_000_000);
        feed = new MockFeed(8, ETH_USD);
        pass = new WeepholePass(owner, treasury, address(feed));
        vm.deal(buyer, 100 ether);
    }

    function _ceilCost(uint256 price, uint256 periods, uint256 answer) internal pure returns (uint256) {
        uint256 num = price * periods * 1e18;
        return (num + answer - 1) / answer;
    }

    // ---------------------------------------------------------------- constructor

    function test_renounceOwnership_disabled() public {
        vm.prank(owner);
        vm.expectRevert(WeepholePass.RenounceDisabled.selector);
        pass.renounceOwnership();
        assertEq(pass.owner(), owner);
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(WeepholePass.RenounceDisabled.selector);
        pass.renounceOwnership();
    }

    function test_constructor() public view {
        assertEq(pass.treasury(), treasury);
        assertEq(address(pass.ethUsdFeed()), address(feed));
        assertEq(pass.owner(), owner);
        assertEq(pass.priceUsd8(), 15e8);
    }

    function test_constructor_ZeroAddress() public {
        vm.expectRevert(WeepholePass.ZeroAddress.selector);
        new WeepholePass(owner, address(0), address(feed));
        vm.expectRevert(WeepholePass.ZeroAddress.selector);
        new WeepholePass(owner, treasury, address(0));
    }

    function test_constructor_BadFeed() public {
        MockFeed f18 = new MockFeed(18, 1);
        vm.expectRevert(WeepholePass.BadFeed.selector);
        new WeepholePass(owner, treasury, address(f18));
    }

    // ---------------------------------------------------------------- quote

    function test_quote_matchesFormula() public view {
        uint256 q = pass.quote(1);
        assertEq(q, _ceilCost(15e8, 1, uint256(ETH_USD)));
        // about 0.009 ETH at $1,666.70
        assertGt(q, 0.0089 ether);
        assertLt(q, 0.0091 ether);
        assertEq(pass.quote(12), _ceilCost(15e8, 12, uint256(ETH_USD)));
    }

    function test_quote_BadPeriods() public {
        vm.expectRevert(WeepholePass.BadPeriods.selector);
        pass.quote(0);
        vm.expectRevert(WeepholePass.BadPeriods.selector);
        pass.quote(13);
    }

    // ---------------------------------------------------------------- buy: named errors

    function test_buy_ZeroAddress() public {
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.ZeroAddress.selector);
        pass.buy{value: 1 ether}(address(0), 1, 1 ether);
    }

    function test_buy_BadPeriods() public {
        vm.startPrank(buyer);
        vm.expectRevert(WeepholePass.BadPeriods.selector);
        pass.buy{value: 1 ether}(buyer, 0, 1 ether);
        vm.expectRevert(WeepholePass.BadPeriods.selector);
        pass.buy{value: 1 ether}(buyer, 13, 1 ether);
        vm.stopPrank();
    }

    /// P-6: answer <= 0, updatedAt == 0, missing round (all zeros), older than 26 h.
    function test_buy_BadPrice_zeroAnswer() public {
        feed.set(0, block.timestamp);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.BadPrice.selector);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
    }

    function test_buy_BadPrice_negativeAnswer() public {
        feed.set(-1, block.timestamp);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.BadPrice.selector);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
    }

    function test_buy_BadPrice_updatedAtZero() public {
        feed.set(ETH_USD, 0);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.BadPrice.selector);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
    }

    function test_buy_BadPrice_missingRoundReturnsZeros() public {
        feed.setMissing(true);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.BadPrice.selector);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
        vm.expectRevert(WeepholePass.BadPrice.selector);
        pass.quote(1);
    }

    function test_buy_BadPrice_updatedInFuture() public {
        feed.set(ETH_USD, block.timestamp + 1);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.BadPrice.selector);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
    }

    function test_buy_StalePrice() public {
        feed.set(ETH_USD, block.timestamp - 26 hours - 1);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.StalePrice.selector);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
    }

    function test_buy_freshAtExactly26h() public {
        feed.set(ETH_USD, block.timestamp - 26 hours);
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
        assertTrue(pass.isPro(buyer));
    }

    function test_buy_SlippageExceeded() public {
        uint256 q = pass.quote(1);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.SlippageExceeded.selector);
        pass.buy{value: 1 ether}(buyer, 1, q - 1);
    }

    function test_buy_InsufficientPayment() public {
        uint256 q = pass.quote(1);
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.InsufficientPayment.selector);
        pass.buy{value: q - 1}(buyer, 1, q);
    }

    function test_buy_TransferFailed_treasury() public {
        Rejector r = new Rejector();
        WeepholePass p2 = new WeepholePass(owner, address(r), address(feed));
        vm.prank(buyer);
        vm.expectRevert(WeepholePass.TransferFailed.selector);
        p2.buy{value: 1 ether}(buyer, 1, 1 ether);
    }

    function test_buy_TransferFailed_refund() public {
        Rejector r = new Rejector();
        vm.deal(address(r), 1 ether);
        vm.prank(address(r));
        vm.expectRevert(WeepholePass.TransferFailed.selector);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
    }

    function test_buy_exactPaymentToRejectorPayerWorks() public {
        Rejector r = new Rejector();
        uint256 q = pass.quote(1);
        vm.deal(address(r), q);
        vm.prank(address(r));
        pass.buy{value: q}(buyer, 1, q); // no refund, so no transfer back
        assertTrue(pass.isPro(buyer));
    }

    // ---------------------------------------------------------------- buy: effects

    /// P-2 and P-5.
    function test_buy_movesExactAmountsAndSetsExpiry() public {
        uint256 q = pass.quote(3);
        uint256 tBefore = treasury.balance;
        uint256 bBefore = buyer.balance;
        vm.expectEmit(true, true, false, true);
        emit WeepholePass.PassBought(buyer, friend, 3, q, ETH_USD, uint64(block.timestamp + 90 days));
        vm.prank(buyer);
        pass.buy{value: 1 ether}(friend, 3, q);
        assertEq(treasury.balance - tBefore, q, "treasury got costWei");
        assertEq(bBefore - buyer.balance, q, "payer paid costWei, rest refunded");
        assertEq(address(pass).balance, 0, "no ETH kept");
        assertEq(pass.expiry(friend), block.timestamp + 90 days);
        assertTrue(pass.isPro(friend));
        assertFalse(pass.isPro(buyer));
    }

    function test_buy_extendsRunningPass() public {
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
        uint256 first = pass.expiry(buyer);
        vm.warp(block.timestamp + 10 days);
        feed.set(ETH_USD, block.timestamp);
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 2, 1 ether);
        assertEq(pass.expiry(buyer), first + 60 days, "extends from the old expiry, not from now");
    }

    function test_buy_restartsAfterExpiry() public {
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
        vm.warp(block.timestamp + 45 days);
        feed.set(ETH_USD, block.timestamp);
        assertFalse(pass.isPro(buyer));
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
        assertEq(pass.expiry(buyer), block.timestamp + 30 days);
    }

    function test_isPro_endsExactlyAtExpiry() public {
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
        vm.warp(pass.expiry(buyer) - 1);
        assertTrue(pass.isPro(buyer));
        vm.warp(pass.expiry(buyer));
        assertFalse(pass.isPro(buyer));
    }

    /// P-3: rounded up by at most one wei, over random price, answer and periods.
    function testFuzz_cost_roundsUpByAtMostOneWei_P3(uint256 price, int256 answer, uint8 periods) public {
        periods = uint8(bound(periods, 1, 12));
        answer = int256(bound(uint256(answer), 1, 1e15)); // up to $10M per ETH
        price = bound(price, 5e8, 50e8);
        vm.store(address(pass), bytes32(_priceSlot()), bytes32(price));
        assertEq(pass.priceUsd8(), price);
        feed.set(answer, block.timestamp);
        uint256 cost = pass.quote(periods);
        uint256 target = price * periods * 1e18;
        assertGe(cost * uint256(answer), target, "never short");
        assertLt((cost - 1) * uint256(answer), target, "at most one wei over");
    }

    /// P-7 and P-2 over random amounts.
    function testFuzz_buy_neverChargesMoreThanMaxWei_P7(uint256 maxWei, uint256 value, uint8 periods, int256 answer)
        public
    {
        periods = uint8(bound(periods, 1, 12));
        answer = int256(bound(uint256(answer), 1e8, 1e13));
        feed.set(answer, block.timestamp);
        uint256 cost = pass.quote(periods);
        maxWei = bound(maxWei, 0, cost * 2);
        value = bound(value, 0, cost * 3);
        vm.deal(buyer, value);
        uint256 tBefore = treasury.balance;
        vm.prank(buyer);
        try pass.buy{value: value}(buyer, periods, maxWei) {
            assertLe(cost, maxWei);
            assertEq(treasury.balance - tBefore, cost);
            assertEq(buyer.balance, value - cost);
            assertLe(value - buyer.balance, maxWei, "paid at most maxWei");
        } catch {
            assertTrue(cost > maxWei || value < cost, "reverted only for slippage or underpayment");
            assertEq(buyer.balance, value);
        }
        assertEq(address(pass).balance, 0);
    }

    function testFuzz_buy_expiryFormula_P5(uint256 warpBy, uint8 p1, uint8 p2) public {
        p1 = uint8(bound(p1, 1, 12));
        p2 = uint8(bound(p2, 1, 12));
        warpBy = bound(warpBy, 0, 800 days);
        vm.prank(buyer);
        pass.buy{value: 10 ether}(friend, p1, 10 ether);
        uint256 old = pass.expiry(friend);
        vm.warp(block.timestamp + warpBy);
        feed.set(ETH_USD, block.timestamp);
        vm.prank(buyer);
        pass.buy{value: 10 ether}(friend, p2, 10 ether);
        uint256 start = old > block.timestamp ? old : block.timestamp;
        assertEq(pass.expiry(friend), start + uint256(p2) * 30 days);
        assertGe(pass.expiry(friend), old, "P-4: never decreases");
    }

    // ---------------------------------------------------------------- P-9 reentrancy

    function test_reentrantPayer_cannotBuyTwice_P9() public {
        Reenterer r = new Reenterer();
        r.setup(pass, friend, 1);
        vm.deal(address(r), 1 ether);
        uint256 q = pass.quote(1);
        vm.expectRevert(WeepholePass.TransferFailed.selector);
        vm.prank(address(r));
        r.buyFor{value: 1 ether}(address(r), 1, q); // overpays, so the refund triggers reentry
        assertEq(pass.expiry(address(r)), 0);
        assertEq(pass.expiry(friend), 0);
        assertEq(address(pass).balance, 0);
    }

    function test_reentrantPayer_cannotChangeOtherExpiry_P9() public {
        Reenterer r = new Reenterer();
        r.setup(pass, friend, 2);
        vm.deal(address(r), 1 ether);
        vm.expectRevert(WeepholePass.TransferFailed.selector);
        r.buyFor{value: 1 ether}(address(r), 1, 1 ether);
        assertEq(pass.expiry(friend), 0);
    }

    function test_reentrantTreasury_cannotBuyOrSweep_P9() public {
        for (uint8 mode = 1; mode <= 3; mode++) {
            Reenterer t = new Reenterer();
            WeepholePass p2 = new WeepholePass(owner, address(t), address(feed));
            t.setup(p2, friend, mode);
            vm.prank(buyer);
            vm.expectRevert(WeepholePass.TransferFailed.selector);
            p2.buy{value: 1 ether}(buyer, 1, 1 ether);
            assertEq(p2.expiry(buyer), 0);
            assertEq(p2.expiry(friend), 0);
            assertEq(p2.expiry(address(t)), 0);
        }
    }

    // ---------------------------------------------------------------- setPrice (P-8)

    function test_setPrice_onlyOwner() public {
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, buyer));
        pass.setPrice(20e8);
    }

    function test_setPrice_PriceOutOfRange() public {
        vm.startPrank(owner);
        vm.expectRevert(WeepholePass.PriceOutOfRange.selector);
        pass.setPrice(5e8 - 1);
        vm.expectRevert(WeepholePass.PriceOutOfRange.selector);
        pass.setPrice(50e8 + 1);
        vm.stopPrank();
    }

    function test_setPrice_PriceStepTooLarge() public {
        vm.startPrank(owner);
        vm.expectRevert(WeepholePass.PriceStepTooLarge.selector);
        pass.setPrice(30e8 + 1); // more than double of $15
        vm.expectRevert(WeepholePass.PriceStepTooLarge.selector);
        pass.setPrice(7.5e8 - 1); // less than half of $15
        vm.expectRevert(WeepholePass.PriceStepTooLarge.selector);
        pass.setPrice(45e8); // 3x
        vm.stopPrank();
    }

    function test_setPrice_boundsOfStepAllowed() public {
        vm.prank(owner);
        pass.setPrice(30e8);
        assertEq(pass.priceUsd8(), 30e8);
        vm.warp(block.timestamp + 7 days);
        vm.prank(owner);
        pass.setPrice(15e8);
        assertEq(pass.priceUsd8(), 15e8);
    }

    function test_setPrice_TooEarly() public {
        vm.expectEmit(false, false, false, true);
        emit WeepholePass.PriceChanged(15e8, 20e8);
        vm.prank(owner);
        pass.setPrice(20e8);
        vm.warp(block.timestamp + 7 days - 1);
        vm.prank(owner);
        vm.expectRevert(WeepholePass.TooEarly.selector);
        pass.setPrice(25e8);
        vm.warp(block.timestamp + 1);
        vm.prank(owner);
        pass.setPrice(25e8);
        assertEq(pass.priceUsd8(), 25e8);
        assertEq(pass.priceChangedAt(), uint40(block.timestamp));
    }

    function test_priceChangeAppliesToQuote() public {
        uint256 before = pass.quote(1);
        vm.prank(owner);
        pass.setPrice(30e8);
        assertEq(pass.quote(1), _ceilCost(30e8, 1, uint256(ETH_USD)));
        assertGt(pass.quote(1), before);
    }

    // ---------------------------------------------------------------- sweep, P-1

    function test_noPlainEth() public {
        vm.prank(buyer);
        (bool ok,) = address(pass).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(address(pass).balance, 0);
    }

    function test_sweep_forceSentEth_P1() public {
        vm.deal(address(pass), 0.5 ether); // stands in for a SELFDESTRUCT force-send
        assertEq(address(pass).balance, 0.5 ether);
        // a buy does not touch the force-sent balance
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 1, 1 ether);
        assertEq(address(pass).balance, 0.5 ether);
        uint256 tBefore = treasury.balance;
        vm.expectEmit(false, false, false, true);
        emit WeepholePass.Swept(0.5 ether);
        vm.prank(friend); // anyone
        pass.sweep();
        assertEq(address(pass).balance, 0);
        assertEq(treasury.balance - tBefore, 0.5 ether);
    }

    function test_sweep_TransferFailed() public {
        Rejector r = new Rejector();
        WeepholePass p2 = new WeepholePass(owner, address(r), address(feed));
        vm.deal(address(p2), 1 ether);
        vm.expectRevert(WeepholePass.TransferFailed.selector);
        p2.sweep();
    }

    function test_sweep_emptyIsNoop() public {
        pass.sweep();
        assertEq(address(pass).balance, 0);
    }

    // ---------------------------------------------------------------- P-10

    function test_treasuryAndFeedAreImmutable_P10() public view {
        // Immutables live in code, so neither address may appear in storage.
        for (uint256 slot = 0; slot < 64; slot++) {
            bytes32 v = vm.load(address(pass), bytes32(slot));
            assertTrue(address(uint160(uint256(v))) != treasury, "treasury found in storage");
            assertTrue(address(uint160(uint256(v))) != address(feed), "feed found in storage");
        }
    }

    function test_ownership_twoStep() public {
        vm.prank(owner);
        pass.transferOwnership(buyer);
        vm.prank(buyer);
        pass.acceptOwnership();
        assertEq(pass.owner(), buyer);
        assertEq(pass.treasury(), treasury, "ownership never moves the treasury");
    }

    // ---------------------------------------------------------------- helpers

    function _priceSlot() internal view returns (uint256 slot) {
        for (slot = 0; slot < 64; slot++) {
            if (uint256(vm.load(address(pass), bytes32(slot))) == 15e8) return slot;
        }
        revert("price slot not found");
    }
}
