// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {LibBit} from "solady/utils/LibBit.sol";

import {LibSecp256k1} from "./libs/LibSecp256k1.sol";
import {LibSchnorr} from "./libs/LibSchnorr.sol";
import {IVerifier} from "./interfaces/IVerifier.sol";
import {IRegistryMirror} from "./interfaces/IRegistryMirror.sol";
import {VerifyCodes} from "./libs/VerifyCodes.sol";
import {VerifierLib} from "./libs/VerifierLib.sol";
import {ProviderRecordLib} from "./libs/ProviderRecordLib.sol";
import {RegistrySyncLib} from "./libs/RegistrySyncLib.sol";

/// @title Verifier
/// @notice Verifies Molpha attestations against a mirror of the Solana registry.
/// @dev Two copies, each a chain of hashes on Solana, advance on their own:
///
///      - **Nodes.** One immutable snapshot per registry version: 64 slots, node slot `i` signing at
///        bit `i` of `nodeBitmap`. An attestation names its version, and a version accepts rounds dated
///        from its publish time until `REGISTRY_GRACE_SECONDS` after its successor's.
///      - **Provider keys.** One record per key, never deleted. An attestation names a key by id, and a
///        key accepts rounds dated inside its own active time, whatever the registry version is.
///
///      Nobody owns this contract. `syncNodes` and `syncProviders` take an attestation of Solana's
///      newest root, signed by the Molpha signer and a quorum of the nodes this mirror already has.
///
///      **The signature of a batch is checked only with keys held before it.** The aggregate key is a
///      plain sum, which is safe because Solana makes every key prove possession. A key read from a
///      batch has proved nothing yet: it could be chosen to cancel the honest keys out of the sum, and
///      its author alone could then sign for all of them. So both sync functions check the signature
///      before they read a key out of the batch, and a node that the batch changes may not sign it.
contract Verifier is IVerifier, IRegistryMirror {
    using LibSchnorr for LibSecp256k1.Point;
    using LibSecp256k1 for LibSecp256k1.Point;
    using VerifierLib for IVerifier.AttestationPayload;
    using VerifierLib for uint256;
    using ProviderRecordLib for uint256;
    using LibBit for uint256;

    /// @dev Seconds a version keeps accepting rounds after its successor was published. A protocol
    ///      constant, the same on every chain.
    uint256 private constant REGISTRY_GRACE_SECONDS = 600;

    /// @dev Member 0 of the Solana registry.
    uint32 private constant MOLPHA_SIGNER_ID = 0;

    uint8 private constant OP_ADD = 1;
    uint8 private constant OP_REVOKE = 2;
    uint256 private constant ADD_ENTRY_SIZE = 81;
    uint256 private constant REVOKE_ENTRY_SIZE = 13;

    /// @inheritdoc IRegistryMirror
    bytes32 public immutable programId;
    /// @inheritdoc IRegistryMirror
    bytes32 public immutable registrySourceId;
    /// @inheritdoc IRegistryMirror
    bytes32 public immutable providerLogSourceId;
    /// @inheritdoc IRegistryMirror
    uint64 public immutable syncMaxAge;

    /// @dev Packed per-version state; see `VerifierLib` for the bit layout. A zero entry is a version
    ///      this mirror does not hold, since the pointer is never zero.
    mapping(uint256 version => uint256 entry) private registryEntries;
    mapping(uint256 version => bytes32 root) private registryRoots;
    /// @dev Provider key id -> its record; see `ProviderRecordLib`. Ids count from 1.
    mapping(uint256 keyId => uint256 record) private providerRecords;
    /// @dev The ids of the Molpha signer's keys, oldest first.
    uint32[] private molphaKeyIds;

    bytes32 private providerLogRoot;
    uint32 private registryVersion;
    uint32 private providerLogEntries;
    uint32 private providerKeyCount;

    /// @notice Deploy a mirror that starts at one version and at one length of the provider log.
    /// @dev The mirror computes its root and its log root from the data, so it cannot start with
    ///      records that disagree with them. **Nothing here proves the data is Solana's**: compare
    ///      `getRegistryRoot()` and `getProviderLog()` with the `RegistryState` account before using
    ///      the contract.
    /// @param entries Every provider log entry so far, from the first
    constructor(MirrorConfig memory config, InitialRegistry memory registry, bytes[] memory entries) {
        if (
            config.registrySourceId == 0 || config.providerLogSourceId == 0
                || config.registrySourceId == config.providerLogSourceId || config.maxAge == 0
        ) revert InvalidConfig();
        programId = config.programId;
        registrySourceId = config.registrySourceId;
        providerLogSourceId = config.providerLogSourceId;
        syncMaxAge = config.maxAge;

        if (registry.minSignatures < RegistrySyncLib.MIN_SIGNATURES_FLOOR) revert MinSignaturesTooLow();
        bytes memory table = registry.nodeKeys;
        if (table.length > RegistrySyncLib.TABLE_SIZE || table.length % RegistrySyncLib.KEY_SIZE != 0) {
            revert InvalidNodeTable();
        }
        table = bytes.concat(table, new bytes(RegistrySyncLib.TABLE_SIZE - table.length));
        bytes32 previousRoot = registry.previousRoot;
        if (previousRoot == 0) previousRoot = RegistrySyncLib.registryAnchor(config.programId);
        (address pointer, uint256 slotCount, uint256 liveNodes) = RegistrySyncLib.storeTable(table);
        _storeVersion(
            registry.version,
            RegistrySyncLib.registryRoot(
                previousRoot, registry.version, registry.publishedAt, registry.minSignatures, keccak256(table)
            ),
            VerifierLib.packEntry(pointer, slotCount, liveNodes, registry.minSignatures, registry.publishedAt),
            registry.publishedAt
        );
        registryVersion = registry.version;

        bytes32 logRoot = RegistrySyncLib.providerLogAnchor(config.programId);
        for (uint256 i; i < entries.length; ++i) {
            logRoot = _applyEntry(logRoot, entries[i]);
        }
        _storeLog(logRoot, entries.length);
    }

    // -------------------------------------------------------------------------
    // Verification
    // -------------------------------------------------------------------------

    /// @inheritdoc IVerifier
    function verify(Attestation calldata attestation, uint64 maxAge) external view returns (bool success, uint8 code) {
        // Ordered cheapest-first: calldata-only checks, then storage, then hashing and the curve.
        code = _checkFormat(attestation);
        if (code != VerifyCodes.R_OK) return (false, code);

        // Freshness is defined against wall-clock time, so `block.timestamp` is the intended
        // reference; the caller opts in by passing a non-zero `maxAge` and chooses a window
        // wide enough to absorb the few seconds a proposer could shift it.
        // `timestamp` is unix milliseconds; every clock comparison below is in seconds.
        uint256 ts = VerifierLib.timestampSeconds(attestation.payload.timestamp);
        // forge-lint: disable-start(block-timestamp)
        if (maxAge != 0) {
            if (ts > block.timestamp) return (false, VerifyCodes.R_MALFORMED);
            unchecked {
                if (block.timestamp - ts > maxAge) return (false, VerifyCodes.R_STALE);
            }
        }
        // forge-lint: disable-end(block-timestamp)

        code = _checkRound(attestation, ts);
        return (code == VerifyCodes.R_OK, code);
    }

    // -------------------------------------------------------------------------
    // Sync
    // -------------------------------------------------------------------------

    /// @inheritdoc IRegistryMirror
    function syncNodes(Attestation calldata attestation, bytes[] calldata preimages) external {
        uint256 version = registryVersion;
        uint256 entry = registryEntries[version];

        // Everything about the signature, before anything of the batch is read. It is checked with the
        // node table of this mirror's version, although the attestation is stamped with a later one.
        uint256 ts = _requireSyncAttestation(attestation, registrySourceId);
        _requireFloor(attestation, entry);
        _requireOk(_checkSignature(attestation, entry, ts));

        if (preimages.length == 0) revert EmptyBatch();
        bytes memory before = RegistrySyncLib.loadTable(entry.pointerOf());
        bytes memory table = bytes.concat(before);
        bytes32 root = _applyPreimages(table, preimages, version, entry);
        if (attestation.payload.registryVersion != registryVersion) revert WrongVersion();
        if (attestation.payload.value != root) revert RootMismatch();

        // The batch may not change the key of anyone who signed for it.
        for (uint256 bits = attestation.signature.nodeBitmap; bits != 0; bits &= bits - 1) {
            uint256 slot = bits.ffs();
            (bytes32 x, bytes32 y) = RegistrySyncLib.keyAt(table, slot);
            (bytes32 oldX, bytes32 oldY) = RegistrySyncLib.keyAt(before, slot);
            if (x != oldX || y != oldY) revert SignerNotShared();
        }
    }

    /// @inheritdoc IRegistryMirror
    function syncProviders(Attestation calldata attestation, bytes[] calldata entries) external {
        uint256 ts = _requireSyncAttestation(attestation, providerLogSourceId);
        // An ordinary round over a version this mirror holds, and the floor.
        uint256 entry = registryEntries[attestation.payload.registryVersion];
        if (entry == 0) revert AttestationRejected(VerifyCodes.R_BAD_REGISTRY_VERSION);
        _requireFloor(attestation, entry);
        _requireOk(_checkRound(attestation, ts));

        if (entries.length == 0) revert EmptyBatch();
        bytes32 root = providerLogRoot;
        for (uint256 i; i < entries.length; ++i) {
            root = _applyEntry(root, entries[i]);
        }
        if (attestation.payload.value != root) revert RootMismatch();
        _storeLog(root, providerLogEntries + entries.length);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    /// @inheritdoc IVerifier
    function getRegistryVersion() external view returns (uint256) {
        return registryVersion;
    }

    /// @inheritdoc IVerifier
    function getTotalNodes() external view returns (uint256) {
        return registryEntries[registryVersion].slotCount();
    }

    /// @inheritdoc IVerifier
    function getRegistryRoot() external view returns (bytes32) {
        return registryRoots[registryVersion];
    }

    /// @inheritdoc IVerifier
    function getRegistryRoot(uint256 version) external view returns (bytes32) {
        _existingEntry(version);
        return registryRoots[version];
    }

    /// @inheritdoc IVerifier
    function getRegistryPointer() external view returns (address) {
        return registryEntries[registryVersion].pointerOf();
    }

    /// @inheritdoc IVerifier
    function getRegistryPointer(uint256 version) external view returns (address) {
        return _existingEntry(version).pointerOf();
    }

    /// @inheritdoc IVerifier
    function activatesAt(uint256 version) external view returns (uint256) {
        return _existingEntry(version).publishedAt();
    }

    /// @inheritdoc IVerifier
    function retiredAt(uint256 version) external view returns (uint256) {
        _existingEntry(version);
        return _existingEntry(version + 1).publishedAt();
    }

    /// @inheritdoc IVerifier
    function minSignatures(uint256 version) external view returns (uint256) {
        return _existingEntry(version).minSignatures();
    }

    /// @inheritdoc IVerifier
    function isLatestVersion(uint256 version) external view returns (bool) {
        return _existingEntry(version).isLatest();
    }

    /// @inheritdoc IVerifier
    function isNode(address node) external view returns (bool) {
        bytes memory table = RegistrySyncLib.loadTable(registryEntries[registryVersion].pointerOf());
        for (uint256 slot; slot < RegistrySyncLib.NODE_SLOTS; ++slot) {
            (bytes32 x, bytes32 y) = RegistrySyncLib.keyAt(table, slot);
            if (x | y != 0 && LibSecp256k1.Point(uint256(x), uint256(y)).toAddress() == node) return true;
        }
        return false;
    }

    /// @inheritdoc IVerifier
    function providerOf(uint32 keyId) external view returns (bool known, uint32 memberId) {
        uint256 record = providerRecords[keyId];
        return (record != 0, record.memberId());
    }

    /// @inheritdoc IVerifier
    function getProviderKey(uint32 keyId)
        external
        view
        returns (uint32 memberId, uint64 activeFrom, uint64 revokedAt, bytes32 x, bytes32 y)
    {
        uint256 record = providerRecords[keyId];
        if (record == 0) revert UnknownProviderKey();
        (uint256 px, uint256 py, uint256 from) = record.load();
        // Both times are stored as u64.
        // forge-lint: disable-next-line(unsafe-typecast)
        return (record.memberId(), uint64(from), uint64(record.revokedAt()), bytes32(px), bytes32(py));
    }

    /// @inheritdoc IRegistryMirror
    function getProviderLog() external view returns (uint256 entries, bytes32 root) {
        return (providerLogEntries, providerLogRoot);
    }

    // -------------------------------------------------------------------------
    // Checks. They return a code and never revert, so `verify` stays total.
    // -------------------------------------------------------------------------

    /// @dev What the calldata alone can tell: a well-formed signature and the ordinary quorum rule.
    function _checkFormat(Attestation calldata attestation) private pure returns (uint8) {
        SchnorrSignature calldata sig = attestation.signature;
        uint256 required = attestation.payload.signaturesRequired;
        if (required == 0 || sig.nodeBitmap == 0) return VerifyCodes.R_MALFORMED;
        if (sig.signature == 0 || uint256(sig.signature) >= LibSecp256k1.Q()) return VerifyCodes.R_MALFORMED;
        if (sig.commitment == address(0)) return VerifyCodes.R_MALFORMED;
        // The provider counts as one signer, like a node.
        uint256 signers = uint256(sig.nodeBitmap).popCount() + (sig.providerKeyId == 0 ? 0 : 1);
        return signers < required ? VerifyCodes.R_MALFORMED : VerifyCodes.R_OK;
    }

    /// @dev Everything about a well-formed round that does not depend on this chain's clock: its
    ///      version is held here and accepted rounds at `ts`, its threshold is allowed, and the
    ///      signature is valid.
    function _checkRound(Attestation calldata attestation, uint256 ts) private view returns (uint8) {
        uint256 version = attestation.payload.registryVersion;
        uint256 entry = registryEntries[version];
        if (entry == 0) return VerifyCodes.R_BAD_REGISTRY_VERSION;
        if (ts < entry.publishedAt()) return VerifyCodes.R_NOT_YET_ACTIVE;
        // A superseded version always has a stored successor.
        if (!entry.isLatest() && ts > registryEntries[version + 1].publishedAt() + REGISTRY_GRACE_SECONDS) {
            return VerifyCodes.R_VERSION_EXPIRED;
        }
        if (attestation.payload.signaturesRequired < entry.minSignatures()) return VerifyCodes.R_BAD_QUORUM;
        return _checkSignature(attestation, entry, ts);
    }

    /// @dev The aggregate signature over the ordinary message, with the node keys of `entry`.
    function _checkSignature(Attestation calldata attestation, uint256 entry, uint256 ts) private view returns (uint8) {
        SchnorrSignature calldata sig = attestation.signature;
        uint256 px;
        uint256 py;
        if (sig.providerKeyId != 0) {
            uint256 record = providerRecords[sig.providerKeyId];
            if (record == 0) return VerifyCodes.R_BAD_QUORUM;
            uint256 activeFrom;
            (px, py, activeFrom) = record.load();
            if (!record.activeAt(activeFrom, ts)) return VerifyCodes.R_BAD_QUORUM;
            // No point has x = 0, and to `aggregatePubKey` it would mean "no provider".
            if (px == 0) return VerifyCodes.R_BAD_AGGREGATE;
        }
        (LibSecp256k1.Point memory aggPubKey, bool valid) = entry.aggregatePubKey(sig.nodeBitmap, px, py);
        if (!valid) return VerifyCodes.R_BAD_QUORUM;
        if (aggPubKey.isZeroPoint()) return VerifyCodes.R_BAD_AGGREGATE;

        bytes32 message = attestation.payload.constructMessage(sig.nodeBitmap, sig.providerKeyId);
        if (!aggPubKey.verifySignatureTrusted(message, sig.signature, sig.commitment)) {
            return VerifyCodes.R_BAD_SIGNATURE;
        }
        return VerifyCodes.R_OK;
    }

    // -------------------------------------------------------------------------
    // Sync internals
    // -------------------------------------------------------------------------

    function _requireOk(uint8 code) private pure {
        if (code != VerifyCodes.R_OK) revert AttestationRejected(code);
    }

    /// @dev What both kinds of batch require before the signature is checked: the pinned source, this
    ///      chain's age limit, a well-formed signature, and the Molpha signer.
    /// @return ts The attestation's time in seconds
    function _requireSyncAttestation(Attestation calldata attestation, bytes32 sourceId)
        private
        view
        returns (uint256 ts)
    {
        if (attestation.payload.sourceId != sourceId) revert WrongSource();
        ts = VerifierLib.timestampSeconds(attestation.payload.timestamp);
        // forge-lint: disable-start(block-timestamp)
        if (ts > block.timestamp) revert AttestationFromFuture();
        if (block.timestamp - ts > syncMaxAge) revert AttestationTooOld();
        // forge-lint: disable-end(block-timestamp)
        _requireOk(_checkFormat(attestation));

        uint32 keyId = attestation.signature.providerKeyId;
        // An unknown key reads as member 0; `_checkSignature` refuses it.
        if (keyId == 0 || providerRecords[keyId].memberId() != MOLPHA_SIGNER_ID) revert MolphaSignatureMissing();
    }

    /// @dev Enough node signers for the live nodes of `entry`, whose keys check the signature.
    function _requireFloor(Attestation calldata attestation, uint256 entry) private pure {
        uint256 liveNodes = entry.liveNodes();
        if (
            liveNodes < RegistrySyncLib.MIN_SIGNATURES_FLOOR
                || uint256(attestation.signature.nodeBitmap).popCount() < RegistrySyncLib.syncFloor(liveNodes)
        ) revert BelowSyncFloor();
    }

    /// @dev Applies the preimages on top of `version` and stores every version they lead to.
    /// @param table The node table of `version`; holds the last version's on return
    /// @return root The last version's root
    function _applyPreimages(bytes memory table, bytes[] calldata preimages, uint256 version, uint256 entry)
        private
        returns (bytes32 root)
    {
        root = registryRoots[version];
        bytes32 nodeKeysHash = keccak256(table);
        for (uint256 i; i < preimages.length; ++i) {
            (uint64 publishedAt, uint8 minSigs, uint256 writeCount) =
                RegistrySyncLib.applyPreimage(table, preimages[i], version, entry.publishedAt(), entry.minSignatures());
            registryEntries[version] = entry.superseded();

            (address pointer, uint256 slotCount, uint256 liveNodes) =
                (entry.pointerOf(), entry.slotCount(), entry.liveNodes());
            if (writeCount != 0) {
                nodeKeysHash = keccak256(table);
                (pointer, slotCount, liveNodes) = RegistrySyncLib.storeTable(table);
            }
            ++version;
            // forge-lint: disable-next-line(unsafe-typecast)
            root = RegistrySyncLib.registryRoot(root, uint32(version), publishedAt, minSigs, nodeKeysHash);
            entry = VerifierLib.packEntry(pointer, slotCount, liveNodes, minSigs, publishedAt);
            _storeVersion(version, root, entry, publishedAt);
        }
        // The preimage's version is a u32, so `version` fits.
        // forge-lint: disable-next-line(unsafe-typecast)
        registryVersion = uint32(version);
    }

    function _storeVersion(uint256 version, bytes32 root, uint256 entry, uint64 publishedAt) private {
        registryEntries[version] = entry;
        registryRoots[version] = root;
        emit RegistryAdvanced(version, root, publishedAt);
    }

    function _storeLog(bytes32 root, uint256 entries) private {
        providerLogRoot = root;
        // One entry costs far more gas than 2^-32 of any block.
        // forge-lint: disable-next-line(unsafe-typecast)
        providerLogEntries = uint32(entries);
        emit ProviderLogAdvanced(entries, root);
    }

    /// @dev Applies one provider log entry after checking everything section 3 requires of it.
    /// @return The log root after it
    function _applyEntry(bytes32 previousRoot, bytes memory entry) private returns (bytes32) {
        if (entry.length < REVOKE_ENTRY_SIZE) revert MalformedEntry();
        uint256 op = uint8(entry[0]);
        // `u8 op || u32 keyId || u64 time`, then for an ADD `u32 memberId || x || y`.
        uint256 head = _word(entry, 0);
        // forge-lint: disable-start(unsafe-typecast)
        uint32 keyId = uint32(head >> 216);
        uint64 time = uint64(head >> 152);
        // forge-lint: disable-end(unsafe-typecast)

        if (op == OP_ADD) {
            if (entry.length != ADD_ENTRY_SIZE) revert MalformedEntry();
            // forge-lint: disable-next-line(unsafe-typecast)
            _addProviderKey(keyId, time, uint32(head >> 120), bytes32(_word(entry, 17)), bytes32(_word(entry, 49)));
        } else if (op == OP_REVOKE) {
            if (entry.length != REVOKE_ENTRY_SIZE) revert MalformedEntry();
            _revokeProviderKey(keyId, time);
        } else {
            revert MalformedEntry();
        }
        return RegistrySyncLib.providerLogRoot(previousRoot, entry);
    }

    function _addProviderKey(uint32 keyId, uint64 activeFrom, uint32 memberId, bytes32 x, bytes32 y) private {
        if (keyId != uint256(providerKeyCount) + 1) revert KeyIdNotNext();
        if (activeFrom == 0) revert EntryWithoutTime();
        if (x | y == 0) revert EmptyProviderKey();
        if (keyId == 1 && memberId != MOLPHA_SIGNER_ID) revert MolphaSignerMissing();

        providerKeyCount = keyId;
        providerRecords[keyId] = ProviderRecordLib.store(memberId, activeFrom, x, y);
        if (memberId == MOLPHA_SIGNER_ID) molphaKeyIds.push(keyId);
        emit ProviderKeyAdded(keyId, memberId, activeFrom);
    }

    function _revokeProviderKey(uint32 keyId, uint64 revokedAt) private {
        if (revokedAt == 0) revert EntryWithoutTime();
        uint256 record = providerRecords[keyId];
        if (record == 0 || record.revokedAt() != 0) revert KeyNotRevocable();
        uint32 memberId = record.memberId();
        if (memberId == MOLPHA_SIGNER_ID && !_hasOtherMolphaKey(keyId, revokedAt)) revert MolphaSignerMissing();

        providerRecords[keyId] = record.revokedFrom(revokedAt);
        emit ProviderKeyRevoked(keyId, memberId, revokedAt);
    }

    /// @dev Whether the Molpha signer has a key other than `keyId` that is active at `ts`. Newest
    ///      first: during a rotation that is the first one looked at.
    function _hasOtherMolphaKey(uint32 keyId, uint256 ts) private view returns (bool) {
        for (uint256 i = molphaKeyIds.length; i != 0; --i) {
            uint32 other = molphaKeyIds[i - 1];
            if (other == keyId) continue;
            uint256 record = providerRecords[other];
            (,, uint256 activeFrom) = record.load();
            if (record.activeAt(activeFrom, ts)) return true;
        }
        return false;
    }

    /// @dev The 32 bytes of `data` from `offset`. Bytes past its end are not defined: callers read
    ///      only fields inside `data.length`.
    function _word(bytes memory data, uint256 offset) private pure returns (uint256 word) {
        assembly ("memory-safe") {
            word := mload(add(add(data, 0x20), offset))
        }
    }

    /// @dev Loads a registry entry, reverting when this mirror does not hold the version.
    function _existingEntry(uint256 version) private view returns (uint256 entry) {
        entry = registryEntries[version];
        if (entry == 0) revert InvalidRegistryVersion();
    }
}
