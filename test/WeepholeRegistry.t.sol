// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {WeepholeRegistry} from "../src/WeepholeRegistry.sol";

contract WeepholeRegistryTest is Test {
    WeepholeRegistry reg;
    address owner = makeAddr("owner");
    address attester = makeAddr("attester");
    address stranger = makeAddr("stranger");
    address nextAttester = makeAddr("nextAttester");

    bytes32 constant P1 = keccak256("weephole:project:p1");
    bytes32 constant P2 = keccak256("weephole:project:p2");
    bytes32 constant SUBJ = keccak256("subject");
    bytes32 constant REPORT = keccak256("card"); // keccak, not sha256: a precompile call would consume vm.prank

    function setUp() public {
        vm.warp(1_800_000_000);
        reg = new WeepholeRegistry(owner, attester);
    }

    function _attest(bytes32 p, uint40 scanTime) internal returns (uint256) {
        vm.prank(attester);
        return reg.attest(p, SUBJ, REPORT, 72, 64, 8_500, 1, scanTime);
    }

    // ---------------------------------------------------------------- constructor

    function test_renounceOwnership_disabled() public {
        vm.prank(owner);
        vm.expectRevert(WeepholeRegistry.RenounceDisabled.selector);
        reg.renounceOwnership();
        assertEq(reg.owner(), owner);
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(WeepholeRegistry.RenounceDisabled.selector);
        reg.renounceOwnership();
    }

    function test_constructor_setsRoles() public view {
        assertEq(reg.owner(), owner);
        assertEq(reg.attester(), attester);
        assertEq(reg.count(), 0);
    }

    function test_constructor_revertsZeroAttester() public {
        vm.expectRevert(WeepholeRegistry.ZeroAddress.selector);
        new WeepholeRegistry(owner, address(0));
    }

    // ---------------------------------------------------------------- attest

    function test_attest_storesAllFields() public {
        uint40 t = uint40(block.timestamp - 60);
        vm.expectEmit(true, true, false, true);
        emit WeepholeRegistry.Attested(0, P1, SUBJ, REPORT, 72, 64, 8_500, 1, t);
        uint256 id = _attest(P1, t);
        assertEq(id, 0);
        WeepholeRegistry.Attestation memory a = reg.get(0);
        assertEq(a.projectId, P1);
        assertEq(a.subjectHash, SUBJ);
        assertEq(a.reportHash, REPORT);
        assertEq(a.securityScore, 72);
        assertEq(a.repoScore, 64);
        assertEq(a.coverageBps, 8_500);
        assertEq(a.scannerVersion, 1);
        assertEq(a.scanTime, t);
        assertEq(a.attestedAt, uint40(block.timestamp));
        assertFalse(a.revoked);
        (uint256 lid, WeepholeRegistry.Attestation memory l) = reg.latest(P1);
        assertEq(lid, 0);
        assertEq(l.scanTime, t);
        assertEq(reg.count(), 1);
    }

    function test_attest_NotAttester_stranger() public {
        vm.prank(stranger);
        vm.expectRevert(WeepholeRegistry.NotAttester.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 1);
    }

    function test_attest_NotAttester_owner() public {
        vm.prank(owner);
        vm.expectRevert(WeepholeRegistry.NotAttester.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 1);
    }

    function test_attest_NotAttester_whenDisabled() public {
        vm.prank(owner);
        reg.disableAttester();
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.NotAttester.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 1);
        vm.prank(address(0));
        vm.expectRevert(WeepholeRegistry.NotAttester.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 1);
    }

    function test_attest_ZeroField_each() public {
        vm.startPrank(attester);
        vm.expectRevert(WeepholeRegistry.ZeroField.selector);
        reg.attest(bytes32(0), SUBJ, REPORT, 1, 1, 1, 1, 1);
        vm.expectRevert(WeepholeRegistry.ZeroField.selector);
        reg.attest(P1, bytes32(0), REPORT, 1, 1, 1, 1, 1);
        vm.expectRevert(WeepholeRegistry.ZeroField.selector);
        reg.attest(P1, SUBJ, bytes32(0), 1, 1, 1, 1, 1);
        vm.stopPrank();
    }

    function test_attest_ScoreOutOfRange_security() public {
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.ScoreOutOfRange.selector);
        reg.attest(P1, SUBJ, REPORT, 101, 1, 1, 1, 1);
    }

    function test_attest_ScoreOutOfRange_repo101() public {
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.ScoreOutOfRange.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 101, 1, 1, 1);
    }

    function test_attest_ScoreOutOfRange_repo254() public {
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.ScoreOutOfRange.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 254, 1, 1, 1);
    }

    function test_attest_repo255MeansNoRepo() public {
        vm.prank(attester);
        reg.attest(P1, SUBJ, REPORT, 100, 255, 10_000, 1, 1);
        assertEq(reg.get(0).repoScore, 255);
    }

    function testFuzz_attest_ranges(uint8 sec, uint8 repo, uint16 cov) public {
        bool ok = sec <= 100 && (repo <= 100 || repo == 255) && cov <= 10_000;
        vm.prank(attester);
        if (!ok) vm.expectRevert();
        reg.attest(P1, SUBJ, REPORT, sec, repo, cov, 1, 1);
    }

    function test_attest_CoverageOutOfRange() public {
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.CoverageOutOfRange.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 10_001, 1, 1);
    }

    function test_attest_ScanInFuture() public {
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.ScanInFuture.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, uint40(block.timestamp + 1));
    }

    function test_attest_scanAtBlockTimeAllowed() public {
        _attest(P1, uint40(block.timestamp));
        assertEq(reg.count(), 1);
    }

    function test_attest_StaleScan_equal() public {
        _attest(P1, 1000);
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.StaleScan.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 1000);
    }

    function test_attest_StaleScan_older() public {
        _attest(P1, 1000);
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.StaleScan.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 999);
    }

    function test_attest_StaleScan_afterRevokeStillChecked() public {
        _attest(P1, 1000);
        vm.prank(owner);
        reg.revoke(0, 2);
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.StaleScan.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 900);
    }

    function test_attest_projectsIndependent() public {
        _attest(P1, 1000);
        _attest(P2, 500);
        (uint256 id1,) = reg.latest(P1);
        (uint256 id2,) = reg.latest(P2);
        assertEq(id1, 0);
        assertEq(id2, 1);
    }

    function test_attest_newerBecomesLatest() public {
        _attest(P1, 1000);
        _attest(P1, 2000);
        (uint256 id, WeepholeRegistry.Attestation memory a) = reg.latest(P1);
        assertEq(id, 1);
        assertEq(a.scanTime, 2000);
    }

    // ---------------------------------------------------------------- revoke

    function test_revoke_byAttester() public {
        _attest(P1, 1000);
        vm.expectEmit(true, true, false, true);
        emit WeepholeRegistry.Revoked(0, P1, 1);
        vm.prank(attester);
        reg.revoke(0, 1);
        assertTrue(reg.get(0).revoked);
    }

    function test_revoke_byOwner() public {
        _attest(P1, 1000);
        vm.prank(owner);
        reg.revoke(0, 3);
        assertTrue(reg.get(0).revoked);
    }

    function test_revoke_NotAttesterOrOwner() public {
        _attest(P1, 1000);
        vm.prank(stranger);
        vm.expectRevert(WeepholeRegistry.NotAttesterOrOwner.selector);
        reg.revoke(0, 1);
    }

    function test_revoke_disabledAttesterCannot() public {
        _attest(P1, 1000);
        vm.prank(owner);
        reg.disableAttester();
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.NotAttesterOrOwner.selector);
        reg.revoke(0, 1);
    }

    function test_revoke_UnknownAttestation() public {
        vm.prank(owner);
        vm.expectRevert(WeepholeRegistry.UnknownAttestation.selector);
        reg.revoke(0, 1);
    }

    function test_revoke_AlreadyRevoked() public {
        _attest(P1, 1000);
        vm.startPrank(owner);
        reg.revoke(0, 1);
        vm.expectRevert(WeepholeRegistry.AlreadyRevoked.selector);
        reg.revoke(0, 1);
        vm.stopPrank();
    }

    /// R-8: revoke writes exactly one storage slot (the packed word holding `revoked`), nothing else.
    function test_revoke_writesOnlyTheFlag_R8() public {
        _attest(P1, 1000);
        _attest(P1, 2000);
        _attest(P2, 1500);
        WeepholeRegistry.Attestation memory before = reg.get(1);
        (uint256 latestBefore,) = reg.latest(P1);
        vm.record();
        vm.prank(owner);
        reg.revoke(1, 2);
        (, bytes32[] memory writes) = vm.accesses(address(reg));
        assertEq(writes.length, 1, "exactly one slot written");
        // Array data starts at keccak256(slot of _attestations); each record is 4 slots; flags live in slot 3.
        bytes32 base = keccak256(abi.encode(uint256(2)));
        assertEq(writes[0], bytes32(uint256(base) + 1 * 4 + 3), "written slot is the flag word of record 1");
        WeepholeRegistry.Attestation memory afterRec = reg.get(1);
        assertEq(afterRec.projectId, before.projectId);
        assertEq(afterRec.subjectHash, before.subjectHash);
        assertEq(afterRec.reportHash, before.reportHash);
        assertEq(afterRec.securityScore, before.securityScore);
        assertEq(afterRec.repoScore, before.repoScore);
        assertEq(afterRec.coverageBps, before.coverageBps);
        assertEq(afterRec.scannerVersion, before.scannerVersion);
        assertEq(afterRec.scanTime, before.scanTime);
        assertEq(afterRec.attestedAt, before.attestedAt);
        assertTrue(afterRec.revoked);
        assertFalse(reg.get(0).revoked);
        assertFalse(reg.get(2).revoked);
        (uint256 latestAfter, WeepholeRegistry.Attestation memory l) = reg.latest(P1);
        assertEq(latestAfter, latestBefore, "latest unchanged by revoke");
        assertTrue(l.revoked, "latest returns the revoked record");
        assertEq(reg.count(), 3);
    }

    // ---------------------------------------------------------------- views

    function test_get_UnknownAttestation() public {
        vm.expectRevert(WeepholeRegistry.UnknownAttestation.selector);
        reg.get(0);
    }

    function test_latest_NoAttestation() public {
        vm.expectRevert(WeepholeRegistry.NoAttestation.selector);
        reg.latest(P1);
    }

    // ---------------------------------------------------------------- attester rotation

    function test_propose_onlyOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        reg.proposeAttester(nextAttester);
    }

    function test_propose_ZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(WeepholeRegistry.ZeroAddress.selector);
        reg.proposeAttester(address(0));
    }

    function test_rotation_respectsDelay() public {
        vm.expectEmit(true, false, false, true);
        emit WeepholeRegistry.AttesterProposed(nextAttester, uint40(block.timestamp + 48 hours));
        vm.prank(owner);
        reg.proposeAttester(nextAttester);
        assertEq(reg.pendingAttester(), nextAttester);
        assertEq(reg.pendingAttesterAt(), uint40(block.timestamp + 48 hours));

        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert(WeepholeRegistry.TooEarly.selector);
        reg.acceptAttester();
        assertEq(reg.attester(), attester);

        vm.warp(block.timestamp + 1);
        vm.expectEmit(true, true, false, false);
        emit WeepholeRegistry.AttesterChanged(attester, nextAttester);
        vm.prank(stranger); // anyone completes it
        reg.acceptAttester();
        assertEq(reg.attester(), nextAttester);
        assertEq(reg.pendingAttester(), address(0));
        assertEq(reg.pendingAttesterAt(), 0);
    }

    function test_accept_TooEarly_whenNothingPending() public {
        vm.expectRevert(WeepholeRegistry.TooEarly.selector);
        reg.acceptAttester();
    }

    function test_oldAttesterWorksUntilAccepted() public {
        vm.prank(owner);
        reg.proposeAttester(nextAttester);
        _attest(P1, 1000);
        vm.warp(block.timestamp + 48 hours);
        reg.acceptAttester();
        vm.prank(attester);
        vm.expectRevert(WeepholeRegistry.NotAttester.selector);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 2000);
        vm.prank(nextAttester);
        reg.attest(P1, SUBJ, REPORT, 1, 1, 1, 1, 2000);
        assertEq(reg.count(), 2);
    }

    function test_reproposeResetsDelay() public {
        vm.prank(owner);
        reg.proposeAttester(nextAttester);
        vm.warp(block.timestamp + 47 hours);
        vm.prank(owner);
        reg.proposeAttester(stranger);
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(WeepholeRegistry.TooEarly.selector);
        reg.acceptAttester();
    }

    function test_disable_onlyOwner() public {
        vm.prank(attester);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attester));
        reg.disableAttester();
    }

    function test_disable_stopsAndClearsPending() public {
        vm.prank(owner);
        reg.proposeAttester(nextAttester);
        _attest(P1, 1000);
        vm.expectEmit(true, false, false, false);
        emit WeepholeRegistry.AttesterDisabled(attester);
        vm.prank(owner);
        reg.disableAttester();
        assertEq(reg.attester(), address(0));
        assertEq(reg.pendingAttester(), address(0));
        vm.warp(block.timestamp + 3 days);
        vm.expectRevert(WeepholeRegistry.TooEarly.selector);
        reg.acceptAttester();
        // stored data untouched
        assertEq(reg.count(), 1);
        assertEq(reg.get(0).scanTime, 1000);
    }

    function test_recoverAfterDisable() public {
        vm.startPrank(owner);
        reg.disableAttester();
        reg.proposeAttester(nextAttester);
        vm.stopPrank();
        vm.warp(block.timestamp + 48 hours);
        reg.acceptAttester();
        assertEq(reg.attester(), nextAttester);
    }

    // ---------------------------------------------------------------- ownership

    function test_ownership_twoStep() public {
        vm.prank(owner);
        reg.transferOwnership(stranger);
        assertEq(reg.owner(), owner);
        vm.prank(stranger);
        reg.acceptOwnership();
        assertEq(reg.owner(), stranger);
    }

    // ---------------------------------------------------------------- R-7

    function test_noPlainEth_R7() public {
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = address(reg).call{value: 1}("");
        assertFalse(ok, "plain transfer refused");
        vm.prank(stranger);
        (ok,) = address(reg).call{value: 1}(abi.encodeWithSignature("count()"));
        assertFalse(ok, "non-payable view refuses value");
        vm.prank(attester);
        vm.deal(attester, 1 ether);
        (ok,) = address(reg).call{value: 1}(
            abi.encodeCall(WeepholeRegistry.attest, (P1, SUBJ, REPORT, 1, 1, 1, 1, 1))
        );
        assertFalse(ok, "attest refuses value");
        assertEq(address(reg).balance, 0);
    }
}
