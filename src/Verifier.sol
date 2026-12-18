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
import {ProviderRecordLib} from "./libs/ProviderRecordLib.sol";

/// @title Verifier
/// @notice Registry for managing nodes and verifying Schnorr signatures
/// @dev Bits `0..63` of the signers bitmap are operator nodes and bits `64..255` provider signers:
///      provider slot `p` signs at bit `64 + p`, with provider slot 0 reserved for the Molpha signer.
///      Every mutation publishes a new registry version; historical versions stay verifiable until
///      their successor's activation plus `PREVIOUS_GRACE`. See `docs/registry-v2.md`.
///
///      Node keys live in one SSTORE2 blob per version, at most 64 slots: node slot `i` signs at bit
///      `i`. Removing a node zeroes its slot instead of moving the last key into it, so every other
///      node keeps its bit; `addNode` takes the lowest hole, or the slot after the last.
///
///      Provider keys live apart, one record per key in its slot (`ProviderRecordLib`). A record
///      names the versions its key signs for, so a version resolves a provider slot to the key that
///      was there at that version. A provider change publishes a version that reuses the previous
///      node blob, and a node change never copies a provider key.
///
///      The aggregate key is the plain sum of every set bit's key. A provider bit counts toward
///      `signaturesRequired` like a node bit, so a provider round carries `signaturesRequired - 1`
///      nodes and the provider. At most one provider bit may be set (`R_BAD_QUORUM` otherwise): a
///      source names one provider. `verify` accepts any quorum of live signers; committee selection
///      is not part of verification.
contract Verifier is IVerifier, Ownable {
    using LibSchnorr for LibSecp256k1.Point;
    using LibSecp256k1 for LibSecp256k1.Point;
    using VerifierLib for IVerifier.AttestationPayload;
    using VerifierLib for uint256;
    using PubkeyBlobLib for bytes;
    using LibBit for uint256;
    using ProviderRecordLib for uint256;

    /// @dev Bits `0..63` of the signers bitmap are nodes; bits `64..255` are provider slots.
    uint256 private constant NODE_SLOTS = 64;
    /// @dev Provider slots `0..191`; slot 0 is reserved for the Molpha signer.
    uint256 private constant PROVIDER_SLOTS = 192;
    uint256 private constant NODE_MASK = (uint256(1) << NODE_SLOTS) - 1;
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
    bytes32 private constant PROVIDER_TRANSITION_DOMAIN = keccak256("MOLPHA_PROVIDER_TRANSITION_V1");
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

    /// @dev Provider slot -> the latest record it held (`ProviderRecordLib`); 0 if it never held one.
    mapping(uint256 slot => uint256 record) private providerHeads;
    /// @dev Provider slot -> the records it held before its head, oldest first. Only a version older
    ///      than the head's reads them.
    mapping(uint256 slot => uint256[] records) private providerHistory;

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

        return _verifySignature(dataUpdate, schnorrData, entry, providerBits);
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

        // A hole is reusable, so a full table only refuses when it has no hole.
        bytes memory keysBlob = SSTORE2.read(entry.pointerOf());
        uint256 slot = keysBlob.firstFreeSlot();
        bool appended = slot == slotCount;
        if (appended && slotCount >= NODE_SLOTS) revert MaxNodesReached();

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
        _checkProviderSlot(slot);

        LibSecp256k1.Point memory pubkey = LibSecp256k1.decompress(compressedPubKey);
        if (pubkey.isZeroPoint()) revert InvalidPublicKey();
        address key = pubkey.toAddress();
        if (key == address(0)) revert ZeroAddress();
        if (nodeStatus[key] != NEVER || providerRecords[key].status != NEVER) revert ProviderNotEligible();
        if (providerIdUsed[id]) revert ProviderIdTaken();

        uint256 head = providerHeads[slot];
        if (head.isLive()) revert ProviderSlotTaken();

        _verifyPop(pubkey, compressedPubKey, PROVIDER_POP_DOMAIN, pop);

        address keyPointer = SSTORE2.write(abi.encodePacked(pubkey.x, pubkey.y));
        uint256 newVersion = _publishProviderTransition(slot, id, pubkey, OP_ADD_PROVIDER);

        if (head != 0) providerHistory[slot].push(head);
        providerHeads[slot] = ProviderRecordLib.pack(keyPointer, id, newVersion);
        providerRecords[key] = ProviderRecord({status: ACTIVE, id: id});
        providerIdUsed[id] = true;

        emit LogProviderAdded(key, id, slot, keyPointer);
    }

    /// @inheritdoc IVerifier
    function removeProvider(uint256 slot) external onlyOwner {
        _checkProviderSlot(slot);

        uint256 head = providerHeads[slot];
        if (!head.isLive()) revert ProviderNotFound();

        (uint256 x, uint256 y) = head.key();
        LibSecp256k1.Point memory pubkey = LibSecp256k1.Point(x, y);
        uint32 id = head.id();

        uint256 newVersion = _publishProviderTransition(slot, id, pubkey, OP_REMOVE_PROVIDER);

        // The record stays: versions before `newVersion` still resolve the slot to this key.
        providerHeads[slot] = head.closedAt(newVersion);
        address key = pubkey.toAddress();
        providerRecords[key].status = RETIRED;

        emit LogProviderRemoved(key, id, slot, head.keyPointer());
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
        _existingEntry(registryVersion);
        if (slot >= PROVIDER_SLOTS) revert InvalidProviderSlot();
        uint256 record = _providerRecordAt(slot, registryVersion);
        if (record == 0) return (false, 0);
        return (true, record.id());
    }

    // -------------------------------------------------------------------------
    // Internals
    // -------------------------------------------------------------------------

    /// @dev Reverts unless `slot` is a provider slot a key may hold: `1..191`.
    function _checkProviderSlot(uint256 slot) private pure {
        if (slot == 0 || slot >= PROVIDER_SLOTS) revert InvalidProviderSlot();
    }

    /// @dev The record whose key signed at provider slot `slot` in `version`, or 0 when the slot held
    ///      no key then. The head answers every version since it was added; an older version walks
    ///      back one record per key the slot held after it.
    function _providerRecordAt(uint256 slot, uint256 version) private view returns (uint256) {
        uint256 record = providerHeads[slot];
        if (record == 0) return 0;
        if (version < record.fromVersion()) {
            uint256[] storage history = providerHistory[slot];
            uint256 i = history.length;
            record = 0;
            while (i != 0) {
                unchecked {
                    --i;
                }
                uint256 older = history[i];
                if (older.fromVersion() <= version) {
                    record = older;
                    break;
                }
            }
        }
        return record.covers(version) ? record : 0;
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

    /// @dev A node change: stamps activation, commits the node blob, chains the root.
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
            // bounded well below its type (counts ≤ 64, timestamp < 2^40 until year ~36800).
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

            _advance(
                previousVersion,
                newVersion,
                newRoot,
                VerifierLib.packEntry(newPointer, nodeCount, activatesAtTs, true),
                op
            );
        }
    }

    /// @dev A provider change: publishes a version that keeps the current node blob (pointer and slot
    ///      count unchanged). Its root chains the change itself; every later root commits to it through
    ///      the previous root, so no running provider-set value is kept. This preimage is provisional
    ///      until the registry-sync spec defines the provider term.
    function _publishProviderTransition(uint256 slot, uint32 id, LibSecp256k1.Point memory pubkey, uint8 op)
        private
        returns (uint256 newVersion)
    {
        unchecked {
            uint256 previousVersion = registryVersionCount;
            uint256 previous = registryEntries[previousVersion];
            newVersion = previousVersion + 1;
            uint256 activatesAtTs = block.timestamp;

            // forge-lint: disable-start(unsafe-typecast)
            bytes32 newRoot = keccak256(
                abi.encodePacked(
                    PROVIDER_TRANSITION_DOMAIN,
                    registryRoots[previousVersion],
                    uint32(newVersion),
                    op,
                    uint8(slot),
                    id,
                    pubkey.x,
                    pubkey.y,
                    uint40(activatesAtTs)
                )
            );
            // forge-lint: disable-end(unsafe-typecast)

            _advance(
                previousVersion,
                newVersion,
                newRoot,
                VerifierLib.packEntry(previous.pointerOf(), previous.nodeCount(), activatesAtTs, true),
                op
            );
        }
    }

    /// @dev Common transition tail (registry-v2 §5.1): stores the root and the entry, moves the
    ///      latest flag and advances the version. Every mutation ends here.
    function _advance(uint256 previousVersion, uint256 newVersion, bytes32 newRoot, uint256 newEntry, uint8 op)
        private
    {
        registryRoots[newVersion] = newRoot;
        registryEntries[previousVersion] = registryEntries[previousVersion].withIsLatest(false);
        registryEntries[newVersion] = newEntry;
        registryVersionCount = newVersion;

        emit RegistryAdvanced(newVersion, newRoot, op);
    }

    /// @param providerBits The bitmap's bits 64..255, shifted down; at most one is set.
    function _verifySignature(
        AttestationPayload calldata dataUpdate,
        SchnorrSignature calldata schnorrData,
        uint256 entry,
        uint256 providerBits
    ) private view returns (bool success, uint8 code) {
        uint256 px;
        uint256 py;
        if (providerBits != 0) {
            // One bit, checked in `verify`: its index is the provider slot. A slot with no record for
            // this version (never held, removed, or reserved slot 0) names no key, like a node hole.
            uint256 record = _providerRecordAt(providerBits.fls(), dataUpdate.registryVersion);
            if (record == 0) return (false, VerifyCodes.R_BAD_QUORUM);
            (px, py) = record.key();
        }
        (LibSecp256k1.Point memory aggPubKey, bool valid) =
            entry.aggregatePubKey(schnorrData.signersBitmap & NODE_MASK, px, py);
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
