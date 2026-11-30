// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title WeepholeRegistry
/// @notice One attestation per released scan of a verified project (08-contract-spec section 2).
///         Holds no funds. A stored record never changes except its `revoked` flag, false to true.
contract WeepholeRegistry is Ownable2Step {
    struct Attestation {
        bytes32 projectId; // keccak256("weephole:project:" || project uuid)
        bytes32 subjectHash; // repo commit, site hash or contract hash, combined
        bytes32 reportHash; // sha256 of the canonical public card JSON
        uint8 securityScore; // 0..100
        uint8 repoScore; // 0..100, or 255 when the project has no repo
        uint16 coverageBps; // 0..10000
        uint32 scannerVersion;
        uint40 scanTime; // unix seconds, when the scan finished
        uint40 attestedAt; // block.timestamp at write
        bool revoked;
    }

    uint40 public constant ATTESTER_DELAY = 48 hours;
    uint8 public constant NO_REPO = 255;

    Attestation[] private _attestations;
    mapping(bytes32 => uint256) private _latestPlusOne; // projectId -> id + 1 (0 = none)

    address public attester;
    address public pendingAttester;
    uint40 public pendingAttesterAt; // earliest time acceptAttester may run

    event Attested(
        uint256 indexed id,
        bytes32 indexed projectId,
        bytes32 subjectHash,
        bytes32 reportHash,
        uint8 securityScore,
        uint8 repoScore,
        uint16 coverageBps,
        uint32 scannerVersion,
        uint40 scanTime
    );
    event Revoked(uint256 indexed id, bytes32 indexed projectId, uint8 reason);
    event AttesterProposed(address indexed next, uint40 effectiveAt);
    event AttesterChanged(address indexed previous, address indexed next);
    event AttesterDisabled(address indexed previous);

    error NotAttester();
    error NotAttesterOrOwner();
    error ZeroField();
    error ScoreOutOfRange();
    error CoverageOutOfRange();
    error ScanInFuture();
    error StaleScan();
    error UnknownAttestation();
    error AlreadyRevoked();
    error ZeroAddress();
    error TooEarly();
    error RenounceDisabled();
    error NoAttestation();

    constructor(address initialOwner, address initialAttester) Ownable(initialOwner) {
        if (initialAttester == address(0)) revert ZeroAddress();
        attester = initialAttester;
        emit AttesterChanged(address(0), initialAttester);
    }

    // ------------------------------------------------------------------ writes

    function attest(
        bytes32 projectId,
        bytes32 subjectHash,
        bytes32 reportHash,
        uint8 securityScore,
        uint8 repoScore,
        uint16 coverageBps,
        uint32 scannerVersion,
        uint40 scanTime
    ) external returns (uint256 id) {
        address current = attester;
        if (current == address(0) || msg.sender != current) revert NotAttester();
        if (projectId == bytes32(0) || subjectHash == bytes32(0) || reportHash == bytes32(0)) revert ZeroField();
        if (securityScore > 100) revert ScoreOutOfRange();
        if (repoScore > 100 && repoScore != NO_REPO) revert ScoreOutOfRange();
        if (coverageBps > 10_000) revert CoverageOutOfRange();
        if (scanTime > block.timestamp) revert ScanInFuture();
        uint256 latestPlusOne = _latestPlusOne[projectId];
        if (latestPlusOne != 0 && scanTime <= _attestations[latestPlusOne - 1].scanTime) revert StaleScan();

        id = _attestations.length;
        _attestations.push(
            Attestation({
                projectId: projectId,
                subjectHash: subjectHash,
                reportHash: reportHash,
                securityScore: securityScore,
                repoScore: repoScore,
                coverageBps: coverageBps,
                scannerVersion: scannerVersion,
                scanTime: scanTime,
                // casting to uint40 cannot truncate: unix seconds fit in 40 bits until year 36812
                // forge-lint: disable-next-line(unsafe-typecast)
                attestedAt: uint40(block.timestamp),
                revoked: false
            })
        );
        _latestPlusOne[projectId] = id + 1;
        emit Attested(
            id, projectId, subjectHash, reportHash, securityScore, repoScore, coverageBps, scannerVersion, scanTime
        );
    }

    /// @param reason 1 superseded by a fix, 2 wrong input, 3 attester key compromised, 4 ownership lost
    ///        (documented, not enforced).
    function revoke(uint256 id, uint8 reason) external {
        if (msg.sender != owner() && (msg.sender != attester || attester == address(0))) revert NotAttesterOrOwner();
        if (id >= _attestations.length) revert UnknownAttestation();
        Attestation storage a = _attestations[id];
        if (a.revoked) revert AlreadyRevoked();
        a.revoked = true;
        emit Revoked(id, a.projectId, reason);
    }

    // ------------------------------------------------------------------ attester rotation

    function proposeAttester(address next) external onlyOwner {
        if (next == address(0)) revert ZeroAddress();
        // casting to uint40 cannot truncate: unix seconds fit in 40 bits until year 36812
        // forge-lint: disable-next-line(unsafe-typecast)
        uint40 effectiveAt = uint40(block.timestamp) + ATTESTER_DELAY;
        pendingAttester = next;
        pendingAttesterAt = effectiveAt;
        emit AttesterProposed(next, effectiveAt);
    }

    /// @notice Anyone completes a proposal once its delay has passed.
    function acceptAttester() external {
        address next = pendingAttester;
        if (next == address(0) || block.timestamp < pendingAttesterAt) revert TooEarly();
        address previous = attester;
        attester = next;
        pendingAttester = address(0);
        pendingAttesterAt = 0;
        emit AttesterChanged(previous, next);
    }

    /// @notice Stops new attestations at once (a leaked attester key). Touches no stored data.
    function disableAttester() external onlyOwner {
        address previous = attester;
        attester = address(0);
        pendingAttester = address(0);
        pendingAttesterAt = 0;
        emit AttesterDisabled(previous);
    }

    // ------------------------------------------------------------------ views

    function get(uint256 id) external view returns (Attestation memory) {
        if (id >= _attestations.length) revert UnknownAttestation();
        return _attestations[id];
    }

    /// @notice Newest attestation of a project, revoked or not (readers check `revoked`).
    function latest(bytes32 projectId) external view returns (uint256 id, Attestation memory a) {
        uint256 plusOne = _latestPlusOne[projectId];
        if (plusOne == 0) revert NoAttestation();
        id = plusOne - 1;
        a = _attestations[id];
    }

/// @notice Ownership cannot be renounced: without an owner nobody could disable or rotate a leaked attester or
    /// change the price (A9 review; 08 section 4 lists the owner powers and renouncing is not one of them).
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

        function count() external view returns (uint256) {
        return _attestations.length;
    }
}
