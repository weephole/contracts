// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {WeepholeRegistry} from "../../src/WeepholeRegistry.sol";

contract RegistryHandler is Test {
    WeepholeRegistry public reg;
    address public owner;
    address[] public actors;
    bytes32[] public projects;

    // ghosts
    WeepholeRegistry.Attestation[] internal _ghost;
    uint256 public ghostAttestOk;
    uint256 public ghostUnauthorizedOk; // R-1: successful attest by a non-attester
    uint256 public ghostBadRevokeTransition; // R-2: revoked went true -> false, or more than one flag flipped
    mapping(bytes32 => uint40) public ghostMaxScan;
    mapping(bytes32 => bool) public ghostHas;
    address public ghostAttester;
    uint256 public ghostIllegalAttesterChange; // R-6
    uint256 public ghostForced;
    uint256 public ghostEthAccepted; // R-7

    constructor(WeepholeRegistry reg_, address owner_, address attester_) {
        reg = reg_;
        owner = owner_;
        ghostAttester = attester_;
        actors.push(attester_);
        actors.push(owner_);
        for (uint256 i = 0; i < 4; i++) actors.push(makeAddr(string(abi.encodePacked("actor", vm.toString(i)))));
        for (uint256 i = 0; i < 4; i++) projects.push(keccak256(abi.encodePacked("weephole:project:", i)));
    }

    function _actor(uint256 seed) internal view returns (address) {
        // Bias toward whoever is the attester right now.
        if (seed % 4 != 0 && reg.attester() != address(0)) return reg.attester();
        return actors[seed % actors.length];
    }

    function _scanTime(bytes32 p, uint40 dt, bool forward) internal view returns (uint40) {
        if (!forward) return uint40(bound(dt, 0, block.timestamp + 10));
        uint40 base = ghostMaxScan[p];
        uint40 room = uint40(block.timestamp) > base ? uint40(block.timestamp) - base : 0;
        return room == 0 ? base : base + 1 + uint40(bound(dt, 0, room - 1));
    }

    function attest(uint256 callerSeed, uint256 projectSeed, uint8 sec, uint8 repo, uint16 cov, uint40 dt, bool forward)
        external
    {
        address caller = _actor(callerSeed);
        bytes32 p = projects[projectSeed % projects.length];
        uint40 scanTime = _scanTime(p, dt, forward || callerSeed % 4 != 0);
        if (projectSeed % 5 != 0) {
            // Mostly valid fields, so success paths are common; one call in five keeps raw (often invalid) values.
            sec = uint8(bound(sec, 0, 100));
            repo = repo % 7 == 0 ? 255 : uint8(bound(repo, 0, 100));
            cov = uint16(bound(cov, 0, 10_000));
        }
        address current = reg.attester();
        uint256 before = reg.count();
        vm.prank(caller);
        // A revert discards this call; the metrics table counts it, so successes = calls - reverts.
        uint256 id = reg.attest(p, keccak256(abi.encode(dt, sec)), keccak256(abi.encode(cov)), sec, repo, cov, 7, scanTime);
        if (caller != current || current == address(0) || id != before) ghostUnauthorizedOk++;
        ghostAttestOk++;
        _ghost.push(reg.get(id));
        ghostHas[p] = true;
        // The greatest scanTime seen for p, kept independently of R-4's ordering rule (A9 review).
        if (scanTime > ghostMaxScan[p]) ghostMaxScan[p] = scanTime;
    }

    function revoke(uint256 callerSeed, uint256 idSeed, uint8 reason) external {
        uint256 n = reg.count();
        if (n == 0) return;
        uint256 id = idSeed % n;
        bool wasRevoked = reg.get(id).revoked;
        vm.prank(_actor(callerSeed));
        reg.revoke(id, reason);
        if (wasRevoked) ghostBadRevokeTransition++;
        _ghost[id].revoked = true;
    }

    function proposeAttester(uint256 seed) external {
        vm.prank(owner);
        try reg.proposeAttester(actors[seed % actors.length]) {} catch {}
    }

    function acceptAttester(uint256 callerSeed) external {
        address pending = reg.pendingAttester();
        uint40 at = reg.pendingAttesterAt();
        vm.prank(actors[callerSeed % actors.length]);
        reg.acceptAttester();
        if (pending == address(0) || block.timestamp < at) ghostIllegalAttesterChange++;
        ghostAttester = pending;
    }

    function disableAttester(uint256 seed) external {
        if (seed % 8 != 0) return; // rare: a disabled attester blocks every attest until a rotation completes
        vm.prank(owner);
        reg.disableAttester();
        ghostAttester = address(0);
    }

    function strangerTriesAdmin(uint256 seed) external {
        address s = actors[2 + (seed % 4)];
        vm.startPrank(s);
        try reg.proposeAttester(s) {
            ghostIllegalAttesterChange++;
        } catch {}
        try reg.disableAttester() {
            ghostIllegalAttesterChange++;
        } catch {}
        vm.stopPrank();
    }

    function sendEth(uint256 amount) external {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(reg).call{value: amount}("");
        if (ok) ghostEthAccepted++;
    }

    function forceSend(uint256 amount) external {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(reg), address(reg).balance + amount);
        ghostForced += amount;
    }

    function warp(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 0, 3 days));
    }

    function ghostCount() external view returns (uint256) {
        return _ghost.length;
    }

    function ghostAt(uint256 i) external view returns (WeepholeRegistry.Attestation memory) {
        return _ghost[i];
    }

    function projectCount() external view returns (uint256) {
        return projects.length;
    }
}

contract RegistryInvariantTest is Test {
    WeepholeRegistry reg;
    RegistryHandler h;

    function setUp() public {
        vm.warp(1_800_000_000);
        address owner = makeAddr("owner");
        address attester = makeAddr("attester");
        reg = new WeepholeRegistry(owner, attester);
        h = new RegistryHandler(reg, owner, attester);
        targetContract(address(h));
    }

    /// The handler's success paths are reachable (the harness is not vacuous).
    function test_handlerReachesSuccessPaths() public {
        h.attest(0, 0, 50, 50, 5000, 10, true);
        h.attest(0, 0, 60, 255, 6000, 10, true);
        assertEq(reg.count(), 2);
        h.revoke(1, 0, 1); // owner revokes
        assertTrue(reg.get(0).revoked);
        h.proposeAttester(3);
        h.warp(3 days);
        h.acceptAttester(0);
        assertEq(reg.attester(), h.actors(3));
        invariant_R1_onlyAttesterAdds();
        invariant_R2_recordsImmutableExceptRevoke();
        invariant_R3_R4_latestAndOrdering();
        invariant_R6_attesterTransitions();
    }

    /// R-1
    function invariant_R1_onlyAttesterAdds() public view {
        assertEq(reg.count(), h.ghostAttestOk());
        assertEq(h.ghostUnauthorizedOk(), 0);
    }

    /// R-2
    function invariant_R2_recordsImmutableExceptRevoke() public view {
        assertEq(h.ghostBadRevokeTransition(), 0);
        uint256 n = reg.count();
        assertEq(n, h.ghostCount());
        for (uint256 i = 0; i < n; i++) {
            WeepholeRegistry.Attestation memory a = reg.get(i);
            WeepholeRegistry.Attestation memory g = h.ghostAt(i);
            assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(g)));
        }
    }

    /// R-3 and R-4
    function invariant_R3_R4_latestAndOrdering() public view {
        uint256 n = reg.count();
        for (uint256 pi = 0; pi < h.projectCount(); pi++) {
            bytes32 p = h.projects(pi);
            uint40 prev = 0;
            bool seen = false;
            uint256 lastId = 0;
            for (uint256 i = 0; i < n; i++) {
                WeepholeRegistry.Attestation memory a = reg.get(i);
                assertLe(a.scanTime, a.attestedAt, "R-4: scanTime never above block time at write");
                if (a.projectId != p) continue;
                if (seen) assertGt(a.scanTime, prev, "R-4: strictly increasing");
                prev = a.scanTime;
                seen = true;
                lastId = i;
            }
            if (seen) {
                (uint256 id, WeepholeRegistry.Attestation memory l) = reg.latest(p);
                assertEq(id, lastId);
                assertEq(l.scanTime, h.ghostMaxScan(p), "R-3: latest has the greatest scanTime");
            } else {
                assertFalse(h.ghostHas(p));
            }
        }
    }

    /// R-5
    function invariant_R5_ranges() public view {
        uint256 n = reg.count();
        for (uint256 i = 0; i < n; i++) {
            WeepholeRegistry.Attestation memory a = reg.get(i);
            assertLe(a.securityScore, 100);
            assertTrue(a.repoScore <= 100 || a.repoScore == 255);
            assertLe(a.coverageBps, 10_000);
        }
    }

    /// R-6
    function invariant_R6_attesterTransitions() public view {
        assertEq(h.ghostIllegalAttesterChange(), 0);
        assertEq(reg.attester(), h.ghostAttester());
    }

    /// R-7
    function invariant_R7_noEth() public view {
        assertEq(h.ghostEthAccepted(), 0);
        assertEq(address(reg).balance, h.ghostForced());
    }
}
