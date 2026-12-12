// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WeepholeRouter} from "../../src/WeepholeRouter.sol";
import {MockCoin, MockPass, MockPonsCurve, ForceSender} from "../mocks/RouterMocks.sol";

/// @notice Drives the router with buys, sells, force-sends, stray tokens, sweeps and Pro changes over two curves and
///         five wallets. Every successful call is checked against the router's invariants; a breach
///         raises a ghost counter that the invariant functions assert on.
contract RouterHandler is Test {
    uint256 internal constant SUPPLY = 1_000_000_000e18;

    WeepholeRouter public router;
    MockPass public pass;
    address public treasury;
    MockCoin[2] public coins;
    MockPonsCurve[2] public curves;
    address[] public actors;

    uint256 public ghostForced; // ETH force-sent and not swept yet (R-1)
    uint256[2] public ghostStray; // tokens sent by mistake and not swept yet (R-1)
    uint256 public ghostFeeOverRate; // R-2
    uint256 public ghostEthLost; // R-3
    uint256 public ghostBelowMin; // R-4
    uint256 public ghostInexactPull; // R-5
    uint256 public ghostBystanderMoved; // R-6
    uint256 public ghostWrongRate; // R-7
    uint256 public ghostLateTrade; // R-8
    uint256 public ghostSweepTookMore; // R-10
    uint256 public buys;
    uint256 public partialBuys;
    uint256 public sells;
    uint256 public sweeps;
    uint256 public launches;

    constructor(WeepholeRouter router_, MockPass pass_, address treasury_) {
        router = router_;
        pass = pass_;
        treasury = treasury_;
        for (uint256 i = 0; i < 2; i++) _launch(i);
        for (uint256 i = 0; i < 5; i++) actors.push(makeAddr(string(abi.encodePacked("trader", vm.toString(i)))));
    }

    function _launch(uint256 i) internal {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        coins[i] = new MockCoin(predicted, SUPPLY);
        curves[i] = new MockPonsCurve(IERC20(address(coins[i])), 1.68 ether, 285_714_285_714285714285714285);
        curves[i].init();
        if (i == 1) curves[i].setCreatorTaxBps(300);
        launches++;
    }

    /// @dev A finished curve trades no more: put a fresh coin in its slot so the run keeps trading.
    function relaunch(uint256 k) external {
        k = k % 2;
        if (!curves[k].readyToGraduate() || ghostStray[k] != 0) return;
        _launch(k);
    }

    struct Snap {
        uint256 treasuryEth;
        uint256 curveEth;
        uint256 routerEth;
        uint256 payerEth;
        uint256 recipientEth;
        uint256 payerTokens;
        uint256 recipientTokens;
        uint256 routerTokens;
        uint256 bystanderEth;
        uint256 bystanderTokens;
        uint256 bystanderAllowance;
    }

    function _snap(uint256 k, address payer, address recipient, address bystander) internal view returns (Snap memory s) {
        s.treasuryEth = treasury.balance;
        s.curveEth = address(curves[k]).balance;
        s.routerEth = address(router).balance;
        s.payerEth = payer.balance;
        s.recipientEth = recipient.balance;
        s.payerTokens = coins[k].balanceOf(payer);
        s.recipientTokens = coins[k].balanceOf(recipient);
        s.routerTokens = coins[k].balanceOf(address(router));
        s.bystanderEth = bystander.balance;
        s.bystanderTokens = coins[k].balanceOf(bystander);
        s.bystanderAllowance = coins[k].allowance(bystander, address(router));
    }

    function _bystander(address a, address b) internal view returns (address) {
        for (uint256 i = 0; i < actors.length; i++) if (actors[i] != a && actors[i] != b) return actors[i];
        return address(0);
    }

    function _checkBystander(uint256 k, address bystander, Snap memory b) internal {
        if (
            bystander.balance != b.bystanderEth || coins[k].balanceOf(bystander) != b.bystanderTokens
                || coins[k].allowance(bystander, address(router)) != b.bystanderAllowance
        ) ghostBystanderMoved++;
    }

    struct Trade {
        uint256 k;
        address caller;
        address recipient;
        address bystander;
        uint256 amount; // ETH in on a buy, tokens in on a sell
        uint256 min;
        uint256 deadline;
        uint256 bps;
        uint256 allowance;
    }

    function _trade(uint256 callerSeed, uint256 recipientSeed, uint256 k, uint256 deadline) internal view returns (Trade memory x) {
        x.k = k % 2;
        x.caller = actors[callerSeed % actors.length];
        x.recipient = actors[recipientSeed % actors.length];
        x.bystander = _bystander(x.caller, x.recipient);
        x.deadline = bound(deadline, block.timestamp - 1, block.timestamp + 1);
        bool pro;
        (x.bps, pro) = router.feeBpsOf(x.caller);
    }

    function _curveNet(uint256 k, uint256 gross) internal view returns (uint256) {
        return gross - (gross * curves[k].feeBps()) / 10_000 - (gross * curves[k].creatorTaxBps()) / 10_000;
    }

    function buy(uint256 payerSeed, uint256 recipientSeed, uint256 k, uint256 value, uint256 min, uint256 deadline) external {
        Trade memory x = _trade(payerSeed, recipientSeed, k, deadline);
        x.amount = bound(value, 0, payerSeed % 16 == 1 ? 6 ether : 0.25 ether);
        x.min = bound(min, 0, 1e9 ether);
        if (payerSeed % 4 != 0 && x.amount != 0) {
            // Mostly well-formed buys: a minimum at or under the curve's own quote. One call in four keeps raw values.
            (uint256 q, uint256 t) = curves[x.k].getReserves();
            uint256 net = _curveNet(x.k, x.amount - (x.amount * x.bps) / 10_000);
            x.min = bound(min, 1, (net * t) / (q + net) + 1);
            x.deadline = block.timestamp;
        }
        vm.deal(x.caller, x.caller.balance + x.amount);
        {
            (uint256 bps, bool pro) = router.feeBpsOf(x.caller);
            bool isPro = !pass.broken() && pass.pro(x.caller);
            if (bps != (isPro ? router.proFeeBps() : router.feeBps()) || pro != isPro) ghostWrongRate++;
        }
        Snap memory b = _snap(x.k, x.caller, x.recipient, x.bystander);

        vm.prank(x.caller);
        uint256 out = router.buy{value: x.amount}(address(curves[x.k]), address(coins[x.k]), x.min, x.recipient, x.deadline);

        buys++;
        _checkBuy(x, b, out);
        _checkBystander(x.k, x.bystander, b);
    }

    /// @dev A second entry for each trade, so trades are a third of the calls.
    function buyAgain(uint256 payerSeed, uint256 recipientSeed, uint256 k, uint256 value, uint256 min, uint256 deadline) external {
        this.buy(payerSeed, recipientSeed, k, value, min, deadline);
    }

    function sellAgain(uint256 sellerSeed, uint256 recipientSeed, uint256 k, uint256 amount, uint256 min, uint256 approveExtra, uint256 deadline)
        external
    {
        this.sell(sellerSeed, recipientSeed, k, amount, min, approveExtra, deadline);
    }

    function _checkBuy(Trade memory x, Snap memory b, uint256 out) internal {
        if (x.deadline < block.timestamp) ghostLateTrade++;
        uint256 spent = address(curves[x.k]).balance - b.curveEth;
        uint256 feePaid = treasury.balance - b.treasuryEth;
        uint256 quoteIn = x.amount - (x.amount * x.bps) / 10_000;
        if (spent < quoteIn) partialBuys++;
        // The payer may also be the recipient; ETH is only ever the payer's.
        uint256 paid = b.payerEth - x.caller.balance;
        if (paid != spent + feePaid) ghostEthLost++;
        if (address(router).balance != b.routerEth) ghostEthLost++;
        if (feePaid * 10_000 > paid * x.bps || feePaid > (x.amount * x.bps) / 10_000) ghostFeeOverRate++;
        if (coins[x.k].balanceOf(x.recipient) - b.recipientTokens != out || out == 0) ghostBelowMin++;
        if (spent * x.min > quoteIn * out) ghostBelowMin++;
        if (coins[x.k].balanceOf(address(router)) != b.routerTokens) ghostInexactPull++;
    }

    function sell(uint256 sellerSeed, uint256 recipientSeed, uint256 k, uint256 amount, uint256 min, uint256 approveExtra, uint256 deadline)
        external
    {
        bool raw = sellerSeed % 4 == 0;
        // Start from a wallet that holds the coin, so most sells have something to sell.
        for (uint256 i = 0; i < actors.length; i++) {
            if (coins[k % 2].balanceOf(actors[(sellerSeed % actors.length + i) % actors.length]) != 0) {
                sellerSeed = sellerSeed % actors.length + i;
                break;
            }
        }
        Trade memory x = _trade(sellerSeed, recipientSeed, k, deadline);
        x.amount = bound(amount, 0, coins[x.k].balanceOf(x.caller));
        x.min = bound(min, 0, 1 ether);
        if (!raw && x.amount != 0) {
            (uint256 q, uint256 t) = curves[x.k].getReserves();
            uint256 net = _curveNet(x.k, (x.amount * q) / (t + x.amount));
            x.min = bound(min, 1, net - (net * x.bps) / 10_000 + 1);
            x.deadline = block.timestamp;
        }
        x.allowance = x.amount + bound(approveExtra, 0, 3);
        vm.prank(x.caller);
        coins[x.k].approve(address(router), x.allowance);
        Snap memory b = _snap(x.k, x.caller, x.recipient, x.bystander);

        vm.prank(x.caller);
        uint256 out = router.sell(address(curves[x.k]), address(coins[x.k]), x.amount, x.min, x.recipient, x.deadline);

        sells++;
        _checkSell(x, b, out);
        _checkBystander(x.k, x.bystander, b);
    }

    function _checkSell(Trade memory x, Snap memory b, uint256 out) internal {
        if (x.deadline < block.timestamp) ghostLateTrade++;
        uint256 gross = b.curveEth - address(curves[x.k]).balance;
        uint256 feePaid = treasury.balance - b.treasuryEth;
        if (feePaid != (gross * x.bps) / 10_000) ghostFeeOverRate++;
        if (x.recipient.balance - b.recipientEth != out || out != gross - feePaid) ghostEthLost++;
        if (address(router).balance != b.routerEth) ghostEthLost++;
        if (out < x.min || out == 0) ghostBelowMin++;
        if (b.payerTokens - coins[x.k].balanceOf(x.caller) != x.amount) ghostInexactPull++;
        if (coins[x.k].allowance(x.caller, address(router)) != x.allowance - x.amount) ghostInexactPull++;
        if (coins[x.k].allowance(address(router), address(curves[x.k])) != 0) ghostInexactPull++;
        if (coins[x.k].balanceOf(address(router)) != b.routerTokens) ghostInexactPull++;
        if (x.recipient != x.caller && coins[x.k].balanceOf(x.recipient) != b.recipientTokens) ghostBystanderMoved++;
    }

    function forceSend(uint256 amount) external {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(this), amount);
        new ForceSender{value: amount}().boom(payable(address(router)));
        ghostForced += amount;
    }

    function strayToken(uint256 seed, uint256 k, uint256 amount) external {
        k = k % 2;
        address who = actors[seed % actors.length];
        amount = bound(amount, 0, coins[k].balanceOf(who));
        vm.prank(who);
        coins[k].transfer(address(router), amount);
        ghostStray[k] += amount;
    }

    function sweep(uint256 seed) external {
        uint256 before = treasury.balance;
        vm.prank(actors[seed % actors.length]);
        router.sweep();
        sweeps++;
        if (treasury.balance - before != ghostForced) ghostSweepTookMore++;
        ghostForced = 0;
    }

    function sweepToken(uint256 seed, uint256 k) external {
        k = k % 2;
        uint256 before = coins[k].balanceOf(treasury);
        vm.prank(actors[seed % actors.length]);
        router.sweepToken(address(coins[k]));
        if (coins[k].balanceOf(treasury) - before != ghostStray[k]) ghostSweepTookMore++;
        ghostStray[k] = 0;
    }

    function setPro(uint256 seed, bool yes) external {
        pass.setPro(actors[seed % actors.length], yes);
    }

    function breakPass(bool yes) external {
        pass.setBroken(yes);
        if (yes) {
            (uint256 bps, bool pro) = router.feeBpsOf(actors[0]);
            if (pro || bps != router.feeBps()) ghostWrongRate++;
        }
    }

    function warp(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 0, 1 days));
    }

    function coin(uint256 k) external view returns (MockCoin) {
        return coins[k];
    }

    function curve(uint256 k) external view returns (MockPonsCurve) {
        return curves[k];
    }
}

contract RouterInvariantTest is Test {
    WeepholeRouter router;
    MockPass pass;
    RouterHandler handler;
    address treasury = makeAddr("treasury");

    function setUp() public {
        vm.warp(1_700_000_000);
        pass = new MockPass();
        router = new WeepholeRouter(treasury, address(pass), 50, 30);
        handler = new RouterHandler(router, pass, treasury);
        targetContract(address(handler));
        // Only the actions: the handler's getters would otherwise take most of the calls. Trades are listed twice.
        bytes4[] memory actions = new bytes4[](12);
        actions[0] = RouterHandler.buy.selector;
        actions[1] = RouterHandler.sell.selector;
        actions[2] = RouterHandler.forceSend.selector;
        actions[3] = RouterHandler.strayToken.selector;
        actions[4] = RouterHandler.sweep.selector;
        actions[5] = RouterHandler.sweepToken.selector;
        actions[6] = RouterHandler.setPro.selector;
        actions[7] = RouterHandler.breakPass.selector;
        actions[8] = RouterHandler.warp.selector;
        actions[9] = RouterHandler.relaunch.selector;
        actions[10] = RouterHandler.buyAgain.selector;
        actions[11] = RouterHandler.sellAgain.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
    }

    /// R-1: between calls the router holds only what was force-sent or mis-sent to it, nothing of a trade.
    function invariant_R1_holdsNothing() public view {
        assertEq(address(router).balance, handler.ghostForced());
        for (uint256 k = 0; k < 2; k++) {
            assertEq(handler.coin(k).balanceOf(address(router)), handler.ghostStray(k));
            assertEq(handler.coin(k).allowance(address(router), address(handler.curve(k))), 0);
        }
    }

    /// R-2: the fee of a trade never exceeds the caller's rate on what the trade really moved.
    function invariant_R2_feeWithinRate() public view {
        assertEq(handler.ghostFeeOverRate(), 0);
    }

    /// R-3: every wei of a trade is accounted for: curve, treasury, payer or recipient.
    function invariant_R3_ethConserved() public view {
        assertEq(handler.ghostEthLost(), 0);
    }

    /// R-4: a trade that succeeds met its minimum, measured from balances.
    function invariant_R4_minimumMet() public view {
        assertEq(handler.ghostBelowMin(), 0);
    }

    /// R-5: a sell moves exactly the amount named, and no allowance is left for a curve.
    function invariant_R5_exactPull() public view {
        assertEq(handler.ghostInexactPull(), 0);
    }

    /// R-6: a trade never changes the balances or the allowance of a wallet that is not its caller or recipient.
    function invariant_R6_bystandersUntouched() public view {
        assertEq(handler.ghostBystanderMoved(), 0);
    }

    /// R-7: the treasury, the Pass contract and both rates never change; the rate applied is the caller's.
    function invariant_R7_configFixed() public view {
        assertEq(router.treasury(), treasury);
        assertEq(address(router.pass()), address(pass));
        assertEq(router.feeBps(), 50);
        assertEq(router.proFeeBps(), 30);
        assertEq(handler.ghostWrongRate(), 0);
    }

    /// R-8: no trade succeeds after its deadline.
    function invariant_R8_deadline() public view {
        assertEq(handler.ghostLateTrade(), 0);
    }

    /// R-10: a sweep sends exactly the stray balance to the treasury.
    function invariant_R10_sweepOnlyStrays() public view {
        assertEq(handler.ghostSweepTookMore(), 0);
    }

    /// The run is only worth something if trades go through: printed with `forge test -vv`.
    function afterInvariant() public view {
        console2.log("buys", handler.buys(), "partial fills", handler.partialBuys());
        console2.log("sells", handler.sells(), "sweeps", handler.sweeps());
        console2.log("coins launched", handler.launches());
    }
}
