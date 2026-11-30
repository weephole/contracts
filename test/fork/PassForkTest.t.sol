// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {WeepholePass, AggregatorV3Interface} from "../../src/WeepholePass.sol";

/// @notice `quote` and `buy` against the live Chainlink ETH/USD feed on Robinhood Chain 4663.
///         Run: forge test --match-contract PassForkTest --fork-url https://robinhood.api.pocket.network
contract PassForkTest is Test {
    address constant FEED = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    WeepholePass pass;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address buyer = makeAddr("buyer");

    function setUp() public {
        assertEq(block.chainid, 4663, "fork must be Robinhood Chain 4663");
        pass = new WeepholePass(owner, treasury, FEED);
    }

    function test_fork_feedIsEthUsd8Decimals() public view {
        assertEq(AggregatorV3Interface(FEED).decimals(), 8);
        (bool ok, bytes memory ret) = FEED.staticcall(abi.encodeWithSignature("description()"));
        assertTrue(ok);
        assertEq(abi.decode(ret, (string)), "ETH / USD");
    }

    function test_fork_quoteMatchesLiveFeed() public view {
        (, int256 answer,, uint256 updatedAt,) = AggregatorV3Interface(FEED).latestRoundData();
        console2.log("ETH/USD answer (8 decimals)", uint256(answer));
        console2.log("age of round (s)", block.timestamp - updatedAt);
        assertGt(answer, 100e8, "ETH above $100");
        assertLt(answer, 100_000e8, "ETH below $100k");
        assertLe(block.timestamp - updatedAt, 26 hours, "round fresh");
        for (uint8 p = 1; p <= 12; p++) {
            uint256 q = pass.quote(p);
            uint256 target = 15e8 * uint256(p) * 1e18;
            assertGe(q * uint256(answer), target);
            assertLt((q - 1) * uint256(answer), target);
        }
        console2.log("quote(1) wei", pass.quote(1));
    }

    function test_fork_buyForwardsToTreasury() public {
        uint256 q = pass.quote(1);
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        pass.buy{value: 1 ether}(buyer, 1, q);
        assertEq(treasury.balance, q);
        assertEq(buyer.balance, 1 ether - q);
        assertEq(address(pass).balance, 0);
        assertTrue(pass.isPro(buyer));
    }

    function test_fork_staleAfter26h() public {
        (,,, uint256 updatedAt,) = AggregatorV3Interface(FEED).latestRoundData();
        vm.warp(updatedAt + 26 hours + 1);
        vm.expectRevert(WeepholePass.StalePrice.selector);
        pass.quote(1);
    }
}
