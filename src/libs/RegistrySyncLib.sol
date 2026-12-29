// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {SSTORE2} from "solady/utils/SSTORE2.sol";

import {IRegistryMirror} from "../interfaces/IRegistryMirror.sol";

/// @title RegistrySyncLib
/// @notice The registry-sync encoding: hashes, wire parsing and the node table in memory.
/// @dev Implements `docs/registry-sync.md` of molpha-verifier, sections 1 to 5. The Rust reference is
///      `src/registry_sync.rs` there; both run the same vectors (`test/integration/RegistrySyncVectors.t.sol`).
library RegistrySyncLib {
    bytes32 private constant REGISTRY_ROOT_PREFIX = keccak256("MOLPHA_REGISTRY_ROOT_V1");
    bytes32 private constant PROVIDER_LOG_PREFIX = keccak256("MOLPHA_PROVIDER_LOG_V1");

    uint256 internal constant NODE_SLOTS = 64;
    uint256 internal constant KEY_SIZE = 64;
    /// @dev All 64 slots, 4,096 bytes: what `nodeKeysHash` covers.
    uint256 internal constant TABLE_SIZE = 4096;
    /// @dev The lowest `minSignatures` a version may carry.
    uint256 internal constant MIN_SIGNATURES_FLOOR = 3;

    /// @dev `u32 version || u64 publishedAt || u8 minSignatures || u8 writeCount`, then the writes.
    uint256 private constant PREIMAGE_HEADER_SIZE = 14;
    /// @dev `u8 slot || key[64]`.
    uint256 private constant WRITE_SIZE = 65;

    // ---- Hashes ----

    /// @dev What the first version with a root uses as its previous root. The string is hashed as is.
    function registryAnchor(bytes32 programId) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("MOLPHA_REGISTRY_ANCHOR_V1", programId));
    }

    /// @dev The provider log's root before its first entry.
    function providerLogAnchor(bytes32 programId) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("MOLPHA_PROVIDER_ANCHOR_V1", programId));
    }

    function registryRoot(
        bytes32 previousRoot,
        uint32 version,
        uint64 publishedAt,
        uint8 minSignatures,
        bytes32 nodeKeysHash
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encodePacked(REGISTRY_ROOT_PREFIX, previousRoot, version, publishedAt, minSignatures, nodeKeysHash)
        );
    }

    function providerLogRoot(bytes32 previousRoot, bytes memory entry) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(PROVIDER_LOG_PREFIX, previousRoot, entry));
    }

    // ---- Rules ----

    /// @dev Node signers a mirror with `liveNodes` live nodes needs for a batch: `2f + 1` with
    ///      `f = (liveNodes - 1) / 3`, at least 3 and at most 18. Only for `liveNodes >= 3`; with
    ///      fewer no batch can be accepted.
    function syncFloor(uint256 liveNodes) internal pure returns (uint256 floor) {
        floor = 2 * ((liveNodes - 1) / 3) + 1;
        if (floor < 3) return 3;
        if (floor > 18) return 18;
    }

    // ---- Node table: 64 keys of 64 bytes, always full length in memory ----

    /// @dev The table behind `pointer`, padded to all 64 slots.
    function loadTable(address pointer) internal view returns (bytes memory table) {
        table = new bytes(TABLE_SIZE);
        assembly ("memory-safe") {
            // Past the end of the code `extcodecopy` writes zeros: the slots after the last live one.
            extcodecopy(pointer, add(table, 0x20), 1, TABLE_SIZE)
        }
    }

    /// @dev Stores the table up to its last live slot and counts it.
    function storeTable(bytes memory table) internal returns (address pointer, uint256 slotCount, uint256 liveNodes) {
        for (uint256 slot; slot < NODE_SLOTS; ++slot) {
            (bytes32 x, bytes32 y) = keyAt(table, slot);
            if (x | y == 0) continue;
            slotCount = slot + 1;
            ++liveNodes;
        }
        // SSTORE2 stores a whole `bytes`: shorten this one for the call, then restore it.
        assembly ("memory-safe") {
            mstore(table, shl(6, slotCount))
        }
        pointer = SSTORE2.write(table);
        assembly ("memory-safe") {
            mstore(table, TABLE_SIZE)
        }
    }

    /// @dev `slot` must be below 64.
    function keyAt(bytes memory table, uint256 slot) internal pure returns (bytes32 x, bytes32 y) {
        assembly ("memory-safe") {
            let at := add(add(table, 0x20), shl(6, slot))
            x := mload(at)
            y := mload(add(at, 0x20))
        }
    }

    // ---- Wire formats ----

    /// @dev Applies one preimage's writes to `table`, in place, after checking everything section 2
    ///      requires of it.
    /// @return publishedAt The new version's publish time.
    /// @return minSignatures The new version's `minSignatures`.
    /// @return writeCount How many slots changed; 0 leaves the table as it was.
    function applyPreimage(
        bytes memory table,
        bytes calldata preimage,
        uint256 currentVersion,
        uint256 currentPublishedAt,
        uint256 currentMinSignatures
    ) internal pure returns (uint64 publishedAt, uint8 minSignatures, uint256 writeCount) {
        if (preimage.length < PREIMAGE_HEADER_SIZE) revert IRegistryMirror.MalformedPreimage();
        writeCount = uint8(preimage[13]);
        if (preimage.length != PREIMAGE_HEADER_SIZE + writeCount * WRITE_SIZE) {
            revert IRegistryMirror.MalformedPreimage();
        }

        if (uint32(bytes4(preimage[0:4])) != currentVersion + 1) revert IRegistryMirror.VersionNotNext();
        publishedAt = uint64(bytes8(preimage[4:12]));
        if (publishedAt < currentPublishedAt) revert IRegistryMirror.PublishedAtDecreased();
        minSignatures = uint8(preimage[12]);
        if (minSignatures < MIN_SIGNATURES_FLOOR) revert IRegistryMirror.MinSignaturesTooLow();
        if (writeCount == 0 && minSignatures == currentMinSignatures) revert IRegistryMirror.EmptyVersion();

        uint256 nextSlot; // the lowest slot the next write may name
        for (uint256 i; i < writeCount; ++i) {
            bytes calldata write = preimage[PREIMAGE_HEADER_SIZE + i * WRITE_SIZE:][:WRITE_SIZE];
            uint256 slot = uint8(write[0]);
            if (slot < nextSlot) revert IRegistryMirror.WritesNotOrdered();
            if (slot >= NODE_SLOTS) revert IRegistryMirror.SlotOutOfRange();
            nextSlot = slot + 1;

            bytes32 x = bytes32(write[1:33]);
            bytes32 y = bytes32(write[33:65]);
            (bytes32 oldX, bytes32 oldY) = keyAt(table, slot);
            if (x == oldX && y == oldY) revert IRegistryMirror.WriteWithoutChange();
            assembly ("memory-safe") {
                let at := add(add(table, 0x20), shl(6, slot))
                mstore(at, x)
                mstore(add(at, 0x20), y)
            }
        }
    }
}
