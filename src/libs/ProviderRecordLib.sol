// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {SSTORE2} from "solady/utils/SSTORE2.sol";

/// @title ProviderRecordLib
/// @notice One provider key, split into what never changes and what does.
/// @dev The immutable part, `x || y || u64 activeFrom`, is SSTORE2 code. The packed storage word is:
///      bits   0..159   SSTORE2 pointer
///      bits 160..191   memberId (32); member 0 is the Molpha signer
///      bits 192..255   revokedAt, Solana unix seconds (64); 0 while the key is not revoked
///      A zero word is no record, since the pointer is never zero.
library ProviderRecordLib {
    uint256 private constant MEMBER_ID_SHIFT = 160;
    uint256 private constant REVOKED_AT_SHIFT = 192;

    function store(uint32 memberId_, uint64 activeFrom, bytes32 x, bytes32 y) internal returns (uint256 record) {
        address pointer = SSTORE2.write(abi.encodePacked(x, y, activeFrom));
        record = uint256(uint160(pointer)) | (uint256(memberId_) << MEMBER_ID_SHIFT);
    }

    /// @dev Only for a record that is not revoked.
    function revokedFrom(uint256 record, uint64 at) internal pure returns (uint256) {
        return record | (uint256(at) << REVOKED_AT_SHIFT);
    }

    function memberId(uint256 record) internal pure returns (uint32) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(record >> MEMBER_ID_SHIFT);
    }

    function revokedAt(uint256 record) internal pure returns (uint256) {
        return record >> REVOKED_AT_SHIFT;
    }

    /// @dev The key and the second it became active. Zeros for a zero record.
    function load(uint256 record) internal view returns (uint256 x, uint256 y, uint256 activeFrom) {
        assembly ("memory-safe") {
            // `activeFrom` lands on the first 8 bytes of a word past the scratch space, so it is read
            // into free memory. `extcodecopy` drops the upper fields of its address operand.
            let ptr := mload(0x40)
            extcodecopy(record, ptr, 1, 72)
            x := mload(ptr)
            y := mload(add(ptr, 0x20))
            activeFrom := shr(192, mload(add(ptr, 0x40)))
        }
    }

    /// @dev Whether a round dated `ts` (seconds) may carry the key:
    ///      `activeFrom <= ts && (revokedAt == 0 || ts < revokedAt)`. This chain's clock plays no part.
    function activeAt(uint256 record, uint256 activeFrom, uint256 ts) internal pure returns (bool) {
        uint256 revoked = revokedAt(record);
        return activeFrom <= ts && (revoked == 0 || ts < revoked);
    }
}
