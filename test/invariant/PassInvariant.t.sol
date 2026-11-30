// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {WeepholePass} from "../../src/WeepholePass.sol";
import {MockFeed} from "../mocks/MockFeed.sol";

contract PassHandler is Test {
    WeepholePass public pass;
    MockFeed public feed;
    address public owner;
    address public treasury;
    address[] public actors;

    uint256 public ghostForced; // P-1
    uint256 public ghostBadDelta; // P-2
    uint256 public ghostBadRounding; // P-3
    mapping(address => uint64) public ghostExpiry; // P-4
    uint256 public ghostExpiryDecreased;
    uint256 public ghostBadExpiry; // P-5
    uint256 public ghostBuyWithBadFeed; // P-6
    uint256 public ghostOverMax; // P-7
    uint256 public ghostBadPriceChange; // P-8
    uint256 public ghostLastPriceChange;
    uint256 public buys;

    constructor(WeepholePass pass_, MockFeed feed_, address owner_, address treasury_) {
        pass = pass_;
        feed = feed_;
        owner = owner_;
        treasury = treasury_;
        for (uint256 i = 0; i < 5; i++) actors.push(makeAddr(string(abi.encodePacked("buyer", vm.toString(i)))));
    }

    function buy(uint256 payerSeed, uint256 benSeed, uint8 periods, uint256 maxWei, uint256 value) external {
        address payer = actors[payerSeed % actors.length];
        address ben = actors[benSeed % actors.length];
        periods = uint8(bound(periods, 0, 13));
        if (benSeed % 4 != 0) {
            // Mostly well-formed buys sized from the live quote; one call in four keeps raw amounts.
            periods = uint8(bound(periods, 1, 12));
            try pass.quote(periods) returns (uint256 q) {
                maxWei = bound(maxWei, q, q * 2 + 1);
                value = bound(value, q, q * 3 + 1);
            } catch {}
        }
        value = bound(value, 0, 200 ether);
        maxWei = bound(maxWei, 0, 200 ether);
        vm.deal(payer, value);

        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        bool feedOk = answer > 0 && updatedAt != 0 && updatedAt <= block.timestamp
            && block.timestamp - updatedAt <= pass.MAX_STALENESS();
        uint256 price = pass.priceUsd8();
        uint256 old = pass.expiry(ben);
        uint256 tBefore = treasury.balance;
        uint256 forcedBefore = address(pass).balance;

        vm.prank(payer);
        pass.buy{value: value}(ben, periods, maxWei); // a revert discards this call; metrics count it
        {
            buys++;
            if (!feedOk) ghostBuyWithBadFeed++;
            uint256 cost = treasury.balance - tBefore;
            uint256 target = price * periods * 1e18;
            if (cost * uint256(answer) < target || (cost - 1) * uint256(answer) >= target) ghostBadRounding++;
            if (payer.balance != value - cost) ghostBadDelta++;
            if (address(pass).balance != forcedBefore) ghostBadDelta++;
            if (cost > maxWei) ghostOverMax++;
            uint256 start = old > block.timestamp ? old : block.timestamp;
            if (pass.expiry(ben) != start + uint256(periods) * 30 days) ghostBadExpiry++;
        }
    }

    function setFeedFresh(int256 answer, uint256 age) external {
        feed.set(int256(bound(uint256(answer), 1e8, 1e13)), block.timestamp - bound(age, 0, 26 hours));
    }

    function setFeedBad(int256 answer, uint256 age, uint8 mode) external {
        mode = uint8(bound(mode, 0, 4));
        if (mode == 0) {
            feed.setMissing(true);
        } else if (mode == 1) {
            feed.set(0, block.timestamp);
        } else if (mode == 2) {
            feed.set(-int256(bound(uint256(answer), 1, 1e12)), block.timestamp);
        } else if (mode == 3) {
            feed.set(int256(bound(uint256(answer), 1e8, 1e13)), 0);
        } else if (mode == 4) {
            feed.set(int256(bound(uint256(answer), 1e8, 1e13)), block.timestamp - bound(age, 26 hours + 1, 30 days));
        } else {
            feed.set(int256(bound(uint256(answer), 1e8, 1e13)), block.timestamp - bound(age, 0, 26 hours));
        }
    }

    function setPrice(uint256 newPrice) external {
        newPrice = bound(newPrice, 1e8, 100e8);
        uint256 old = pass.priceUsd8();
        vm.prank(owner);
        try pass.setPrice(newPrice) {
            if (newPrice < 5e8 || newPrice > 50e8) ghostBadPriceChange++;
            if (newPrice * 2 < old || newPrice > old * 2) ghostBadPriceChange++;
            if (ghostLastPriceChange != 0 && block.timestamp < ghostLastPriceChange + 7 days) ghostBadPriceChange++;
            ghostLastPriceChange = block.timestamp;
        } catch {}
    }

    function strangerSetsPrice(uint256 seed, uint256 newPrice) external {
        vm.prank(actors[seed % actors.length]);
        try pass.setPrice(bound(newPrice, 5e8, 50e8)) {
            ghostBadPriceChange++;
        } catch {}
    }

    function forceSend(uint256 amount) external {
        amount = bound(amount, 1, 5 ether);
        vm.deal(address(pass), address(pass).balance + amount);
        ghostForced += amount;
    }

    function sweep(uint256 seed) external {
        vm.prank(actors[seed % actors.length]);
        pass.sweep();
        ghostForced = 0;
    }

    function warp(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 0, 40 hours));
    }

    function checkExpiries() external {
        for (uint256 i = 0; i < actors.length; i++) {
            uint64 e = pass.expiry(actors[i]);
            if (e < ghostExpiry[actors[i]]) ghostExpiryDecreased++;
            ghostExpiry[actors[i]] = e;
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }
}

contract PassInvariantTest is Test {
    WeepholePass pass;
    MockFeed feed;
    PassHandler h;
    address treasury;

    function setUp() public {
        vm.warp(1_800_000_000);
        address owner = makeAddr("owner");
        treasury = makeAddr("treasury");
        feed = new MockFeed(8, 1_666_70000000);
        pass = new WeepholePass(owner, treasury, address(feed));
        h = new PassHandler(pass, feed, owner, treasury);
        targetContract(address(h));
    }

    /// The handler's success paths are reachable (the harness is not vacuous).
    function test_handlerReachesSuccessPaths() public {
        h.buy(0, 1, 3, 1 ether, 2 ether);
        assertEq(h.buys(), 1);
        assertTrue(pass.isPro(h.actors(1)));
        h.setPrice(20e8);
        assertEq(pass.priceUsd8(), 20e8);
        h.forceSend(1 ether);
        h.sweep(0);
        assertEq(address(pass).balance, 0);
        invariant_P1_balanceIsOnlyForceSent();
        invariant_P2_exactDeltas();
        invariant_P3_roundingUpByAtMostOneWei();
        invariant_P5_expiryFormula();
    }

    /// P-1
    function invariant_P1_balanceIsOnlyForceSent() public view {
        assertEq(address(pass).balance, h.ghostForced());
    }

    /// P-2
    function invariant_P2_exactDeltas() public view {
        assertEq(h.ghostBadDelta(), 0);
    }

    /// P-3
    function invariant_P3_roundingUpByAtMostOneWei() public view {
        assertEq(h.ghostBadRounding(), 0);
    }

    /// P-4
    function invariant_P4_expiryNeverDecreases() public {
        h.checkExpiries();
        assertEq(h.ghostExpiryDecreased(), 0);
    }

    /// P-5
    function invariant_P5_expiryFormula() public view {
        assertEq(h.ghostBadExpiry(), 0);
    }

    /// P-6
    function invariant_P6_noBuyOnBadFeed() public view {
        assertEq(h.ghostBuyWithBadFeed(), 0);
    }

    /// P-7
    function invariant_P7_neverOverMaxWei() public view {
        assertEq(h.ghostOverMax(), 0);
    }

    /// P-8
    function invariant_P8_priceRules() public view {
        assertEq(h.ghostBadPriceChange(), 0);
        assertGe(pass.priceUsd8(), 5e8);
        assertLe(pass.priceUsd8(), 50e8);
    }

    /// P-10
    function invariant_P10_treasuryAndFeedFixed() public view {
        assertEq(pass.treasury(), treasury);
        assertEq(address(pass.ethUsdFeed()), address(feed));
    }
}
