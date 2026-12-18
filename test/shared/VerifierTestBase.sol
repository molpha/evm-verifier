// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";
import {SSTORE2} from "solady/utils/SSTORE2.sol";

import {Verifier} from "../../src/Verifier.sol";
import {PubkeyBlobLib} from "../../src/libs/PubkeyBlobLib.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {KeysCommitmentLib} from "../../src/libs/KeysCommitmentLib.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";

abstract contract VerifierTestBase is Test {
    using LibSecp256k1 for LibSecp256k1.Point;
    using PubkeyBlobLib for bytes;

    error EmptySignerSet();
    error InsufficientSelectedSigners();

    bytes32 internal constant POP_DOMAIN = keccak256("MOLPHA_VERIFIER_V1");
    bytes32 internal constant MESSAGE_PREFIX = keccak256("MOLPHA_MESSAGE_V1");
    bytes32 internal constant TRANSITION_DOMAIN = keccak256("MOLPHA_REGISTRY_TRANSITION_V2");
    bytes32 internal constant PROVIDER_TRANSITION_DOMAIN = keccak256("MOLPHA_PROVIDER_TRANSITION_V1");
    bytes32 internal constant GENESIS_ROOT = keccak256("MOLPHA_REGISTRY_GENESIS_V1");
    uint8 internal constant NEVER = 0;
    uint8 internal constant ACTIVE = 1;
    uint8 internal constant RETIRED = 2;

    /// @dev Matches Foundry warps used across unit tests so `activatesAt` and signed
    ///      `timestamp` values share a coherent window.
    uint256 internal constant BASE_TIME = 1_700_000_000;

    /// @dev `timestamp` is unix milliseconds; chain clocks and `activatesAt` are seconds.
    ///      Tests state their unit explicitly: `_ms(secondsValue)` for an attestation timestamp.
    function _ms(uint256 secondsValue) internal pure returns (uint64) {
        return uint64(secondsValue * 1000);
    }
    uint256 internal constant PREVIOUS_GRACE = 60;

    /// @dev Bits 0..63 are nodes; provider slot `p` is bit and table index `64 + p`.
    uint256 internal constant NODE_SLOTS = 64;

    Verifier internal verifier;
    uint256[] internal secrets;
    LibSecp256k1.Point[] internal pubkeys;

    function setUp() public virtual {
        vm.warp(BASE_TIME);
        verifier = new Verifier(address(this));
    }

    function _secret(uint256 slot) internal pure returns (uint256) {
        return MolphaSigLib.testSecret(slot);
    }

    function _proofOfPossession(address verifierAddress, bytes memory compressedPubkey, uint256 secret)
        internal
        view
        returns (IVerifier.SchnorrProof memory proof)
    {
        proof = MolphaSigLib.proofOfPossession(verifierAddress, compressedPubkey, secret);
    }

    function _appendNode(Verifier target, uint256 slot) internal returns (address node) {
        uint256 secret = _secret(slot);
        LibSecp256k1.Point memory pubkey = LibSecp256k1.mulAffine(LibSecp256k1.G(), secret);
        bytes memory compressedPubkey = LibSecp256k1.compress(pubkey);

        secrets.push(secret);
        pubkeys.push(pubkey);
        target.addNode(compressedPubkey, _proofOfPossession(address(target), compressedPubkey, secret));
        node = pubkey.toAddress();
    }

    function _addNodes(Verifier target, uint256 count) internal {
        delete secrets;
        delete pubkeys;
        for (uint256 i; i < count; ++i) {
            _appendNode(target, i + 1);
        }
    }

    function _removeNode(Verifier target, uint256 index) internal {
        bytes memory blob = SSTORE2.read(target.getRegistryPointer());
        address node = blob.getNode(index).toAddress();
        target.removeNode(node, index);
    }

    /// @dev `_removeNode` plus the same removal applied to the local `secrets`/`pubkeys` mirrors:
    ///      the slot becomes a hole (the zero point) and trailing holes are dropped, exactly as the
    ///      verifier's blob does. `_buildVerifyCall` addresses keys by slot, so a test that signs
    ///      after a removal must keep the mirrors aligned or it will sign with the wrong keys.
    function _removeNodeMirrored(Verifier target, uint256 index) internal {
        _removeNode(target, index);

        delete pubkeys[index];
        delete secrets[index];
        while (pubkeys.length != 0 && pubkeys[pubkeys.length - 1].x | pubkeys[pubkeys.length - 1].y == 0) {
            pubkeys.pop();
            secrets.pop();
        }
    }

    /// @dev Deterministic provider key `n`, far from the node keys (`_secret(1..)`).
    function _providerSecret(uint256 n) internal pure returns (uint256) {
        return MolphaSigLib.testSecret(10_000 + n);
    }

    /// @dev Adds a provider in `slot` under `id`, keyed `_providerSecret(slot)`, and mirrors its key
    ///      at table index `64 + slot` (the gap up to it holes), so `_signedWithBitmap` can sign for it.
    function _appendProvider(Verifier target, uint256 slot, uint32 id) internal returns (address key) {
        return _appendProviderWithSecret(target, slot, id, _providerSecret(slot));
    }

    function _appendProviderWithSecret(Verifier target, uint256 slot, uint32 id, uint256 secret)
        internal
        returns (address key)
    {
        LibSecp256k1.Point memory pubkey = LibSecp256k1.mulAffine(LibSecp256k1.G(), secret);
        bytes memory compressed = LibSecp256k1.compress(pubkey);
        target.addProvider(
            slot, compressed, MolphaSigLib.providerProofOfPossession(address(target), compressed, secret), id
        );

        uint256 index = NODE_SLOTS + slot;
        while (pubkeys.length <= index) {
            pubkeys.push(LibSecp256k1.Point(0, 0));
            secrets.push(0);
        }
        pubkeys[index] = pubkey;
        secrets[index] = secret;
        key = pubkey.toAddress();
    }

    /// @dev Sign with exactly the mirrored keys of `bitmap`'s set bits, against the latest version.
    function _signedWithBitmap(
        Verifier target,
        uint256 signaturesRequired,
        uint256 bitmap,
        bytes32 sourceId,
        bytes32 value,
        uint64 timestamp
    ) internal view returns (IVerifier.Attestation memory) {
        IVerifier.AttestationPayload memory payload = IVerifier.AttestationPayload({
            value: value,
            sourceId: sourceId,
            registryVersion: uint32(target.getRegistryVersion()),
            signaturesRequired: uint8(signaturesRequired),
            timestamp: timestamp
        });
        return MolphaSigLib.buildAttestationWithBitmap(secrets, pubkeys, payload, bitmap);
    }

    function _message(IVerifier.AttestationPayload memory update, uint256 signersBitmap)
        internal
        pure
        returns (bytes32)
    {
        return MolphaSigLib.message(update, signersBitmap);
    }

    function _pickSignerIndices(uint256 bitmap, uint256 registeredNodes, uint256 count)
        internal
        pure
        returns (uint256[] memory indices)
    {
        return MolphaSigLib.pickSignerIndices(bitmap, registeredNodes, count);
    }

    function _sumPubkeys(uint256[] memory indices) internal view returns (LibSecp256k1.Point memory aggregate) {
        return MolphaSigLib.sumPubkeys(pubkeys, indices);
    }

    function _sumSecrets(uint256[] memory indices) internal view returns (uint256 aggregateSecret) {
        return MolphaSigLib.sumSecrets(secrets, indices);
    }

    function _buildVerifyCall(
        Verifier target,
        uint256 signaturesRequired,
        uint256 signerCount,
        bytes32 sourceId,
        bytes32 value,
        uint64 timestamp
    ) internal view returns (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) {
        update = IVerifier.AttestationPayload({
            sourceId: sourceId,
            registryVersion: uint32(target.getRegistryVersion()),
            signaturesRequired: uint8(signaturesRequired),
            value: value,
            timestamp: timestamp
        });

        // Any quorum of live nodes verifies: take the lowest `signerCount` live slots.
        uint256 registeredNodes = target.getTotalNodes();
        uint256[] memory indices = _pickSignerIndices(MolphaSigLib.liveBitmap(pubkeys), registeredNodes, signerCount);

        uint256 signersBitmap;
        for (uint256 i; i < indices.length; ++i) {
            signersBitmap |= uint256(1) << indices[i];
        }

        LibSecp256k1.Point memory aggregatePubkey = _sumPubkeys(indices);
        (bytes32 signature, address commitment) =
            MolphaSigLib.sign(aggregatePubkey, _sumSecrets(indices), _message(update, signersBitmap), 0);
        schnorr =
            IVerifier.SchnorrSignature({signature: signature, commitment: commitment, signersBitmap: signersBitmap});
    }

    function _buildVerifyCall(
        Verifier target,
        uint256 signaturesRequired,
        bytes32 sourceId,
        bytes32 value,
        uint64 timestamp
    ) internal view returns (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) {
        return _buildVerifyCall(target, signaturesRequired, signaturesRequired, sourceId, value, timestamp);
    }

    function _buildVerifyCall(Verifier target, uint256 signaturesRequired, bytes32 sourceId, bytes32 value)
        internal
        view
        returns (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr)
    {
        return _buildVerifyCall(target, signaturesRequired, sourceId, value, _ms(block.timestamp));
    }

    /// @dev Packs a `(payload, signature)` test tuple into the wire struct.
    function _attestation(IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr)
        internal
        pure
        returns (IVerifier.Attestation memory)
    {
        return IVerifier.Attestation({payload: update, signature: schnorr});
    }

    /// @dev `_buildVerifyCall` in the shape new tests want.
    function _buildAttestation(
        Verifier target,
        uint256 signaturesRequired,
        bytes32 sourceId,
        bytes32 value,
        uint64 timestamp
    ) internal view returns (IVerifier.Attestation memory) {
        (IVerifier.AttestationPayload memory update, IVerifier.SchnorrSignature memory schnorr) =
            _buildVerifyCall(target, signaturesRequired, sourceId, value, timestamp);
        return _attestation(update, schnorr);
    }

    function _verify(
        Verifier target,
        IVerifier.AttestationPayload memory update,
        IVerifier.SchnorrSignature memory schnorr
    ) internal view returns (bool ok, uint8 code) {
        return target.verify(_attestation(update, schnorr), 0);
    }

    function _verify(
        Verifier target,
        IVerifier.AttestationPayload memory update,
        IVerifier.SchnorrSignature memory schnorr,
        uint64 maxAge
    ) internal view returns (bool ok, uint8 code) {
        return target.verify(_attestation(update, schnorr), maxAge);
    }

    function _assertVerifyOk(
        Verifier target,
        IVerifier.AttestationPayload memory update,
        IVerifier.SchnorrSignature memory schnorr
    ) internal view {
        (bool ok, uint8 code) = _verify(target, update, schnorr);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function _assertVerifyOk(
        Verifier target,
        IVerifier.AttestationPayload memory update,
        IVerifier.SchnorrSignature memory schnorr,
        uint64 maxAge
    ) internal view {
        (bool ok, uint8 code) = _verify(target, update, schnorr, maxAge);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function _assertVerifyFails(
        Verifier target,
        IVerifier.AttestationPayload memory update,
        IVerifier.SchnorrSignature memory schnorr
    ) internal view {
        (bool ok,) = _verify(target, update, schnorr);
        assertFalse(ok);
    }

    function _assertVerifyFails(
        Verifier target,
        IVerifier.AttestationPayload memory update,
        IVerifier.SchnorrSignature memory schnorr,
        uint8 expectedCode
    ) internal view {
        (bool ok, uint8 code) = _verify(target, update, schnorr);
        assertFalse(ok);
        assertEq(code, expectedCode);
    }

    function _assertVerifyFails(
        Verifier target,
        IVerifier.AttestationPayload memory update,
        IVerifier.SchnorrSignature memory schnorr,
        uint64 maxAge,
        uint8 expectedCode
    ) internal view {
        (bool ok, uint8 code) = _verify(target, update, schnorr, maxAge);
        assertFalse(ok);
        assertEq(code, expectedCode);
    }

    function _expectedRegistryRoot(
        bytes32 prevRoot,
        uint256 newVersion,
        bytes32 commitment,
        uint256 nodeCount,
        uint256 activatesAtTs
    ) internal pure returns (bytes32 root) {
        root = keccak256(
            abi.encodePacked(
                TRANSITION_DOMAIN, prevRoot, uint32(newVersion), commitment, uint16(nodeCount), uint40(activatesAtTs)
            )
        );
    }

    /// @dev The root a provider change publishes (`op` 3 added, 4 removed).
    function _expectedProviderRoot(
        bytes32 prevRoot,
        uint256 newVersion,
        uint8 op,
        uint256 slot,
        uint32 id,
        LibSecp256k1.Point memory key,
        uint256 activatesAtTs
    ) internal pure returns (bytes32 root) {
        root = keccak256(
            abi.encodePacked(
                PROVIDER_TRANSITION_DOMAIN,
                prevRoot,
                uint32(newVersion),
                op,
                uint8(slot),
                id,
                key.x,
                key.y,
                uint40(activatesAtTs)
            )
        );
    }

    /// @dev Keys commitment for a registry version, derived from its immutable SSTORE2 blob.
    function _keysCommitmentAt(Verifier target) internal view returns (bytes32) {
        return KeysCommitmentLib.commitment(SSTORE2.read(target.getRegistryPointer()));
    }

    function _keysCommitmentAt(Verifier target, uint256 version) internal view returns (bytes32) {
        return KeysCommitmentLib.commitment(SSTORE2.read(target.getRegistryPointer(version)));
    }

    /// @dev Independent coordinate-hash of the given pubkeys in order (same as KeysCommitmentLib).
    function _keysCommitmentOf(LibSecp256k1.Point[] memory points) internal pure returns (bytes32) {
        if (points.length == 0) return KeysCommitmentLib.emptyCommitment();
        bytes memory coords = new bytes(points.length * 64);
        for (uint256 i; i < points.length; ++i) {
            bytes32 x = bytes32(points[i].x);
            bytes32 y = bytes32(points[i].y);
            assembly ("memory-safe") {
                let off := add(add(coords, 0x20), mul(i, 64))
                mstore(off, x)
                mstore(add(off, 0x20), y)
            }
        }
        return keccak256(coords);
    }

    /// @dev Map a 0-based blob index to the secret used when that node was appended.
    function _secretAtBlobIndex(uint256 blobIndex) internal view returns (uint256) {
        return secrets[blobIndex];
    }
}
