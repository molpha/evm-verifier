// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";

contract VerifierVerifyTest is VerifierTestBase {
    using LibSecp256k1 for LibSecp256k1.Point;

    function test_verify_acceptsThresholdSignature() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(1_700_000_000));

        _assertVerifyOk(verifier, update, schnorr);
    }

    function test_verify_acceptsMoreSignersThanThreshold() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, 5, bytes32("job"), bytes32("value"), _ms(1_700_000_001));

        _assertVerifyOk(verifier, update, schnorr);
    }

    function test_verify_acceptsHistoricalRegistryVersionAfterNodeSetChanges() public {
        _addNodes(verifier, 4);
        // Sign inside the grace window relative to the upcoming retirement timestamp.
        (IVerifier.AttestationPayload memory historicalUpdate, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("historical"), bytes32("value"), _ms(block.timestamp + 30));
        uint256 historicalVersion = verifier.getRegistryVersion();

        _appendNode(verifier, 5);
        _removeNode(verifier, 0);

        assertTrue(verifier.getRegistryVersion() > historicalVersion);
        assertEq(historicalUpdate.registryVersion, historicalVersion);
        _assertVerifyOk(verifier, historicalUpdate, schnorr);
    }

    /// @dev Committee selection is not part of verification: any quorum of live nodes verifies,
    ///      including one that sits entirely in the top slots.
    function test_verify_acceptsAnyQuorumOfLiveNodes() public {
        _addNodes(verifier, 8);
        IVerifier.AttestationPayload memory update = _payload(3, bytes32("any quorum"), _ms(1_700_000_003));

        uint256[3][4] memory quorums = [[uint256(5), 6, 7], [uint256(0), 3, 7], [uint256(2), 4, 6], [uint256(0), 1, 2]];
        for (uint256 i; i < quorums.length; ++i) {
            uint256 bitmap =
                (uint256(1) << quorums[i][0]) | (uint256(1) << quorums[i][1]) | (uint256(1) << quorums[i][2]);
            IVerifier.Attestation memory att = MolphaSigLib.buildAttestationWithBitmap(secrets, pubkeys, update, bitmap);
            (bool ok, uint8 code) = verifier.verify(att, 0);
            assertTrue(ok, "quorum must verify");
            assertEq(code, VerifyCodes.R_OK);
        }
    }

    function test_verify_acceptsAQuorumLargerThanAnyOldSelectionGroup() public {
        _addNodes(verifier, 8);
        IVerifier.AttestationPayload memory update = _payload(2, bytes32("wide"), _ms(1_700_000_004));
        // 2 required, all 8 sign: more than the 2 + buffer the old selection would have allowed.
        IVerifier.Attestation memory att = MolphaSigLib.buildAttestationWithBitmap(secrets, pubkeys, update, 0xff);
        (bool ok, uint8 code) = verifier.verify(att, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function _payload(uint8 required, bytes32 sourceId, uint64 timestamp)
        internal
        view
        returns (IVerifier.AttestationPayload memory)
    {
        return IVerifier.AttestationPayload({
            sourceId: sourceId,
            registryVersion: uint32(verifier.getRegistryVersion()),
            signaturesRequired: required,
            value: bytes32("value"),
            timestamp: timestamp
        });
    }

    function test_verify_returnsFalseForTamperedSignature() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(1_700_000_005));
        schnorr.signature = bytes32(uint256(schnorr.signature) ^ 1);

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseForOutOfRangeSignatureScalar() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(1_700_000_006));
        schnorr.signature = bytes32(LibSecp256k1.Q());

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseForNonCanonicalSignatureScalarSPlusQ() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(1_700_000_006));
        schnorr.signature = bytes32(uint256(1) + LibSecp256k1.Q());

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseWhenSignedMessageFieldsAreTampered() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(1_700_000_007));

        bytes32 originalSourceId = update.sourceId;

        IVerifier.AttestationPayload memory tamperedSourceId = update;
        tamperedSourceId.sourceId = bytes32("other source");
        _assertVerifyFails(verifier, tamperedSourceId, schnorr, VerifyCodes.R_BAD_SIGNATURE);

        IVerifier.AttestationPayload memory tamperedValue = update;
        tamperedValue.sourceId = originalSourceId;
        tamperedValue.value = bytes32("other value");
        _assertVerifyFails(verifier, tamperedValue, schnorr, VerifyCodes.R_BAD_SIGNATURE);

        IVerifier.AttestationPayload memory tamperedTimestamp = update;
        tamperedTimestamp.sourceId = originalSourceId;
        tamperedTimestamp.timestamp += 1;
        _assertVerifyFails(verifier, tamperedTimestamp, schnorr, VerifyCodes.R_BAD_SIGNATURE);

        IVerifier.AttestationPayload memory tamperedThreshold = update;
        tamperedThreshold.sourceId = originalSourceId;
        tamperedThreshold.signaturesRequired -= 1;
        _assertVerifyFails(verifier, tamperedThreshold, schnorr, VerifyCodes.R_BAD_SIGNATURE);
    }

    function test_verify_returnsFalseForTamperedSignerBitmapWithinTheRegistry() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(1_700_000_008));

        uint256 removedBit = schnorr.signersBitmap & (~schnorr.signersBitmap + 1);
        uint256 addedBit;
        for (uint256 position; position < 5; ++position) {
            uint256 candidate = uint256(1) << position;
            if (schnorr.signersBitmap & candidate == 0) {
                addedBit = candidate;
                break;
            }
        }
        schnorr.signersBitmap = (schnorr.signersBitmap ^ removedBit) | addedBit;

        // Still a quorum of live nodes, but not the set that signed.
        _assertVerifyFails(verifier, update, schnorr, VerifyCodes.R_BAD_SIGNATURE);
    }

    function test_verify_returnsFalseForInvalidRegistryVersion() public {
        bytes32 sourceId = bytes32("job");
        IVerifier.AttestationPayload memory update = IVerifier.AttestationPayload({
            sourceId: sourceId, registryVersion: 1, signaturesRequired: 1, value: bytes32("value"), timestamp: 1
        });
        IVerifier.SchnorrSignature memory schnorr;

        _assertVerifyFails(verifier, update, schnorr, VerifyCodes.R_MALFORMED);
    }

    function test_verify_returnsFalseWhenRegistryHasNoNodes() public {
        bytes32 sourceId = bytes32("job");
        IVerifier.AttestationPayload memory update = IVerifier.AttestationPayload({
            sourceId: sourceId, registryVersion: 0, signaturesRequired: 1, value: bytes32("value"), timestamp: 1
        });
        IVerifier.SchnorrSignature memory schnorr =
            IVerifier.SchnorrSignature({signature: bytes32(uint256(1)), commitment: address(1), signersBitmap: 1});

        _assertVerifyFails(verifier, update, schnorr, VerifyCodes.R_BAD_QUORUM);
    }

    function test_verify_returnsFalseForZeroSignaturesRequired() public {
        _addNodes(verifier, 1);
        bytes32 sourceId = bytes32("job");
        IVerifier.AttestationPayload memory update = IVerifier.AttestationPayload({
            sourceId: sourceId,
            registryVersion: uint32(verifier.getRegistryVersion()),
            signaturesRequired: 0,
            value: bytes32("value"),
            timestamp: 1
        });
        IVerifier.SchnorrSignature memory schnorr;

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseForZeroSignersBitmap() public {
        _addNodes(verifier, 3);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("job"), bytes32("value"), _ms(block.timestamp));
        schnorr.signersBitmap = 0;

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseForZeroSignature() public {
        _addNodes(verifier, 3);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("job"), bytes32("value"), _ms(block.timestamp));
        schnorr.signature = 0;

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseForZeroCommitment() public {
        _addNodes(verifier, 3);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("job"), bytes32("value"), _ms(block.timestamp));
        schnorr.commitment = address(0);

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseWhenSignerCountIsBelowThreshold() public {
        _addNodes(verifier, 5);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(block.timestamp));
        schnorr.signersBitmap &= schnorr.signersBitmap - 1;

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_returnsFalseWhenThresholdExceedsNodeCount() public {
        _addNodes(verifier, 2);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("job"), bytes32("value"), _ms(block.timestamp));
        update.signaturesRequired = 3;

        _assertVerifyFails(verifier, update, schnorr);
    }

    /// @dev A set bit past the last slot names no node: it reads as the zero point and is the
    ///      bitmap's only bound check.
    function test_verify_returnsBadQuorumForABitPastTheLastSlot() public {
        _addNodes(verifier, 6);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("job"), bytes32("value"), _ms(block.timestamp));

        schnorr.signersBitmap |= uint256(1) << 255;
        _assertVerifyFails(verifier, update, schnorr, VerifyCodes.R_BAD_QUORUM);

        schnorr.signersBitmap = (schnorr.signersBitmap ^ (uint256(1) << 255)) | (uint256(1) << 6);
        _assertVerifyFails(verifier, update, schnorr, VerifyCodes.R_BAD_QUORUM);
    }

    /// @dev A removed node's slot is a hole. A signature that included it before the removal
    ///      cannot be replayed against a version where the slot is empty.
    function test_verify_returnsBadQuorumForABitOnAHole() public {
        _addNodes(verifier, 6);
        _removeNodeMirrored(verifier, 2);

        IVerifier.AttestationPayload memory update = _payload(3, bytes32("hole"), _ms(1_700_000_020));
        // The bitmap names slots 0, 2 and 4, but slot 2 is empty. The signature is not even looked at.
        IVerifier.SchnorrSignature memory schnorr =
            IVerifier.SchnorrSignature({signature: bytes32(uint256(1)), commitment: address(1), signersBitmap: 0x15});
        _assertVerifyFails(verifier, update, schnorr, VerifyCodes.R_BAD_QUORUM);

        // The live nodes around the hole keep their slots and still verify.
        IVerifier.Attestation memory att = MolphaSigLib.buildAttestationWithBitmap(secrets, pubkeys, update, 0x1b);
        (bool ok, uint8 code) = verifier.verify(att, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function test_verify_holeInTheMiddleOfTheSignerSetStaysRejectedAfterRefill() public {
        _addNodes(verifier, 4);
        _removeNode(verifier, 1);
        IVerifier.AttestationPayload memory before_ = _payload(3, bytes32("refill"), _ms(1_700_000_021));
        IVerifier.SchnorrSignature memory withHole =
            IVerifier.SchnorrSignature({signature: bytes32(uint256(1)), commitment: address(1), signersBitmap: 0xb});
        _assertVerifyFails(verifier, before_, withHole, VerifyCodes.R_BAD_QUORUM);

        // A new node takes slot 1. The old version still has the hole.
        _appendNode(verifier, 77);
        _assertVerifyFails(verifier, before_, withHole, VerifyCodes.R_BAD_QUORUM);
    }

    function test_verify_returnsFalseWhenCoalitionAggregatesToInfinity() public {
        uint256 secret = _secret(1);
        LibSecp256k1.Point memory pubkey = LibSecp256k1.mulAffine(LibSecp256k1.G(), secret);
        bytes memory compressed = LibSecp256k1.compress(pubkey);
        verifier.addNode(compressed, _proofOfPossession(address(verifier), compressed, secret));

        uint256 negatedSecret = LibSecp256k1.Q() - secret;
        LibSecp256k1.Point memory negatedPubkey = LibSecp256k1.Point({x: pubkey.x, y: LibSecp256k1.fieldP() - pubkey.y});
        bytes memory negatedCompressed = LibSecp256k1.compress(negatedPubkey);
        verifier.addNode(negatedCompressed, _proofOfPossession(address(verifier), negatedCompressed, negatedSecret));

        bytes32 sourceId = bytes32("infinity");
        IVerifier.AttestationPayload memory update = IVerifier.AttestationPayload({
            sourceId: sourceId,
            registryVersion: uint32(verifier.getRegistryVersion()),
            signaturesRequired: 2,
            value: bytes32("value"),
            timestamp: _ms(1_700_000_009)
        });
        IVerifier.SchnorrSignature memory schnorr =
            IVerifier.SchnorrSignature({signature: bytes32(uint256(1)), commitment: address(1), signersBitmap: 3});

        _assertVerifyFails(verifier, update, schnorr);
    }

    function test_verify_bitmapBoundaries_firstNodeLastProviderAndEveryNodePlusProvider() public {
        _addNodes(verifier, 64);
        _appendProvider(verifier, 191, 191);

        bytes32 edgeSourceId = bytes32("bitmap edge");
        IVerifier.AttestationPayload memory edgeUpdate = IVerifier.AttestationPayload({
            sourceId: edgeSourceId,
            registryVersion: uint32(verifier.getRegistryVersion()),
            signaturesRequired: 1,
            value: bytes32("edge value"),
            timestamp: _ms(1_700_000_010)
        });

        uint256 edgeBitmap = uint256(1) | (uint256(1) << 255);
        (uint256 x, uint256 y, uint256 z) =
            LibSecp256k1.addAffinePointToXYZ(pubkeys[0].x, pubkeys[0].y, 1, pubkeys[255].x, pubkeys[255].y);
        LibSecp256k1.Point memory edgeAggregate = LibSecp256k1.toAffineModexpXYZ(x, y, z);
        uint256 edgeSecret = addmod(secrets[0], secrets[255], LibSecp256k1.Q());
        (bytes32 edgeSignature, address edgeCommitment) =
            MolphaSigLib.sign(edgeAggregate, edgeSecret, _message(edgeUpdate, edgeBitmap), 0);
        IVerifier.SchnorrSignature memory edgeSchnorr = IVerifier.SchnorrSignature({
            signature: edgeSignature, commitment: edgeCommitment, signersBitmap: edgeBitmap
        });

        _assertVerifyOk(verifier, edgeUpdate, edgeSchnorr);

        // Every node and the highest provider sign. An attestation carries at most one provider bit,
        // so 65 signers is the most it can name, and the threshold may ask for all of them.
        uint256 everyNodeAndOneProvider = uint256(type(uint64).max) | (uint256(1) << 255);
        IVerifier.Attestation memory full = _signedWithBitmap(
            verifier, 65, everyNodeAndOneProvider, bytes32("bitmap full"), bytes32("full value"), _ms(1_700_000_011)
        );
        (bool ok, uint8 code) = verifier.verify(full, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);

        // 65 bits set: a threshold of 66 is out of reach.
        full.payload.signaturesRequired = 66;
        (ok, code) = verifier.verify(full, 0);
        assertFalse(ok);
        assertEq(code, VerifyCodes.R_MALFORMED);

        // A second provider bit is refused, though the threshold would be met.
        full.payload.signaturesRequired = 65;
        full.signature.signersBitmap = everyNodeAndOneProvider | (uint256(1) << 100);
        (ok, code) = verifier.verify(full, 0);
        assertFalse(ok);
        assertEq(code, VerifyCodes.R_BAD_QUORUM);

        // The full word names every provider slot, and the reserved hole at bit 64.
        full.signature.signersBitmap = type(uint256).max;
        (ok, code) = verifier.verify(full, 0);
        assertFalse(ok);
        assertEq(code, VerifyCodes.R_BAD_QUORUM);
    }

    function test_verify_maxAgeZeroSkipsFreshness() public {
        _addNodes(verifier, 5);
        uint64 ts = 1_700_000_030;
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("freshness-skip"), bytes32("value"), _ms(ts));

        vm.warp(ts + 1_000_000);
        _assertVerifyOk(verifier, update, schnorr, 0);
    }

    function test_verify_acceptsUpdateWithinMaxAge() public {
        _addNodes(verifier, 5);
        uint64 ts = 1_700_000_031;
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("freshness-ok"), bytes32("value"), _ms(ts));

        vm.warp(ts + 100);
        _assertVerifyOk(verifier, update, schnorr, 3600);
    }

    function test_verify_returnsStaleWhenOlderThanMaxAge() public {
        _addNodes(verifier, 5);
        uint64 ts = 1_700_000_032;
        uint64 maxAge = 3600;
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("freshness-stale"), bytes32("value"), _ms(ts));

        vm.warp(ts + maxAge + 1);
        _assertVerifyFails(verifier, update, schnorr, maxAge, VerifyCodes.R_STALE);
    }

    function test_verify_returnsMalformedForFutureTimestamp() public {
        _addNodes(verifier, 5);
        uint64 ts = 1_700_000_033;
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("freshness-future"), bytes32("value"), _ms(ts));

        vm.warp(ts - 1);
        _assertVerifyFails(verifier, update, schnorr, 3600, VerifyCodes.R_MALFORMED);
    }

    function testFuzz_verifyAcceptsAnyValidQuorum(
        bytes32 sourceId,
        bytes32 value,
        uint64 timestamp,
        uint8 thresholdSeed,
        uint8 signerCountSeed
    ) public {
        _addNodes(verifier, 8);
        uint256 threshold = bound(thresholdSeed, 1, 8);
        uint256 signerCount = bound(signerCountSeed, threshold, 8);

        // Current version has no upper bound; only require ts >= activatesAt.
        uint64 ts = uint64(bound(timestamp, block.timestamp * 1000, type(uint64).max));

        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, threshold, signerCount, sourceId, value, ts);

        _assertVerifyOk(verifier, update, schnorr);
    }

    function test_verify_returnsNotYetActiveWhenTimestampBeforeActivatesAt() public {
        _addNodes(verifier, 3);
        uint256 version = verifier.getRegistryVersion();
        uint64 activatesAtTs = uint64(verifier.activatesAt(version));
        assertTrue(activatesAtTs > 0);

        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("not-yet"), bytes32("value"), _ms(activatesAtTs - 1));

        _assertVerifyFails(verifier, update, schnorr, VerifyCodes.R_NOT_YET_ACTIVE);
    }

    function test_verify_acceptsRetiredVersionInsideGraceWindow() public {
        _addNodes(verifier, 4);
        uint64 ts = uint64(block.timestamp + 30);
        (IVerifier.AttestationPayload memory historicalUpdate, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("grace-ok"), bytes32("value"), _ms(ts));
        uint256 historicalVersion = verifier.getRegistryVersion();

        // Same-block retirement: window is [activatesAt, activatesAt + PREVIOUS_GRACE].
        _appendNode(verifier, 99);
        assertEq(verifier.retiredAt(historicalVersion), block.timestamp);
        assertTrue(ts <= block.timestamp + PREVIOUS_GRACE);

        _assertVerifyOk(verifier, historicalUpdate, schnorr);
    }

    function test_verify_returnsVersionExpiredOutsideGraceWindow() public {
        _addNodes(verifier, 4);
        // Far enough past activation that same-block retirement leaves it outside grace.
        uint64 ts = uint64(block.timestamp + PREVIOUS_GRACE + 1);
        (IVerifier.AttestationPayload memory historicalUpdate, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("expired"), bytes32("value"), _ms(ts));
        uint256 historicalVersion = verifier.getRegistryVersion();

        _appendNode(verifier, 99);
        assertTrue(ts > verifier.retiredAt(historicalVersion) + PREVIOUS_GRACE);

        _assertVerifyFails(verifier, historicalUpdate, schnorr, VerifyCodes.R_VERSION_EXPIRED);
    }

    function test_verify_currentVersionHasNoUpperBound() public {
        _addNodes(verifier, 3);
        uint64 farFuture = uint64(block.timestamp + 365 days);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 2, bytes32("current-unbounded"), bytes32("value"), _ms(farFuture));

        _assertVerifyOk(verifier, update, schnorr);
    }

    // ---- timestamp is unix milliseconds; clock checks run on ts / 1000 ----

    function test_verify_subSecondPrecisionDoesNotChangeFreshness() public {
        _addNodes(verifier, 5);
        uint64 sec = 1_700_000_040;
        vm.warp(sec + 10);
        for (uint64 offset = 0; offset < 1000; offset += 333) {
            (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
                _buildVerifyCall(verifier, 3, bytes32("same-window"), bytes32("value"), _ms(sec) + offset);
            _assertVerifyOk(verifier, update, schnorr, 3600);
        }
    }

    function test_verify_timestampWithinTheCurrentSecondIsNotFuture() public {
        _addNodes(verifier, 5);
        vm.warp(1_700_000_050);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("edge-ok"), bytes32("value"), _ms(block.timestamp) + 999);
        _assertVerifyOk(verifier, update, schnorr, 60);
    }

    function test_verify_timestampInTheNextSecondIsFuture() public {
        _addNodes(verifier, 5);
        vm.warp(1_700_000_051);
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("edge-future"), bytes32("value"), _ms(block.timestamp + 1));
        _assertVerifyFails(verifier, update, schnorr, 60, VerifyCodes.R_MALFORMED);
    }

    function test_verify_maxAgeBoundaryIsInclusiveInWholeSeconds() public {
        _addNodes(verifier, 5);
        uint64 sec = 1_700_000_060;
        uint64 maxAge = 100;
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(verifier, 3, bytes32("edge-age"), bytes32("value"), _ms(sec) + 999);

        vm.warp(sec + maxAge);
        _assertVerifyOk(verifier, update, schnorr, maxAge);
        vm.warp(sec + maxAge + 1);
        _assertVerifyFails(verifier, update, schnorr, maxAge, VerifyCodes.R_STALE);
    }

    function test_verify_notYetActiveBoundaryIsTheActivationSecond() public {
        _addNodes(verifier, 3);
        uint64 activatesAtTs = uint64(verifier.activatesAt(verifier.getRegistryVersion()));

        (IVerifier.AttestationPayload memory early, IVerifier.SchnorrSignature memory earlySig) =
            _buildVerifyCall(verifier, 2, bytes32("edge-before"), bytes32("value"), _ms(activatesAtTs) - 1);
        _assertVerifyFails(verifier, early, earlySig, VerifyCodes.R_NOT_YET_ACTIVE);

        (IVerifier.AttestationPayload memory on, IVerifier.SchnorrSignature memory onSig) =
            _buildVerifyCall(verifier, 2, bytes32("edge-on"), bytes32("value"), _ms(activatesAtTs));
        _assertVerifyOk(verifier, on, onSig);
    }
}
