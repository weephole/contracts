// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {WeepholeFeed} from "../src/WeepholeFeed.sol";
import {WeepholePass} from "../src/WeepholePass.sol";

contract WeepholeFeedTest is Test {
    WeepholeFeed feed;
    WeepholePass pass;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address buyer = makeAddr("buyer");

    int256 constant HYPE_USD = 71_89010000; // $71.8901, a HyperCore oracle price of HYPE

    function setUp() public {
        vm.warp(1_800_000_000);
        feed = new WeepholeFeed(owner, keeper, "HYPE / USD");
        pass = new WeepholePass(owner, treasury, address(feed));
        vm.deal(buyer, 100 ether);
    }

    function test_constructor() public view {
        assertEq(feed.owner(), owner);
        assertEq(feed.keeper(), keeper);
        assertEq(feed.decimals(), 8);
        assertEq(feed.description(), "HYPE / USD");
        (uint80 r, int256 a, uint256 s, uint256 u, uint80 ar) = feed.latestRoundData();
        assertEq(r, 0);
        assertEq(a, 0);
        assertEq(s, 0);
        assertEq(u, 0);
        assertEq(ar, 0);
    }

    function test_constructor_zeroKeeper() public {
        vm.expectRevert(WeepholeFeed.ZeroAddress.selector);
        new WeepholeFeed(owner, address(0), "HYPE / USD");
    }

    function test_push_onlyKeeper(address who) public {
        vm.assume(who != keeper);
        vm.prank(who);
        vm.expectRevert(WeepholeFeed.NotKeeper.selector);
        feed.push(HYPE_USD);
    }

    function test_push_refusesNonPositive(int256 answer) public {
        answer = bound(answer, type(int256).min, 0);
        vm.prank(keeper);
        vm.expectRevert(WeepholeFeed.BadAnswer.selector);
        feed.push(answer);
    }

    function test_push_datesWithTheBlock() public {
        vm.expectEmit(true, true, false, true, address(feed));
        emit WeepholeFeed.AnswerUpdated(HYPE_USD, 1, block.timestamp);
        vm.prank(keeper);
        feed.push(HYPE_USD);
        (uint80 r, int256 a, uint256 s, uint256 u, uint80 ar) = feed.latestRoundData();
        assertEq(r, 1);
        assertEq(a, HYPE_USD);
        assertEq(s, block.timestamp);
        assertEq(u, block.timestamp);
        assertEq(ar, 1);
        vm.warp(block.timestamp + 600);
        vm.prank(keeper);
        feed.push(HYPE_USD + 1);
        (r, a,, u,) = feed.latestRoundData();
        assertEq(r, 2);
        assertEq(a, HYPE_USD + 1);
        assertEq(u, block.timestamp);
    }

    function test_setKeeper() public {
        address next = makeAddr("next");
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, makeAddr("anyone")));
        feed.setKeeper(next);
        vm.prank(owner);
        vm.expectRevert(WeepholeFeed.ZeroAddress.selector);
        feed.setKeeper(address(0));
        vm.prank(owner);
        feed.setKeeper(next);
        assertEq(feed.keeper(), next);
        vm.prank(keeper);
        vm.expectRevert(WeepholeFeed.NotKeeper.selector);
        feed.push(HYPE_USD);
        vm.prank(next);
        feed.push(HYPE_USD);
    }

    function test_renounceOwnership_disabled() public {
        vm.prank(owner);
        vm.expectRevert(WeepholeFeed.RenounceDisabled.selector);
        feed.renounceOwnership();
        assertEq(feed.owner(), owner);
    }

    // ------------------------------------------------------------ with the pass

    function test_pass_refusesBeforeTheFirstPush() public {
        vm.expectRevert(WeepholePass.BadPrice.selector);
        pass.quote(1);
    }

    function test_pass_quotesAndSellsInHype() public {
        vm.prank(keeper);
        feed.push(HYPE_USD);
        uint256 cost = pass.quote(1);
        // $15 at $71.8901 a coin, rounded up: about 0.2087 of the coin
        assertEq(cost, (uint256(15e8) * 1e18 + uint256(HYPE_USD) - 1) / uint256(HYPE_USD));
        assertApproxEqAbs(cost, 0.2086518 ether, 0.0000001 ether);
        uint256 before = treasury.balance;
        vm.prank(buyer);
        pass.buy{value: cost}(buyer, 1, cost);
        assertEq(treasury.balance - before, cost);
        assertEq(pass.expiry(buyer), block.timestamp + 30 days);
        assertEq(address(pass).balance, 0);
    }

    function test_pass_refusesAStaleKeeper() public {
        vm.prank(keeper);
        feed.push(HYPE_USD);
        vm.warp(block.timestamp + 26 hours + 1);
        vm.expectRevert(WeepholePass.StalePrice.selector);
        pass.quote(1);
        vm.prank(keeper);
        feed.push(HYPE_USD);
        assertGt(pass.quote(1), 0);
    }
}
