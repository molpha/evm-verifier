// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {Ownable} from "solady/auth/Ownable.sol";
import {SSTORE2} from "solady/utils/SSTORE2.sol";
import {LibBit} from "solady/utils/LibBit.sol";

import {LibSecp256k1} from "./libs/LibSecp256k1.sol";
import {LibSchnorr} from "./libs/LibSchnorr.sol";
import {IVerifier} from "./interfaces/IVerifier.sol";
import {PubkeyBlobLib} from "./libs/PubkeyBlobLib.sol";
import {VerifyCodes} from "./libs/VerifyCodes.sol";
import {VerifierLib} from "./libs/VerifierLib.sol";
import {KeysCommitmentLib} from "./libs/KeysCommitmentLib.sol";

/// @title Verifier
/// @notice Registry for managing nodes and verifying Schnorr signatures
/// @dev Uses SSTORE2 for efficient storage of the signer public keys: one table of up to 256
///      slots, one per bit of the signers bitmap. Every mutation publishes a new registry version;
///      historical versions stay verifiable until their successor's activation plus
///      `PREVIOUS_GRACE`. See `docs/registry-v2.md`.
///
///      Slots `0..63` are operator nodes and slots `64..255` provider signers: provider slot `p`
///      is table index (and bitmap bit) `64 + p`, with provider slot 0 reserved for the Molpha
///      signer. Every bitmap bit names the slot of the same index, and the aggregate key is the
///      plain sum of every set bit, providers included. A provider bit counts toward
///      `signaturesRequired` like a node bit, so a provider round carries `signaturesRequired - 1`
///      nodes and the provider. At most one provider bit may be set (`R_BAD_QUORUM` otherwise): a
///      source names one provider.
///
///      Slots are stable: removing a key zeroes its slot instead of moving the last key into it,
///      so every other signer keeps the bit it signs with. `addNode` takes the lowest hole below
///      64, or the slot after the last node; `addProvider` names its slot. `verify` accepts any
///      quorum of live signers; committee selection is not part of verification.
contract Verifier is IVerifier, Ownable {
    using LibSchnorr for LibSecp256k1.Point;
    using LibSecp256k1 for LibSecp256k1.Point;
    using VerifierLib for IVerifier.AttestationPayload;
    using VerifierLib for uint256;
    using PubkeyBlobLib for bytes;
    using LibBit for uint256;

    /// @dev Bits `0..63` of the signers bitmap are nodes; bits `64..255` are provider slots.
    uint256 private constant NODE_SLOTS = 64;
    /// @dev Provider slots `0..191`; slot 0 is reserved for the Molpha signer.
    uint256 private constant PROVIDER_SLOTS = 192;
    uint8 private constant NEVER = 0;
    uint8 private constant ACTIVE = 1;
    uint8 private constant RETIRED = 2;
    uint8 private constant OP_ADD = 1;
    uint8 private constant OP_REMOVE = 2;
    uint8 private constant OP_ADD_PROVIDER = 3;
    uint8 private constant OP_REMOVE_PROVIDER = 4;

    /// @dev Seconds a retired version stays acceptable after its successor activates.
    uint256 private constant PREVIOUS_GRACE = 60;

    bytes32 private constant POP_DOMAIN = keccak256("MOLPHA_VERIFIER_V1");
    bytes32 private constant PROVIDER_POP_DOMAIN = keccak256("MOLPHA_PROVIDER_POP_V1");
    bytes32 private constant TRANSITION_DOMAIN = keccak256("MOLPHA_REGISTRY_TRANSITION_V2");
    bytes32 private constant GENESIS_ROOT = keccak256("MOLPHA_REGISTRY_GENESIS_V1");

    /// @dev Packed per-version state; see `VerifierLib` for the bit layout.
    ///      A zero entry means the version does not exist, since the key-blob pointer is never zero.
    mapping(uint256 version => uint256 entry) private registryEntries;
    mapping(uint256 version => bytes32 root) private registryRoots;
    mapping(address node => uint8 status) public nodeStatus;

    uint256 private registryVersionCount;

    /// @dev A provider key's status (`NEVER` | `ACTIVE` | `RETIRED`) and id, packed in one slot.
    ///      The id stays after removal: older versions still hold the key in their table.
    struct ProviderRecord {
        uint8 status;
        uint32 id;
    }

    /// @dev Provider key -> its record (status `NEVER` = never a provider).
    mapping(address key => ProviderRecord record) private providerRecords;
    /// @dev Provider ids ever registered. Ids are never reused.
    mapping(uint32 id => bool used) private providerIdUsed;

    constructor(address initialProtocolAdmin) {
        if (initialProtocolAdmin == address(0)) revert ZeroAdmin();

        _initializeOwner(initialProtocolAdmin);

        LibSecp256k1.Point[] memory empty = new LibSecp256k1.Point[](0);
        address genesisPointer = SSTORE2.write(abi.encode(empty));
        // Genesis: activatesAt = 0.
        registryEntries[0] = VerifierLib.packEntry(genesisPointer, 0, 0, true);
        registryRoots[0] = GENESIS_ROOT;
    }

    // -------------------------------------------------------------------------
    // Verification
    // -------------------------------------------------------------------------

    /// @inheritdoc IVerifier
    function verify(Attestation calldata attestation, uint64 maxAge) external view returns (bool success, uint8 code) {
        // Both members are static structs, so these are compile-time calldata offsets, not copies.
        AttestationPayload calldata dataUpdate = attestation.payload;
        SchnorrSignature calldata schnorrData = attestation.signature;

        // Ordered cheapest-first: calldata-only checks, then hashing, then storage.
        if (dataUpdate.signaturesRequired == 0) return (false, VerifyCodes.R_MALFORMED);
        if (schnorrData.signersBitmap == 0) return (false, VerifyCodes.R_MALFORMED);
        if (schnorrData.signature == 0) return (false, VerifyCodes.R_MALFORMED);
        if (uint256(schnorrData.signature) >= LibSecp256k1.Q()) return (false, VerifyCodes.R_MALFORMED);
        if (schnorrData.commitment == address(0)) return (false, VerifyCodes.R_MALFORMED);
        // A provider bit counts as one signer, like a node bit, but an attestation carries at most
        // one (a source names one provider): more than one bit set in bits 64..255 is refused.
        uint256 providerBits = schnorrData.signersBitmap >> NODE_SLOTS;
        unchecked {
            if (providerBits & (providerBits - 1) != 0) return (false, VerifyCodes.R_BAD_QUORUM);
        }
        if (schnorrData.signersBitmap.popCount() < dataUpdate.signaturesRequired) {
            return (false, VerifyCodes.R_MALFORMED);
        }

        // Freshness is defined against wall-clock time, so `block.timestamp` is the intended
        // reference; the caller opts in by passing a non-zero `maxAge` and chooses a window
        // wide enough to absorb the few seconds a proposer could shift it.
        // `timestamp` is unix milliseconds; every clock comparison below is in seconds.
        uint256 tsSec = VerifierLib.timestampSeconds(dataUpdate.timestamp);
        // forge-lint: disable-start(block-timestamp)
        if (maxAge != 0) {
            uint256 ts = tsSec;
            if (ts > block.timestamp) return (false, VerifyCodes.R_MALFORMED);
            unchecked {
                if (block.timestamp - ts > maxAge) return (false, VerifyCodes.R_STALE);
            }
        }
        // forge-lint: disable-end(block-timestamp)

        uint256 entry = registryEntries[dataUpdate.registryVersion];
        if (entry == 0) return (false, VerifyCodes.R_BAD_REGISTRY_VERSION);

        if (tsSec < entry.activatesAt()) {
            return (false, VerifyCodes.R_NOT_YET_ACTIVE);
        }

        if (!entry.isLatest()) {
            uint256 successor = registryEntries[dataUpdate.registryVersion + 1];
            if (successor != 0 && tsSec > successor.activatesAt() + PREVIOUS_GRACE) {
                return (false, VerifyCodes.R_VERSION_EXPIRED);
            }
        }

        return _verifySignature(dataUpdate, schnorrData, entry);
    }

    // -------------------------------------------------------------------------
    // Registry administration
    // -------------------------------------------------------------------------

    /// @inheritdoc IVerifier
    function addNode(bytes memory compressedPubKey, SchnorrProof calldata pop) external onlyOwner {
        LibSecp256k1.Point memory pubkey = LibSecp256k1.decompress(compressedPubKey);
        if (pubkey.isZeroPoint()) revert InvalidPublicKey();

        address node = pubkey.toAddress();
        if (node == address(0)) revert ZeroAddress();
        // A key is a node or a provider, never both, and never comes back.
        if (nodeStatus[node] != NEVER || providerRecords[node].status != NEVER) revert NodeNotEligible();

        uint256 registryVersion = registryVersionCount;
        uint256 entry = registryEntries[registryVersion];
        uint256 slotCount = entry.nodeCount();

        _verifyPop(pubkey, compressedPubKey, POP_DOMAIN, pop);

        // Nodes live in slots 0..63. A hole there is reusable, so the node segment only refuses
        // when all 64 are live, whatever the provider slots above it hold.
        bytes memory keysBlob = SSTORE2.read(entry.pointerOf());
        uint256 slot = keysBlob.firstFreeSlotBelow(NODE_SLOTS);
        if (slot == NODE_SLOTS) revert MaxNodesReached();
        bool appended = slot == slotCount;

        if (appended) {
            keysBlob.addPubkey(pubkey);
        } else {
            keysBlob.setPubkey(slot, pubkey);
        }
        address newPointer = SSTORE2.write(keysBlob);

        _publishRegistryTransition(registryVersion, newPointer, appended ? slotCount + 1 : slotCount, keysBlob, OP_ADD);

        nodeStatus[node] = ACTIVE;

        emit LogNodeAdded(node, slot, newPointer);
    }

    /// @inheritdoc IVerifier
    function removeNode(address node, uint256 index) external override onlyOwner {
        _removeNodeAt(node, index);
    }

    /// @inheritdoc IVerifier
    function addProvider(uint256 slot, bytes memory compressedPubKey, SchnorrProof calldata pop, uint32 id)
        external
        onlyOwner
    {
        uint256 index = _providerIndex(slot);

        LibSecp256k1.Point memory pubkey = LibSecp256k1.decompress(compressedPubKey);
        if (pubkey.isZeroPoint()) revert InvalidPublicKey();
        address key = pubkey.toAddress();
        if (key == address(0)) revert ZeroAddress();
        if (nodeStatus[key] != NEVER || providerRecords[key].status != NEVER) revert ProviderNotEligible();
        if (providerIdUsed[id]) revert ProviderIdTaken();

        uint256 registryVersion = registryVersionCount;
        uint256 entry = registryEntries[registryVersion];
        uint256 slotCount = entry.nodeCount();

        bytes memory keysBlob = SSTORE2.read(entry.pointerOf());
        if (index < slotCount) {
            if (!keysBlob.getNode(index).isZeroPoint()) revert ProviderSlotTaken();
        }

        _verifyPop(pubkey, compressedPubKey, PROVIDER_POP_DOMAIN, pop);

        // A slot past the table grows it, the gap up to the slot all holes.
        uint256 newCount = slotCount;
        if (index >= slotCount) {
            newCount = index + 1;
            keysBlob = keysBlob.grown(newCount);
        }
        keysBlob.setPubkey(index, pubkey);
        address newPointer = SSTORE2.write(keysBlob);

        _publishRegistryTransition(registryVersion, newPointer, newCount, keysBlob, OP_ADD_PROVIDER);

        providerRecords[key] = ProviderRecord({status: ACTIVE, id: id});
        providerIdUsed[id] = true;

        emit LogProviderAdded(key, id, slot, newPointer);
    }

    /// @inheritdoc IVerifier
    function removeProvider(uint256 slot) external onlyOwner {
        uint256 index = _providerIndex(slot);

        uint256 registryVersion = registryVersionCount;
        uint256 entry = registryEntries[registryVersion];
        if (index >= entry.nodeCount()) revert ProviderNotFound();

        bytes memory keysBlob = SSTORE2.read(entry.pointerOf());
        LibSecp256k1.Point memory pubkey = keysBlob.getNode(index);
        if (pubkey.isZeroPoint()) revert ProviderNotFound();
        address key = pubkey.toAddress();

        ProviderRecord storage record = providerRecords[key];
        record.status = RETIRED;

        uint256 newCount = keysBlob.clearPubkey(index);
        address newPointer = SSTORE2.write(keysBlob);

        _publishRegistryTransition(registryVersion, newPointer, newCount, keysBlob, OP_REMOVE_PROVIDER);

        // The id stays with the key: older versions still hold it in their table.
        emit LogProviderRemoved(key, record.id, slot, newPointer);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    /// @inheritdoc IVerifier
    function getRegistryVersion() external view returns (uint256) {
        return registryVersionCount;
    }

    /// @inheritdoc IVerifier
    function getRegistryPointer() external view returns (address) {
        return registryEntries[registryVersionCount].pointerOf();
    }

    /// @inheritdoc IVerifier
    function getRegistryPointer(uint256 registryVersion) external view returns (address registryPointer) {
        registryPointer = _existingEntry(registryVersion).pointerOf();
    }

    /// @inheritdoc IVerifier
    /// @dev The slot count of the current version, holes included; not the number of live nodes.
    function getTotalNodes() external view override returns (uint256 totalSigners) {
        totalSigners = registryEntries[registryVersionCount].nodeCount();
    }

    /// @inheritdoc IVerifier
    function getRegistryRoot() external view returns (bytes32 root) {
        root = registryRoots[registryVersionCount];
    }

    /// @inheritdoc IVerifier
    function getRegistryRoot(uint256 registryVersion) external view returns (bytes32 root) {
        if (registryEntries[registryVersion] == 0) revert InvalidRegistryVersion();
        root = registryRoots[registryVersion];
    }

    /// @inheritdoc IVerifier
    function activatesAt(uint256 registryVersion) external view returns (uint256 ts) {
        ts = _existingEntry(registryVersion).activatesAt();
    }

    /// @inheritdoc IVerifier
    function retiredAt(uint256 registryVersion) external view returns (uint256 ts) {
        // Versions are dense, so a stored successor implies `registryVersion` itself exists;
        // an unknown or still-current version has none and reverts here.
        ts = _existingEntry(registryVersion + 1).activatesAt();
    }

    /// @inheritdoc IVerifier
    function isLatestVersion(uint256 registryVersion) external view returns (bool latest) {
        latest = _existingEntry(registryVersion).isLatest();
    }

    /// @inheritdoc IVerifier
    function isNode(address node) external view returns (bool) {
        return nodeStatus[node] == ACTIVE;
    }

    /// @inheritdoc IVerifier
    function providerStatus(address key) external view returns (uint8) {
        return providerRecords[key].status;
    }

    /// @inheritdoc IVerifier
    function providerIdOfKey(address key) public view returns (bool known, uint32 id) {
        ProviderRecord memory record = providerRecords[key];
        if (record.status == NEVER) return (false, 0);
        return (true, record.id);
    }

    /// @inheritdoc IVerifier
    function providerIdAt(uint256 registryVersion, uint256 slot) external view returns (bool known, uint32 id) {
        uint256 entry = _existingEntry(registryVersion);
        if (slot >= PROVIDER_SLOTS) revert InvalidProviderSlot();
        // Past the table and holes both read as the zero point.
        LibSecp256k1.Point memory pubkey = entry.nodeAt(NODE_SLOTS + slot);
        if (pubkey.isZeroPoint()) return (false, 0);
        return providerIdOfKey(pubkey.toAddress());
    }

    // -------------------------------------------------------------------------
    // Internals
    // -------------------------------------------------------------------------

    /// @dev Table index of provider slot `slot`, reverting outside `1..191`.
    function _providerIndex(uint256 slot) private pure returns (uint256) {
        if (slot == 0 || slot >= PROVIDER_SLOTS) revert InvalidProviderSlot();
        unchecked {
            return NODE_SLOTS + slot;
        }
    }

    /// @dev Loads a registry entry, reverting when the version was never published.
    function _existingEntry(uint256 version) private view returns (uint256 entry) {
        entry = registryEntries[version];
        if (entry == 0) revert InvalidRegistryVersion();
    }

    /// @dev Removes the node at blob slot `index` from the current version, leaving the slot a hole.
    ///      Every other node keeps its slot; trailing holes are trimmed from the table.
    /// @return newVersion The version published by the removal.
    function _removeNodeAt(address node, uint256 index) private returns (uint256 newVersion) {
        uint256 registryVersion = registryVersionCount;
        uint256 entry = registryEntries[registryVersion];
        uint256 nodeCount = entry.nodeCount();
        if (nodeStatus[node] != ACTIVE) revert NodeNotEligible();
        if (nodeCount == 0 || index >= nodeCount) revert IndexWitnessMismatch();

        bytes memory keysBlob = SSTORE2.read(entry.pointerOf());
        if (node != keysBlob.getNode(index).toAddress()) revert IndexWitnessMismatch();

        nodeStatus[node] = RETIRED;

        uint256 newCount = keysBlob.clearPubkey(index);
        address newPointer = SSTORE2.write(keysBlob);

        newVersion = _publishRegistryTransition(registryVersion, newPointer, newCount, keysBlob, OP_REMOVE);

        emit LogNodeRemoved(node, index, newPointer);
    }

    /// @dev Common transition tail (registry-v2 §5.1): stamps activation, commits the key set,
    ///      chains the root, and advances the version. Every mutation ends here.
    /// @param previousVersion Version being superseded.
    function _publishRegistryTransition(
        uint256 previousVersion,
        address newPointer,
        uint256 nodeCount,
        bytes memory keysBlob,
        uint8 op
    ) private returns (uint256 newVersion) {
        unchecked {
            newVersion = previousVersion + 1;
            uint256 activatesAtTs = block.timestamp;

            bytes32 commitment = KeysCommitmentLib.commitment(keysBlob);

            // Widths are fixed by the cross-chain preimage spec (registry-v2 §4); every value is
            // bounded well below its type (counts ≤ MAX_NODES, timestamp < 2^40 until year ~36800).
            // forge-lint: disable-start(unsafe-typecast)
            bytes32 newRoot = keccak256(
                abi.encodePacked(
                    TRANSITION_DOMAIN,
                    registryRoots[previousVersion],
                    uint32(newVersion),
                    commitment,
                    uint16(nodeCount),
                    uint40(activatesAtTs)
                )
            );
            // forge-lint: disable-end(unsafe-typecast)

            registryRoots[newVersion] = newRoot;
            registryEntries[previousVersion] = registryEntries[previousVersion].withIsLatest(false);
            registryEntries[newVersion] = VerifierLib.packEntry(newPointer, nodeCount, activatesAtTs, true);
            registryVersionCount = newVersion;

            emit RegistryAdvanced(newVersion, newRoot, op);
        }
    }

    function _verifySignature(
        AttestationPayload calldata dataUpdate,
        SchnorrSignature calldata schnorrData,
        uint256 entry
    ) private view returns (bool success, uint8 code) {
        (LibSecp256k1.Point memory aggPubKey, bool valid) = entry.aggregatePubKey(schnorrData.signersBitmap);
        if (!valid) return (false, VerifyCodes.R_BAD_QUORUM);
        if (aggPubKey.isZeroPoint()) return (false, VerifyCodes.R_BAD_AGGREGATE);

        bytes32 message = dataUpdate.constructMessage(schnorrData.signersBitmap);
        if (!aggPubKey.verifySignatureTrusted(message, schnorrData.signature, schnorrData.commitment)) {
            return (false, VerifyCodes.R_BAD_SIGNATURE);
        }

        return (true, VerifyCodes.R_OK);
    }

    /// @dev Binds the proof to this deployment, so a PoP cannot be replayed onto another chain's verifier.
    ///      `domain` separates node and provider proofs, so neither stands in for the other.
    function _verifyPop(
        LibSecp256k1.Point memory pubkey,
        bytes memory compressedPubKey,
        bytes32 domain,
        SchnorrProof calldata pop
    ) private view {
        bytes32 digest = keccak256(abi.encodePacked(domain, address(this), compressedPubKey));
        if (!pubkey.verifySignature(digest, pop.signature, pop.commitment)) revert InvalidPoP();
    }
}
