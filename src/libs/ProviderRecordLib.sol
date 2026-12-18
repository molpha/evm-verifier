// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

/// @title ProviderRecordLib
/// @notice One provider key record, packed in one storage word.
/// @dev A provider slot holds a sequence of records, one per key it held. A record names the
///      registry versions its key signs for, `[fromVersion, toVersion)`, so every version resolves
///      the slot to the key that was there at that version, however the slot changed since.
///      Layout:
///      bits   0..159   SSTORE2 pointer to the key: `x ‖ y`, 64 bytes, big-endian
///      bits 160..191   provider id
///      bits 192..223   fromVersion: the version that added the key
///      bits 224..255   toVersion: the version that removed it, 0 while it is live
///      A zero word is no record: the pointer of a written record is never zero.
library ProviderRecordLib {
    uint256 private constant ID_SHIFT = 160;
    uint256 private constant FROM_SHIFT = 192;
    uint256 private constant TO_SHIFT = 224;
    uint256 private constant U32 = 0xffffffff;

    /// @dev SSTORE2 data starts after its one-byte STOP prefix.
    uint256 private constant KEY_CODE_OFFSET = 1;

    function pack(address pointer, uint32 providerId, uint256 addedAt) internal pure returns (uint256 record) {
        record = uint256(uint160(pointer)) | (uint256(providerId) << ID_SHIFT) | (addedAt << FROM_SHIFT);
    }

    /// @dev The record with its toVersion set: the key stops signing at `version`.
    function closedAt(uint256 record, uint256 version) internal pure returns (uint256) {
        return record | (version << TO_SHIFT);
    }

    function keyPointer(uint256 record) internal pure returns (address) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return address(uint160(record));
    }

    function id(uint256 record) internal pure returns (uint32) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(record >> ID_SHIFT);
    }

    function fromVersion(uint256 record) internal pure returns (uint256) {
        return (record >> FROM_SHIFT) & U32;
    }

    function toVersion(uint256 record) internal pure returns (uint256) {
        return record >> TO_SHIFT;
    }

    function isLive(uint256 record) internal pure returns (bool) {
        return record != 0 && toVersion(record) == 0;
    }

    /// @dev Whether the record's key signs for `version`. False for the zero record.
    function covers(uint256 record, uint256 version) internal pure returns (bool) {
        if (record == 0) return false;
        uint256 to = toVersion(record);
        return fromVersion(record) <= version && (to == 0 || version < to);
    }

    /// @dev The record's key as affine coordinates: one code read of 64 bytes.
    function key(uint256 record) internal view returns (uint256 x, uint256 y) {
        assembly ("memory-safe") {
            extcodecopy(record, 0x00, KEY_CODE_OFFSET, 64)
            x := mload(0x00)
            y := mload(0x20)
        }
    }
}
