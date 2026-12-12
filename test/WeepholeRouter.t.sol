// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {WeepholeRouter} from "../src/WeepholeRouter.sol";
import {
    MockCoin,
    TaxedCoin,
    StickyAllowanceCoin,
    MockPass,
    MockPonsCurve,
    HostileCurve,
    NoEthCaller,
    ForceSender
} from "./mocks/RouterMocks.sol";
import {Rejector} from "./mocks/Actors.sol";

contract RouterBase is Test {
    uint256 internal constant SUPPLY = 1_000_000_000e18;
    uint256 internal constant PHANTOM = 1.68 ether;
    uint256 internal constant RESERVED = 285_714_285_714285714285714285;

    WeepholeRouter router;
    MockPass pass;
    MockCoin coin;
    MockPonsCurve curve;
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    function setUp() public virtual {
        pass = new MockPass();
        router = new WeepholeRouter(treasury, address(pass), 50, 30);
        (coin, curve) = _newCurve();
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
    }

    function _newCurve() internal returns (MockCoin c, MockPonsCurve k) {
        // The coin needs the curve's address and the curve the coin's: predict the curve.
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        c = new MockCoin(predicted, SUPPLY);
        k = new MockPonsCurve(IERC20(address(c)), PHANTOM, RESERVED);
        assertEq(address(k), predicted);
        k.init();
    }

    /// @dev The curve's buy arithmetic for a fill inside the allocation.
    function _quoteBuy(MockPonsCurve k, uint256 quoteIn, address recipient) internal view returns (uint256) {
        (uint256 q, uint256 t) = k.getReserves();
        uint256 snipe = k.currentSnipeTaxBps(recipient);
        uint256 maxSnipe = 10_000 - k.feeBps() - k.creatorTaxBps() - 100;
        if (snipe > maxSnipe) snipe = maxSnipe;
        uint256 fees = (quoteIn * k.feeBps()) / 10_000 + (quoteIn * k.creatorTaxBps()) / 10_000 + (quoteIn * snipe) / 10_000;
        return ((quoteIn - fees) * t) / (q + quoteIn - fees);
    }

    function _quoteSell(MockPonsCurve k, uint256 tokensIn) internal view returns (uint256) {
        (uint256 q, uint256 t) = k.getReserves();
        uint256 gross = (tokensIn * q) / (t + tokensIn);
        return gross - (gross * k.feeBps()) / 10_000 - (gross * k.creatorTaxBps()) / 10_000;
    }

    function _buy(address who, uint256 value) internal returns (uint256 out) {
        uint256 quoteIn = value - (value * 50) / 10_000;
        uint256 min = _quoteBuy(curve, quoteIn, who);
        vm.prank(who);
        out = router.buy{value: value}(address(curve), address(coin), min, who, block.timestamp);
    }
}

contract WeepholeRouterTest is RouterBase {
    // ------------------------------------------------------------ constructor

    function test_constructor_setsImmutables() public view {
        assertEq(router.treasury(), treasury);
        assertEq(address(router.pass()), address(pass));
        assertEq(router.feeBps(), 50);
        assertEq(router.proFeeBps(), 30);
        assertEq(router.MAX_FEE_BPS(), 100);
    }

    function test_constructor_rejectsZeroAddresses() public {
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        new WeepholeRouter(address(0), address(pass), 50, 30);
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        new WeepholeRouter(treasury, address(0), 50, 30);
    }

    function test_constructor_rejectsFeesOutOfBounds() public {
        vm.expectRevert(WeepholeRouter.BadFee.selector);
        new WeepholeRouter(treasury, address(pass), 101, 30);
        vm.expectRevert(WeepholeRouter.BadFee.selector);
        new WeepholeRouter(treasury, address(pass), 0, 0);
        vm.expectRevert(WeepholeRouter.BadFee.selector);
        new WeepholeRouter(treasury, address(pass), 50, 0);
        vm.expectRevert(WeepholeRouter.BadFee.selector);
        new WeepholeRouter(treasury, address(pass), 50, 51);
        WeepholeRouter edge = new WeepholeRouter(treasury, address(pass), 100, 100);
        assertEq(edge.feeBps(), 100);
    }

    /// R-7: the whole external surface. No setter, no owner, no pause, no upgrade hook: adding one fails this test.
    function test_abi_hasNoAdminSurface() public view {
        string[] memory names = vm.parseJsonKeys(vm.readFile("out/WeepholeRouter.sol/WeepholeRouter.json"), ".methodIdentifiers");
        string[11] memory expected = [
            "BPS()",
            "MAX_FEE_BPS()",
            "buy(address,address,uint256,address,uint256)",
            "feeBps()",
            "feeBpsOf(address)",
            "pass()",
            "proFeeBps()",
            "sell(address,address,uint256,uint256,address,uint256)",
            "sweep()",
            "sweepToken(address)",
            "treasury()"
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

    // ------------------------------------------------------------ buy

    function test_buy_takesFeeAndDeliversToRecipient() public {
        uint256 value = 1 ether;
        uint256 fee = 0.005 ether;
        uint256 expected = _quoteBuy(curve, value - fee, bob);

        vm.expectEmit(true, true, true, true, address(router));
        emit WeepholeRouter.Bought(alice, address(coin), bob, address(curve), value - fee, fee, expected, false);
        vm.prank(alice);
        uint256 out = router.buy{value: value}(address(curve), address(coin), expected, bob, block.timestamp);

        assertEq(out, expected);
        assertEq(coin.balanceOf(bob), expected);
        assertEq(coin.balanceOf(alice), 0);
        assertEq(treasury.balance, fee);
        assertEq(alice.balance, 100 ether - value);
        assertEq(address(curve).balance, value - fee);
        assertEq(address(router).balance, 0);
        assertEq(coin.balanceOf(address(router)), 0);
    }

    function test_buy_proRate() public {
        pass.setPro(alice, true);
        uint256 value = 1 ether;
        uint256 fee = 0.003 ether;
        uint256 expected = _quoteBuy(curve, value - fee, alice);
        vm.prank(alice);
        router.buy{value: value}(address(curve), address(coin), expected, alice, block.timestamp);
        assertEq(treasury.balance, fee);
        assertEq(coin.balanceOf(alice), expected);
    }

    function test_buy_proOfRecipientDoesNotCount() public {
        pass.setPro(bob, true);
        vm.prank(alice);
        router.buy{value: 1 ether}(address(curve), address(coin), 1, bob, block.timestamp);
        assertEq(treasury.balance, 0.005 ether);
    }

    function test_buy_brokenPassFallsBackToStandardRate() public {
        pass.setPro(alice, true);
        pass.setBroken(true);
        (uint256 bps, bool pro) = router.feeBpsOf(alice);
        assertEq(bps, 50);
        assertFalse(pro);
        vm.prank(alice);
        router.buy{value: 1 ether}(address(curve), address(coin), 1, alice, block.timestamp);
        assertEq(treasury.balance, 0.005 ether);
    }

    function test_buy_passWithoutCodeFallsBackToStandardRate() public {
        WeepholeRouter r = new WeepholeRouter(treasury, makeAddr("not a contract"), 50, 30);
        vm.prank(alice);
        r.buy{value: 1 ether}(address(curve), address(coin), 1, alice, block.timestamp);
        assertEq(treasury.balance, 0.005 ether);
    }

    function test_buy_partialFillRefundsEthAndFee() public {
        // More than the curve can sell: it fills to the end and refunds the rest.
        uint256 value = 50 ether;
        uint256 fee = (value * 50) / 10_000;
        uint256 quoteIn = value - fee;
        uint256 sellable = curve.sellableTokens();
        // Price bound from a small quote: far looser than the fill, so the partial fill passes.
        uint256 min = 1;

        vm.prank(alice);
        uint256 out = router.buy{value: value}(address(curve), address(coin), min, alice, block.timestamp);

        assertEq(out, sellable);
        assertTrue(curve.readyToGraduate());
        uint256 spent = address(curve).balance;
        assertLt(spent, quoteIn);
        uint256 feeDue = (fee * spent) / quoteIn;
        assertEq(treasury.balance, feeDue);
        assertEq(alice.balance, 100 ether - spent - feeDue);
        assertEq(address(router).balance, 0);
        // The fee never exceeds the rate on what the buyer really paid.
        assertLe(feeDue * 10_000, (spent + feeDue) * 50);
    }

    function test_buy_partialFillKeepsThePriceBound() public {
        uint256 value = 50 ether;
        uint256 quoteIn = value - (value * 50) / 10_000;
        // Asking for the full-size quantity at the opening price can never be met by a fill that walks the curve.
        (uint256 q, uint256 t) = curve.getReserves();
        uint256 min = (quoteIn * t) / q;
        vm.prank(alice);
        vm.expectPartialRevert(MockPonsCurve.SlippageExceeded.selector);
        router.buy{value: value}(address(curve), address(coin), min, alice, block.timestamp);
    }

    function test_buy_revertsBelowMinimum() public {
        uint256 quoteIn = 1 ether - 0.005 ether;
        uint256 expected = _quoteBuy(curve, quoteIn, alice);
        vm.prank(alice);
        vm.expectPartialRevert(MockPonsCurve.SlippageExceeded.selector);
        router.buy{value: 1 ether}(address(curve), address(coin), expected + 1, alice, block.timestamp);
    }

    function test_buy_priceMovedAgainstTheBuyer() public {
        uint256 quoteIn = 1 ether - 0.005 ether;
        uint256 expected = _quoteBuy(curve, quoteIn, alice);
        uint256 min = (expected * 9_800) / 10_000; // 2% limit
        _buy(bob, 3 ether); // someone buys first
        vm.prank(alice);
        vm.expectPartialRevert(MockPonsCurve.SlippageExceeded.selector);
        router.buy{value: 1 ether}(address(curve), address(coin), min, alice, block.timestamp);
    }

    function test_buy_snipeTaxIsKeyedOnTheRecipient() public {
        curve.setSnipeTaxBps(alice, 5_000);
        uint256 quoteIn = 1 ether - 0.005 ether;
        uint256 taxed = _quoteBuy(curve, quoteIn, alice);
        uint256 plain = _quoteBuy(curve, quoteIn, bob);
        assertLt(taxed, plain);
        vm.prank(alice);
        uint256 out = router.buy{value: 1 ether}(address(curve), address(coin), taxed, alice, block.timestamp);
        assertEq(out, taxed);
    }

    function test_buy_revertsAfterDeadline() public {
        vm.warp(1000);
        vm.prank(alice);
        vm.expectRevert(WeepholeRouter.Expired.selector);
        router.buy{value: 1 ether}(address(curve), address(coin), 1, alice, 999);
        vm.prank(alice);
        router.buy{value: 1 ether}(address(curve), address(coin), 1, alice, 1000);
    }

    function test_buy_rejectsBadInputs() public {
        vm.startPrank(alice);
        vm.expectRevert(WeepholeRouter.ZeroAmount.selector);
        router.buy{value: 0}(address(curve), address(coin), 1, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAmount.selector);
        router.buy{value: 1 ether}(address(curve), address(coin), 0, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        router.buy{value: 1 ether}(address(0), address(coin), 1, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        router.buy{value: 1 ether}(address(curve), address(0), 1, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        router.buy{value: 1 ether}(address(curve), address(coin), 1, address(0), block.timestamp);
        vm.expectRevert(WeepholeRouter.BadRecipient.selector);
        router.buy{value: 1 ether}(address(curve), address(coin), 1, address(router), block.timestamp);
        vm.stopPrank();
    }

    function test_buy_tinyAmountPaysNoFeeAndStillWorks() public {
        vm.prank(alice);
        router.buy{value: 199}(address(curve), address(coin), 1, alice, block.timestamp);
        assertEq(treasury.balance, 0); // 199 * 50 / 10000 rounds down to zero
        assertGt(coin.balanceOf(alice), 0);
        assertEq(address(router).balance, 0);
    }

    function test_buy_revertsWhenTreasuryRejects() public {
        Rejector bad = new Rejector();
        WeepholeRouter r = new WeepholeRouter(address(bad), address(pass), 50, 30);
        vm.prank(alice);
        vm.expectRevert(WeepholeRouter.TransferFailed.selector);
        r.buy{value: 1 ether}(address(curve), address(coin), 1, alice, block.timestamp);
    }

    function test_buy_revertsWhenRefundIsRejected() public {
        NoEthCaller caller = new NoEthCaller(router);
        vm.deal(address(this), 60 ether);
        // The curve's own refund to the router succeeds; the router's refund to this caller does not.
        vm.expectRevert(WeepholeRouter.TransferFailed.selector);
        caller.buy{value: 50 ether}(address(curve), address(coin), 1, alice);
    }

    function test_buy_forcedEthIsNeverSpent() public {
        new ForceSender{value: 3 ether}().boom(payable(address(router)));
        assertEq(address(router).balance, 3 ether);
        uint256 out = _buy(alice, 1 ether);
        assertGt(out, 0);
        assertEq(address(router).balance, 3 ether);
        assertEq(treasury.balance, 0.005 ether);
        // The same holds across a partial fill, where the refund is measured.
        vm.prank(alice);
        router.buy{value: 50 ether}(address(curve), address(coin), 1, alice, block.timestamp);
        assertEq(address(router).balance, 3 ether);
    }

    // ------------------------------------------------------------ sell

    function test_sell_takesFeeFromEthOut() public {
        uint256 bought = _buy(alice, 2 ether);
        uint256 treasuryBefore = treasury.balance;
        uint256 gross = _quoteSell(curve, bought);
        uint256 fee = (gross * 50) / 10_000;

        vm.startPrank(alice);
        coin.approve(address(router), bought);
        vm.expectEmit(true, true, true, true, address(router));
        emit WeepholeRouter.Sold(alice, address(coin), bob, address(curve), bought, gross - fee, fee, false);
        uint256 out = router.sell(address(curve), address(coin), bought, gross - fee, bob, block.timestamp);
        vm.stopPrank();

        assertEq(out, gross - fee);
        assertEq(bob.balance, 100 ether + gross - fee);
        assertEq(treasury.balance - treasuryBefore, fee);
        assertEq(coin.balanceOf(alice), 0);
        assertEq(coin.allowance(alice, address(router)), 0);
        assertEq(coin.allowance(address(router), address(curve)), 0);
        assertEq(coin.balanceOf(address(router)), 0);
        assertEq(address(router).balance, 0);
    }

    function test_sell_proRate() public {
        uint256 bought = _buy(alice, 2 ether);
        pass.setPro(alice, true);
        uint256 treasuryBefore = treasury.balance;
        uint256 gross = _quoteSell(curve, bought);
        vm.startPrank(alice);
        coin.approve(address(router), bought);
        router.sell(address(curve), address(coin), bought, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(treasury.balance - treasuryBefore, (gross * 30) / 10_000);
    }

    function test_sell_minimumIsAfterTheFee() public {
        uint256 bought = _buy(alice, 2 ether);
        uint256 gross = _quoteSell(curve, bought);
        uint256 net = gross - (gross * 50) / 10_000;
        vm.startPrank(alice);
        coin.approve(address(router), bought);
        // The curve alone would pay `gross`; the seller's minimum is checked on what reaches them.
        vm.expectRevert(abi.encodeWithSelector(WeepholeRouter.SlippageExceeded.selector, net, net + 1));
        router.sell(address(curve), address(coin), bought, net + 1, alice, block.timestamp);
        router.sell(address(curve), address(coin), bought, net, alice, block.timestamp);
        vm.stopPrank();
    }

    function test_sell_needsExactApprovalOnly() public {
        uint256 bought = _buy(alice, 2 ether);
        vm.startPrank(alice);
        coin.approve(address(router), bought - 1);
        vm.expectRevert();
        router.sell(address(curve), address(coin), bought, 1, alice, block.timestamp);
        coin.approve(address(router), bought);
        router.sell(address(curve), address(coin), bought, 1, alice, block.timestamp);
        vm.stopPrank();
    }

    function test_sell_revertsAfterDeadline() public {
        uint256 bought = _buy(alice, 1 ether);
        vm.warp(5000);
        vm.startPrank(alice);
        coin.approve(address(router), bought);
        vm.expectRevert(WeepholeRouter.Expired.selector);
        router.sell(address(curve), address(coin), bought, 1, alice, 4999);
        vm.stopPrank();
    }

    function test_sell_rejectsBadInputs() public {
        vm.startPrank(alice);
        vm.expectRevert(WeepholeRouter.ZeroAmount.selector);
        router.sell(address(curve), address(coin), 0, 1, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAmount.selector);
        router.sell(address(curve), address(coin), 1, 0, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        router.sell(address(0), address(coin), 1, 1, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        router.sell(address(curve), address(0), 1, 1, alice, block.timestamp);
        vm.expectRevert(WeepholeRouter.ZeroAddress.selector);
        router.sell(address(curve), address(coin), 1, 1, address(0), block.timestamp);
        vm.expectRevert(WeepholeRouter.BadRecipient.selector);
        router.sell(address(curve), address(coin), 1, 1, address(router), block.timestamp);
        vm.stopPrank();
    }

    function test_sell_closedCurveRevertsAndKeepsTheCoins() public {
        vm.prank(alice);
        uint256 bought = router.buy{value: 50 ether}(address(curve), address(coin), 1, alice, block.timestamp);
        assertTrue(curve.readyToGraduate());
        vm.startPrank(alice);
        coin.approve(address(router), bought);
        vm.expectRevert(MockPonsCurve.CurveGraduated.selector);
        router.sell(address(curve), address(coin), bought, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(coin.balanceOf(alice), bought);
    }

    function test_sell_refusesATokenThatKeepsACut() public {
        TaxedCoin taxed = new TaxedCoin(alice, 1000e18);
        vm.startPrank(alice);
        taxed.approve(address(router), 100e18);
        vm.expectRevert(abi.encodeWithSelector(WeepholeRouter.InexactPull.selector, 99e18, 100e18));
        router.sell(address(curve), address(taxed), 100e18, 1, alice, block.timestamp);
        vm.stopPrank();
    }

    function test_sell_revertsWhenRecipientRejectsEth() public {
        uint256 bought = _buy(alice, 1 ether);
        Rejector bad = new Rejector();
        vm.startPrank(alice);
        coin.approve(address(router), bought);
        vm.expectRevert(WeepholeRouter.TransferFailed.selector);
        router.sell(address(curve), address(coin), bought, 1, address(bad), block.timestamp);
        vm.stopPrank();
    }

    function test_sell_forcedEthIsNeverPaidOut() public {
        uint256 bought = _buy(alice, 2 ether);
        new ForceSender{value: 3 ether}().boom(payable(address(router)));
        uint256 gross = _quoteSell(curve, bought);
        uint256 before = alice.balance;
        vm.startPrank(alice);
        coin.approve(address(router), bought);
        router.sell(address(curve), address(coin), bought, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(alice.balance - before, gross - (gross * 50) / 10_000);
        assertEq(address(router).balance, 3 ether);
    }

    // ------------------------------------------------------------ nobody else's funds

    function test_bystanderApprovalCannotBeUsed() public {
        uint256 bought = _buy(bob, 2 ether);
        vm.prank(bob);
        coin.approve(address(router), bought); // bob approved and has not sold yet
        // Carol cannot sell bob's coins: the pull is always from the caller.
        vm.prank(carol);
        vm.expectRevert();
        router.sell(address(curve), address(coin), bought, 1, carol, block.timestamp);
        assertEq(coin.balanceOf(bob), bought);
        assertEq(coin.allowance(bob, address(router)), bought);
    }

    function test_hostileCurveCannotReachABystandersApproval() public {
        uint256 bought = _buy(bob, 2 ether);
        vm.prank(bob);
        coin.approve(address(router), bought);
        HostileCurve bad = new HostileCurve(router, IERC20(address(coin)));
        // The router never gave this curve an allowance over bob's coins, and none is left after any trade.
        vm.expectRevert();
        bad.pullAgain(bob, 1);
        vm.expectRevert();
        bad.pullAgain(address(router), 1);
    }

    // ------------------------------------------------------------ hostile curves

    function _hostile(HostileCurve.Mode mode) internal returns (HostileCurve bad) {
        bad = new HostileCurve(router, IERC20(address(coin)));
        bad.setMode(mode);
        // Stock it with coins and ETH so it can play an honest curve where the mode allows.
        uint256 stock = _buy(bob, 1 ether);
        vm.prank(bob);
        coin.transfer(address(bad), stock);
        vm.deal(address(bad), 10 ether);
    }

    function _assertGuardHit(HostileCurve bad) internal view {
        assertTrue(bad.reentryReverted(), "reentry must revert");
        assertEq(bytes4(bad.reentryError()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
    }

    function test_hostile_reenterBuyDuringBuy() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.ReenterBuy);
        vm.prank(alice);
        router.buy{value: 1 ether}(address(bad), address(coin), 1, alice, block.timestamp);
        _assertGuardHit(bad);
        assertEq(address(router).balance, 0);
    }

    function test_hostile_reenterSellDuringBuy() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.ReenterSell);
        vm.prank(alice);
        router.buy{value: 1 ether}(address(bad), address(coin), 1, alice, block.timestamp);
        _assertGuardHit(bad);
    }

    function test_hostile_reenterSweepDuringSell() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.ReenterSweep);
        uint256 mine = _buy(alice, 0.5 ether);
        uint256 treasuryBefore = treasury.balance;
        vm.startPrank(alice);
        coin.approve(address(router), mine);
        router.sell(address(bad), address(coin), mine, 1, alice, block.timestamp);
        vm.stopPrank();
        _assertGuardHit(bad);
        // Only the fee on the sell reached the treasury: the sweep inside the trade did not run.
        uint256 gross = mine / 1e9;
        assertEq(treasury.balance - treasuryBefore, (gross * 50) / 10_000);
    }

    function test_hostile_reenterSweepTokenDuringSell() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.ReenterSweepToken);
        uint256 mine = _buy(alice, 0.5 ether);
        vm.startPrank(alice);
        coin.approve(address(router), mine);
        router.sell(address(bad), address(coin), mine, 1, alice, block.timestamp);
        vm.stopPrank();
        _assertGuardHit(bad);
        assertEq(coin.balanceOf(treasury), 0);
    }

    function test_hostile_lieOnBuyReverts() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.LieOnBuy);
        vm.prank(alice);
        vm.expectRevert(WeepholeRouter.NoTokensReceived.selector);
        router.buy{value: 1 ether}(address(bad), address(coin), 1, alice, block.timestamp);
        assertEq(alice.balance, 100 ether);
    }

    function test_hostile_shortBuyReverts() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.ShortBuy);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WeepholeRouter.SlippageExceeded.selector, 1, 1000));
        router.buy{value: 1 ether}(address(bad), address(coin), 1000, alice, block.timestamp);
    }

    function test_hostile_keepHalfTokensReverts() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.KeepHalfTokens);
        uint256 mine = _buy(alice, 0.5 ether);
        vm.startPrank(alice);
        coin.approve(address(router), mine);
        vm.expectPartialRevert(WeepholeRouter.InexactPull.selector);
        router.sell(address(bad), address(coin), mine, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(coin.balanceOf(alice), mine);
    }

    function test_hostile_payNothingReverts() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.PayNothing);
        uint256 mine = _buy(alice, 0.5 ether);
        vm.startPrank(alice);
        coin.approve(address(router), mine);
        vm.expectRevert(abi.encodeWithSelector(WeepholeRouter.SlippageExceeded.selector, 0, 1));
        router.sell(address(bad), address(coin), mine, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(coin.balanceOf(alice), mine);
    }

    function test_hostile_noAllowanceLeftForTheCurve() public {
        HostileCurve bad = _hostile(HostileCurve.Mode.PullLater);
        uint256 mine = _buy(alice, 0.5 ether);
        vm.startPrank(alice);
        coin.approve(address(router), mine);
        router.sell(address(bad), address(coin), mine, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(coin.allowance(address(router), address(bad)), 0);
        vm.expectRevert();
        bad.pullAgain(address(router), 1);
    }

    function test_sell_clearsAnAllowanceTheTokenDidNotUseUp() public {
        StickyAllowanceCoin sticky = new StickyAllowanceCoin(alice, 1000e18);
        HostileCurve fair = new HostileCurve(router, IERC20(address(sticky)));
        fair.setMode(HostileCurve.Mode.PullLater);
        vm.deal(address(fair), 1 ether);
        vm.startPrank(alice);
        sticky.approve(address(router), 100e18);
        router.sell(address(fair), address(sticky), 100e18, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(sticky.allowance(address(router), address(fair)), 0);
    }

    // ------------------------------------------------------------ strays

    function test_receive_rejectsEthOutsideATrade() public {
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(router).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(bytes4(ret), WeepholeRouter.NotInTrade.selector);
    }

    function test_sweep_sendsForcedEthToTreasury() public {
        new ForceSender{value: 2 ether}().boom(payable(address(router)));
        vm.expectEmit(true, false, false, true, address(router));
        emit WeepholeRouter.Swept(address(0), 2 ether);
        vm.prank(carol);
        router.sweep();
        assertEq(treasury.balance, 2 ether);
        assertEq(address(router).balance, 0);
        router.sweep(); // nothing to send, no revert
    }

    function test_sweepToken_sendsStrayTokensToTreasury() public {
        uint256 bought = _buy(alice, 1 ether);
        vm.prank(alice);
        coin.transfer(address(router), bought);
        vm.prank(carol);
        router.sweepToken(address(coin));
        assertEq(coin.balanceOf(treasury), bought);
        assertEq(coin.balanceOf(address(router)), 0);
        router.sweepToken(address(coin));
    }

    function test_strayTokensAreNotSoldByTheNextSeller() public {
        uint256 a = _buy(alice, 1 ether);
        uint256 b = _buy(bob, 1 ether);
        vm.prank(bob);
        coin.transfer(address(router), b); // a mistake
        vm.startPrank(alice);
        coin.approve(address(router), a);
        router.sell(address(curve), address(coin), a, 1, alice, block.timestamp);
        vm.stopPrank();
        assertEq(coin.balanceOf(address(router)), b);
    }

    // ------------------------------------------------------------ fuzz

    /// R-2, R-3, R-4: one buy of any size, either rate, any creator tax and snipe tax.
    function testFuzz_buy(uint256 value, bool pro, uint16 creatorTax, uint16 snipe, uint16 slippageBps) public {
        value = bound(value, 1, 80 ether);
        creatorTax = uint16(bound(creatorTax, 0, 1000));
        snipe = uint16(bound(snipe, 0, 9900));
        slippageBps = uint16(bound(slippageBps, 0, 1500));
        curve.setCreatorTaxBps(creatorTax);
        curve.setSnipeTaxBps(alice, snipe);
        pass.setPro(alice, pro);
        uint256 bps = pro ? 30 : 50;
        uint256 fee = (value * bps) / 10_000;
        uint256 quoteIn = value - fee;
        uint256 quoted = _quoteBuy(curve, quoteIn, alice);
        uint256 min = quoted - (quoted * slippageBps) / 10_000;
        vm.assume(min != 0);

        uint256 curveBefore = address(curve).balance;
        vm.prank(alice);
        uint256 out = router.buy{value: value}(address(curve), address(coin), min, alice, block.timestamp);

        uint256 spent = address(curve).balance - curveBefore;
        uint256 paid = 100 ether - alice.balance;
        assertEq(out, coin.balanceOf(alice));
        assertEq(paid, spent + treasury.balance, "R-3 every wei accounted for");
        assertLe(treasury.balance * 10_000, paid * bps, "R-2 fee within the rate");
        assertLe(treasury.balance, fee, "R-2 fee never above the quote");
        assertLe(spent * min, quoteIn * out, "R-4 price bound");
        assertEq(address(router).balance, 0, "R-1");
        assertEq(coin.balanceOf(address(router)), 0, "R-1");
        if (spent == quoteIn) assertEq(treasury.balance, fee);
    }

    /// R-2, R-3, R-4, R-5: buy, then sell any part of it.
    function testFuzz_sell(uint256 value, uint256 part, bool pro, uint16 creatorTax) public {
        value = bound(value, 0.001 ether, 4 ether);
        creatorTax = uint16(bound(creatorTax, 0, 1000));
        curve.setCreatorTaxBps(creatorTax);
        uint256 bought = _buy(alice, value);
        uint256 tokensIn = bound(part, 1, bought);
        pass.setPro(alice, pro);
        uint256 bps = pro ? 30 : 50;
        uint256 gross = _quoteSell(curve, tokensIn);
        uint256 fee = (gross * bps) / 10_000;
        vm.assume(gross - fee != 0);

        uint256 treasuryBefore = treasury.balance;
        uint256 curveBefore = address(curve).balance;
        uint256 ethBefore = bob.balance;
        vm.startPrank(alice);
        coin.approve(address(router), tokensIn);
        uint256 out = router.sell(address(curve), address(coin), tokensIn, gross - fee, bob, block.timestamp);
        vm.stopPrank();

        assertEq(out, gross - fee);
        assertEq(bob.balance - ethBefore, gross - fee, "R-4");
        assertEq(treasury.balance - treasuryBefore, fee, "R-2");
        assertEq(curveBefore - address(curve).balance, gross, "R-3");
        assertEq(coin.balanceOf(alice), bought - tokensIn, "R-5 exact pull");
        assertEq(coin.allowance(alice, address(router)), 0, "R-5");
        assertEq(coin.allowance(address(router), address(curve)), 0, "R-5");
        assertEq(address(router).balance, 0, "R-1");
        assertEq(coin.balanceOf(address(router)), 0, "R-1");
    }

    /// R-8: nothing trades after its deadline.
    function testFuzz_deadline(uint256 nowTs, uint256 deadline) public {
        nowTs = bound(nowTs, 1, type(uint64).max);
        deadline = bound(deadline, 0, type(uint64).max);
        vm.warp(nowTs);
        vm.prank(alice);
        if (deadline < nowTs) vm.expectRevert(WeepholeRouter.Expired.selector);
        router.buy{value: 1 ether}(address(curve), address(coin), 1, alice, deadline);
    }

    /// R-7: any constructor rates inside the bounds deploy, anything else does not.
    function testFuzz_constructorBounds(uint256 fee, uint256 proFee) public {
        fee = bound(fee, 0, 300);
        proFee = bound(proFee, 0, 300);
        bool ok = fee != 0 && fee <= 100 && proFee != 0 && proFee <= fee;
        if (!ok) vm.expectRevert(WeepholeRouter.BadFee.selector);
        WeepholeRouter r = new WeepholeRouter(treasury, address(pass), fee, proFee);
        if (ok) {
            assertEq(r.feeBps(), fee);
            assertEq(r.proFeeBps(), proFee);
        }
    }
}
