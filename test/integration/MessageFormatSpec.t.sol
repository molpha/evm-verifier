// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";

import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {VerifierLib} from "../../src/libs/VerifierLib.sol";

/// @dev `constructMessage` takes calldata, so it needs an external frame.
contract MessagePreimageHarness {
    function message(IVerifier.AttestationPayload calldata payload, uint64 nodeBitmap, uint32 providerKeyId)
        external
        pure
        returns (bytes32)
    {
        return VerifierLib.constructMessage(payload, nodeBitmap, providerKeyId);
    }
}

/// @title MessageFormatSpec
/// @notice Pins the wire format documented in `docs/message-format.md` to literal digests.
/// @dev Most tests build their preimages with a helper that mirrors the contract, so a matching change
///      on both sides would go unnoticed. The expected values below were computed outside Solidity from the
///      byte layout in the spec, which makes them an independent check on the encoding and a
///      concrete target for the off-chain signer.
contract MessageFormatSpecTest is Test {
    MessagePreimageHarness internal harness = new MessagePreimageHarness();

    // Fixed vector; the digests below are only valid for exactly these values.
    bytes32 internal constant SOURCE_ID = bytes32(uint256(1));
    uint32 internal constant REGISTRY_VERSION = 7;
    uint8 internal constant SIGNATURES_REQUIRED = 3;
    uint64 internal constant NODE_BITMAP = 0x83; // nodes 0, 1 and 7, per the spec's example
    uint32 internal constant PROVIDER_KEY_ID = 2;
    bytes32 internal constant VALUE = bytes32(uint256(0xdeadbeef));
    uint64 internal constant TIMESTAMP = 1_699_965_440_000; // unix ms; second 0x65536a00

    bytes32 internal constant EXPECTED_MESSAGE = 0x40b868974833aab69c57fa87d578b0b235cd42d3f827d36f71be0d6d44f77965;

    function _update() internal pure returns (IVerifier.AttestationPayload memory) {
        return IVerifier.AttestationPayload({
            sourceId: SOURCE_ID,
            registryVersion: REGISTRY_VERSION,
            signaturesRequired: SIGNATURES_REQUIRED,
            value: VALUE,
            timestamp: TIMESTAMP
        });
    }

    // ---------------------------------------------------------------------
    // Domain separators
    // ---------------------------------------------------------------------

    /// @dev Part of the cross-chain contract; a typo would silently fork the protocol from the signers.
    function test_messagePrefix_matchesItsDocumentedString() public pure {
        assertEq(keccak256("MOLPHA_MESSAGE_V2"), 0x213152507e897725c92623f6dce814e81ee7cdbd3a460c68d687de9936c3ab19);
    }

    // ---------------------------------------------------------------------
    // Signed message
    // ---------------------------------------------------------------------

    function test_constructMessage_matchesTheSpecifiedDigest() public view {
        assertEq(harness.message(_update(), NODE_BITMAP, PROVIDER_KEY_ID), EXPECTED_MESSAGE);
    }

    /// @dev Field widths are the part cross-language implementations get wrong most easily:
    ///      `abi.encodePacked` writes `registryVersion` as 4 bytes, `signaturesRequired` as one,
    ///      and `timestamp` as 8, not as 32-byte words.
    function test_constructMessage_isSensitiveToFieldWidths() public view {
        bytes32 actual = harness.message(_update(), NODE_BITMAP, PROVIDER_KEY_ID);

        bytes32 wordWidthVersion = keccak256(
            abi.encodePacked(
                keccak256("MOLPHA_MESSAGE_V2"),
                VALUE,
                SOURCE_ID,
                uint256(REGISTRY_VERSION),
                SIGNATURES_REQUIRED,
                TIMESTAMP,
                NODE_BITMAP,
                PROVIDER_KEY_ID
            )
        );
        assertTrue(actual != wordWidthVersion, "registryVersion must be encoded as uint32");

        bytes32 wordWidthQuorum = keccak256(
            abi.encodePacked(
                keccak256("MOLPHA_MESSAGE_V2"),
                VALUE,
                SOURCE_ID,
                REGISTRY_VERSION,
                uint32(SIGNATURES_REQUIRED),
                TIMESTAMP,
                NODE_BITMAP,
                PROVIDER_KEY_ID
            )
        );
        assertTrue(actual != wordWidthQuorum, "signaturesRequired must be encoded as uint8");

        bytes32 wordWidthTimestamp = keccak256(
            abi.encodePacked(
                keccak256("MOLPHA_MESSAGE_V2"),
                VALUE,
                SOURCE_ID,
                REGISTRY_VERSION,
                SIGNATURES_REQUIRED,
                uint256(TIMESTAMP),
                NODE_BITMAP,
                PROVIDER_KEY_ID
            )
        );
        assertTrue(actual != wordWidthTimestamp, "timestamp must be encoded as uint64");

        bytes32 wordWidthBitmap = keccak256(
            abi.encodePacked(
                keccak256("MOLPHA_MESSAGE_V2"),
                VALUE,
                SOURCE_ID,
                REGISTRY_VERSION,
                SIGNATURES_REQUIRED,
                TIMESTAMP,
                uint256(NODE_BITMAP),
                PROVIDER_KEY_ID
            )
        );
        assertTrue(actual != wordWidthBitmap, "nodeBitmap must be encoded as uint64");
    }

    /// @dev Byte-for-byte fixture shared with `molpha-verifier/tests/fixtures/mod.rs` and the SDK.
    function test_constructMessage_matchesRustAndSdkSharedVector() public view {
        IVerifier.AttestationPayload memory payload = IVerifier.AttestationPayload({
            value: 0x12cd90a4cd4351a26f2bd02583d791ae1b1a3285853a3315e718db8d7b85a62d,
            sourceId: 0x41b87cd1b00231a5caebdfbc3e352d92bb0ec116335cc3544278a4bac95071a7,
            registryVersion: 12,
            signaturesRequired: 5,
            timestamp: 1_705_257_421_000
        });
        assertEq(
            harness.message(payload, 0x0fa8, 0), 0x1913baf4a050d0cfeabccaaef762f61aefb09436dc87d5f42fd136481c6c2cf6
        );
    }

    /// @dev Every signed field has to reach the digest, or it could be swapped after signing.
    function test_constructMessage_dependsOnEverySignedField() public view {
        bytes32 base = harness.message(_update(), NODE_BITMAP, PROVIDER_KEY_ID);

        IVerifier.AttestationPayload memory update = _update();
        update.sourceId = bytes32(uint256(2));
        assertTrue(harness.message(update, NODE_BITMAP, PROVIDER_KEY_ID) != base, "sourceId");

        update = _update();
        update.registryVersion = REGISTRY_VERSION + 1;
        assertTrue(harness.message(update, NODE_BITMAP, PROVIDER_KEY_ID) != base, "registryVersion");

        update = _update();
        update.signaturesRequired = SIGNATURES_REQUIRED + 1;
        assertTrue(harness.message(update, NODE_BITMAP, PROVIDER_KEY_ID) != base, "signaturesRequired");

        update = _update();
        update.value = bytes32(uint256(0xfeed));
        assertTrue(harness.message(update, NODE_BITMAP, PROVIDER_KEY_ID) != base, "value");

        update = _update();
        update.timestamp = TIMESTAMP + 1;
        assertTrue(harness.message(update, NODE_BITMAP, PROVIDER_KEY_ID) != base, "timestamp");

        assertTrue(harness.message(_update(), NODE_BITMAP | 0x100, PROVIDER_KEY_ID) != base, "nodeBitmap");
        assertTrue(harness.message(_update(), NODE_BITMAP, PROVIDER_KEY_ID + 1) != base, "providerKeyId");
    }
}
