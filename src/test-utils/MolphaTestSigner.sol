// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {IVerifier} from "../interfaces/IVerifier.sol";
import {IRegistryMirror} from "../interfaces/IRegistryMirror.sol";
import {LibSecp256k1} from "../libs/LibSecp256k1.sol";
import {RegistrySyncLib} from "../libs/RegistrySyncLib.sol";
import {Verifier} from "../Verifier.sol";
import {MolphaSigLib} from "./MolphaSigLib.sol";

/// @title MolphaTestSigner
/// @notice A local `Verifier` with real keys, for integration-testing a consumer against genuine
///         Schnorr signatures instead of a mock.
/// @dev Deploy it with some nodes and ask for an attestation:
///
///      ```solidity
///      MolphaTestSigner signer = new MolphaTestSigner(8);
///      IVerifier.Attestation memory att =
///          signer.attest(SOURCE_ID, bytes32(uint256(1234)), 5, uint64(block.timestamp) * 1000);
///      ```
///
///      A provider signer joins with `addProvider(providerId)`, which returns its key id;
///      `attestWithProvider(...)` then signs with `signaturesRequired - 1` nodes plus that key, and
///      `MolphaLib.verifyProvenance` / `requireProvenance` accept it for `providerId`.
///
///      It plays the Solana side as well: every change (`addNode`, `removeNode`, `rotateNode`,
///      `setMinSignatures`, `addProvider`, `revokeProviderKey`) is published here and synced to the
///      verifier with a signed batch, as a relayer would. A node change needs at least three other
///      live nodes to sign for it.
///
///      Uses no cheatcodes, so it works from any contract and needs no forge-std. Test-only: keys are
///      deterministic and public. Pinned to `^0.8.31` because it deploys the real `Verifier`; consumers
///      on older compilers should use `MockVerifier`.
contract MolphaTestSigner {
    /// @notice The local verifier. Pass `IVerifier(address(signer.verifier()))` to the consumer.
    Verifier public immutable verifier;

    bytes32 public constant PROGRAM_ID = keccak256("MOLPHA_TEST_PROGRAM");
    bytes32 public constant REGISTRY_SOURCE = keccak256("MOLPHA_TEST_REGISTRY_SOURCE");
    bytes32 public constant PROVIDER_LOG_SOURCE = keccak256("MOLPHA_TEST_PROVIDER_LOG_SOURCE");
    uint64 public constant SYNC_MAX_AGE = 3600;
    /// @notice The Molpha signer's first key: member 0, key 1.
    uint32 public constant MOLPHA_KEY_ID = 1;

    uint256 private constant NODE_SLOTS = 64;
    /// @dev Provider keys come from their own range, far from the node keys.
    uint256 private constant PROVIDER_KEYS = 1_000_000;

    /// @dev Node slot -> its key's secret, 0 for an empty slot.
    uint256[NODE_SLOTS] private _nodeSecrets;
    /// @dev Provider key id -> its secret.
    mapping(uint32 keyId => uint256 secret) private _providerSecrets;
    uint256 private _nextKey = 1;

    uint32 private _version = 1;
    uint8 private _minSignatures = 3;
    uint32 private _providerKeys;

    /// @param nodes How many nodes the first version has, in slots `0..nodes-1`. An attestation needs at
    ///        least three signers, a provider included.
    constructor(uint256 nodes) {
        for (uint256 slot; slot < nodes; ++slot) {
            _nodeSecrets[slot] = MolphaSigLib.testSecret(_nextKey++);
        }
        bytes[] memory entries = new bytes[](1);
        entries[0] = _addEntry(0);
        verifier = new Verifier(
            IRegistryMirror.MirrorConfig({
                programId: PROGRAM_ID,
                registrySourceId: REGISTRY_SOURCE,
                providerLogSourceId: PROVIDER_LOG_SOURCE,
                maxAge: SYNC_MAX_AGE
            }),
            IRegistryMirror.InitialRegistry({
                version: _version,
                previousRoot: 0,
                publishedAt: uint64(block.timestamp),
                minSignatures: _minSignatures,
                nodeKeys: _nodeTable()
            }),
            entries
        );
    }

    // ---- Registry changes. Each publishes one version or one log entry and syncs it. ----

    /// @notice Add a node in the lowest empty slot.
    function addNode() external returns (uint256 slot) {
        while (_nodeSecrets[slot] != 0) ++slot;
        _changeNode(slot, MolphaSigLib.testSecret(_nextKey++));
    }

    /// @notice Remove the node in `slot`. No other node moves.
    function removeNode(uint256 slot) external {
        _changeNode(slot, 0);
    }

    /// @notice Give the node in `slot` a new key.
    function rotateNode(uint256 slot) external {
        _changeNode(slot, MolphaSigLib.testSecret(_nextKey++));
    }

    /// @notice Set the lowest `signaturesRequired` a round over the new version may have.
    function setMinSignatures(uint8 signatures) external {
        _minSignatures = signatures;
        _publish(abi.encodePacked(uint8(0)), nodeBitmap());
    }

    /// @notice Add a key for provider `providerId`; 0 is the Molpha signer. A provider may hold several.
    /// @return keyId The key's id, an attestation's `providerKeyId`
    function addProvider(uint32 providerId) external returns (uint32 keyId) {
        _syncEntry(_addEntry(providerId));
        return _providerKeys;
    }

    /// @notice Revoke a provider key from this second on.
    function revokeProviderKey(uint32 keyId) external {
        _syncEntry(abi.encodePacked(uint8(2), keyId, uint64(block.timestamp)));
    }

    // ---- Attestations ----

    /// @notice Kind A: sign `value` as the result word itself, with the lowest `signaturesRequired` nodes.
    function attest(bytes32 sourceId, bytes32 value, uint8 signaturesRequired, uint64 timestamp)
        external
        view
        returns (IVerifier.Attestation memory)
    {
        return attest(sourceId, value, signaturesRequired, signaturesRequired, timestamp);
    }

    /// @notice Kind B: sign `keccak256(encodedFields)`, leaving the consumer to carry the preimage.
    function attestFields(bytes32 sourceId, bytes memory encodedFields, uint8 signaturesRequired, uint64 timestamp)
        external
        view
        returns (IVerifier.Attestation memory)
    {
        return attest(sourceId, keccak256(encodedFields), signaturesRequired, signaturesRequired, timestamp);
    }

    /// @notice Sign with the lowest `signerCount` live nodes, which may exceed the threshold.
    function attest(bytes32 sourceId, bytes32 value, uint8 signaturesRequired, uint32 signerCount, uint64 timestamp)
        public
        view
        returns (IVerifier.Attestation memory)
    {
        return attestAs(
            payload(sourceId, value, signaturesRequired, timestamp),
            MolphaSigLib.lowestBits(nodeBitmap(), signerCount),
            0
        );
    }

    /// @notice Sign with the lowest `signaturesRequired - 1` live nodes plus provider key `keyId`: a
    ///         provider round, as the gateway produces it.
    function attestWithProvider(
        bytes32 sourceId,
        bytes32 value,
        uint8 signaturesRequired,
        uint32 keyId,
        uint64 timestamp
    ) external view returns (IVerifier.Attestation memory) {
        return attestAs(
            payload(sourceId, value, signaturesRequired, timestamp),
            MolphaSigLib.lowestBits(nodeBitmap(), signaturesRequired - 1),
            keyId
        );
    }

    /// @notice Sign any payload with exactly the nodes in `signers`, plus provider key `keyId` unless 0.
    function attestAs(IVerifier.AttestationPayload memory body, uint64 signers, uint32 keyId)
        public
        view
        returns (IVerifier.Attestation memory)
    {
        return MolphaSigLib.attest(body, signers, keyId, aggregateSecret(signers, keyId));
    }

    /// @notice A payload stamped with the verifier's newest registry version.
    function payload(bytes32 sourceId, bytes32 value, uint8 signaturesRequired, uint64 timestamp)
        public
        view
        returns (IVerifier.AttestationPayload memory)
    {
        return IVerifier.AttestationPayload({
            value: value,
            sourceId: sourceId,
            registryVersion: _version,
            signaturesRequired: signaturesRequired,
            timestamp: timestamp
        });
    }

    /// @notice The live node slots.
    function nodeBitmap() public view returns (uint64 bitmap) {
        for (uint256 slot; slot < NODE_SLOTS; ++slot) {
            if (_nodeSecrets[slot] != 0) bitmap |= _bit(slot);
        }
    }

    /// @notice The secret of the node key in `slot`, 0 when the slot is empty.
    function nodeSecret(uint256 slot) external view returns (uint256) {
        return _nodeSecrets[slot];
    }

    /// @notice The secret of the sum of these signers' keys.
    function aggregateSecret(uint64 signers, uint32 keyId) public view returns (uint256 secret) {
        secret = _providerSecrets[keyId]; // none for key 0
        for (uint256 slot; slot < NODE_SLOTS; ++slot) {
            if ((signers >> slot) & 1 != 0) secret = addmod(secret, _nodeSecrets[slot], LibSecp256k1.Q());
        }
    }

    // ---- Internals ----

    /// @dev Everyone but the changed node signs: a mirror takes no signature from a key its batch changes.
    function _changeNode(uint256 slot, uint256 secret) private {
        _nodeSecrets[slot] = secret;
        // A slot is below 64.
        // forge-lint: disable-next-line(unsafe-typecast)
        _publish(abi.encodePacked(uint8(1), uint8(slot), _key(secret)), nodeBitmap() & ~_bit(slot));
    }

    function _bit(uint256 slot) private pure returns (uint64) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(uint256(1) << slot);
    }

    function _publish(bytes memory writes, uint64 signers) private {
        bytes32 root = RegistrySyncLib.registryRoot(
            verifier.getRegistryRoot(), ++_version, uint64(block.timestamp), _minSignatures, keccak256(_nodeTable())
        );
        bytes[] memory preimages = new bytes[](1);
        preimages[0] = abi.encodePacked(_version, uint64(block.timestamp), _minSignatures, writes);
        verifier.syncNodes(_syncAttestation(REGISTRY_SOURCE, root, signers), preimages);
    }

    function _syncEntry(bytes memory entry) private {
        (, bytes32 root) = verifier.getProviderLog();
        bytes[] memory entries = new bytes[](1);
        entries[0] = entry;
        root = RegistrySyncLib.providerLogRoot(root, entry);
        verifier.syncProviders(_syncAttestation(PROVIDER_LOG_SOURCE, root, nodeBitmap()), entries);
    }

    function _syncAttestation(bytes32 sourceId, bytes32 root, uint64 signers)
        private
        view
        returns (IVerifier.Attestation memory)
    {
        return attestAs(payload(sourceId, root, _minSignatures, uint64(block.timestamp) * 1000), signers, MOLPHA_KEY_ID);
    }

    function _addEntry(uint32 providerId) private returns (bytes memory) {
        uint32 keyId = ++_providerKeys;
        uint256 secret = MolphaSigLib.testSecret(PROVIDER_KEYS + keyId);
        _providerSecrets[keyId] = secret;
        return abi.encodePacked(uint8(1), keyId, uint64(block.timestamp), providerId, _key(secret));
    }

    function _nodeTable() private view returns (bytes memory table) {
        for (uint256 slot; slot < NODE_SLOTS; ++slot) {
            table = bytes.concat(table, _key(_nodeSecrets[slot]));
        }
    }

    function _key(uint256 secret) private view returns (bytes memory) {
        if (secret == 0) return new bytes(64);
        LibSecp256k1.Point memory point = MolphaSigLib.publicKey(secret);
        return abi.encodePacked(point.x, point.y);
    }
}
