// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";

import {ProviderRecordLib} from "../../src/libs/ProviderRecordLib.sol";
import {VerifierLib} from "../../src/libs/VerifierLib.sol";

/// @notice The two packed storage words: every field survives next to any others.
contract PackingTest is Test {
    using VerifierLib for uint256;
    using ProviderRecordLib for uint256;

    function testFuzz_registryEntry(
        address pointer,
        uint8 slotCount,
        uint8 liveNodes,
        uint8 minSignatures,
        uint64 publishedAt
    ) public pure {
        uint256 entry = VerifierLib.packEntry(pointer, slotCount, liveNodes, minSignatures, publishedAt);
        for (uint256 i; i < 2; ++i) {
            assertEq(entry.pointerOf(), pointer);
            assertEq(entry.slotCount(), slotCount);
            assertEq(entry.liveNodes(), liveNodes);
            assertEq(entry.minSignatures(), minSignatures);
            assertEq(entry.publishedAt(), publishedAt);
            assertEq(entry.isLatest(), i == 0);
            entry = entry.superseded();
        }
    }

    function testFuzz_providerRecord(uint32 memberId, uint64 activeFrom, uint64 revokedAt, bytes32 x, bytes32 y)
        public
    {
        uint256 record = ProviderRecordLib.store(memberId, activeFrom, x, y);
        assertEq(record.revokedAt(), 0);
        record = record.revokedFrom(revokedAt);
        assertEq(record.memberId(), memberId);
        assertEq(record.revokedAt(), revokedAt);
        (uint256 px, uint256 py, uint256 from) = record.load();
        assertEq(bytes32(px), x);
        assertEq(bytes32(py), y);
        assertEq(from, activeFrom);
    }

    function test_aZeroRecordLoadsZeros() public view {
        (uint256 x, uint256 y, uint256 from) = uint256(0).load();
        assertEq(x | y | from, 0);
    }
}
