// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {Script} from "forge-std/Script.sol";

import {IVerifier} from "../src/interfaces/IVerifier.sol";
import {LibSecp256k1} from "../src/libs/LibSecp256k1.sol";
import {MolphaSigLib} from "../src/test-utils/MolphaSigLib.sol";

/// @notice Regenerates `test/fixtures/attestation.json`, the consumer-SDK cross-VM parity vector.
/// @dev Run with `forge script script/GenerateAttestationFixture.s.sol`. The nodes hold
///      `testSecret(1)` to `testSecret(12)`, as in the Rust fixtures. Regenerate only when the wire
///      format or the fixture inputs change on purpose; `AttestationFixtureJson.t.sol` is what proves
///      the committed file still holds.
contract GenerateAttestationFixture is Script {
    uint256 internal constant NODE_COUNT = 12;
    uint32 internal constant REGISTRY_VERSION = 12;
    uint8 internal constant MIN_SIGNATURES = 3;
    uint8 internal constant SIGNATURES_REQUIRED = 5;
    /// @dev Key 1 is the Molpha signer's, key 2 is provider 7's.
    uint32 internal constant PROVIDER_KEY_ID = 2;
    /// @dev Unix milliseconds; the registry was published in the same second.
    uint64 internal constant TIMESTAMP = 1_700_000_000_000;
    bytes32 internal constant SOURCE_ID = keccak256("MOLPHA_CONSUMER_SDK_SOURCE");

    function run() external {
        // Kind A: the result word itself, a negative int256 so sign extension is exercised. Four nodes
        // and a provider sign it.
        IVerifier.Attestation memory kindA = _build(bytes32(uint256(int256(-1234))), 0x53, PROVIDER_KEY_ID);

        // Kind B: keccak256 over an ABI-encoded three-field tuple. Five nodes sign it.
        // casting to 'bytes32' is safe because "molpha" is a 6-byte literal, well under 32.
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes memory encodedFields = abi.encode(uint256(42), bytes32("molpha"), "cross-vm");
        IVerifier.Attestation memory kindB = _build(keccak256(encodedFields), 0x153, 0);

        vm.writeFile(
            "test/fixtures/attestation.json",
            string.concat(
                _header(),
                _case("kindA-int256", "A", kindA, "", '"asInt256": "-1234"'),
                ",\n",
                _case("kindB-tuple", "B", kindB, encodedFields, '"tuple": [42, "molpha", "cross-vm"]'),
                "\n  ]\n}\n"
            )
        );
    }

    /// @dev Split out of `run` so each frame stays shallow enough for `--ir-minimum`, which the
    ///      repo's `forge coverage` workflow uses.
    function _header() private view returns (string memory) {
        bytes memory nodeKeys;
        for (uint256 i; i < NODE_COUNT; ++i) {
            nodeKeys = bytes.concat(nodeKeys, _key(MolphaSigLib.testSecret(i + 1)));
        }
        return string.concat(
            "{\n",
            '  "producer": "molpha-evm-verifier",\n',
            '  "payloadKind": "consumer-sdk-attestation-vector",\n',
            '  "version": 2,\n',
            '  "note": "messageHash and replayKey are the cross-VM parity anchors.",\n',
            '  "registry": {\n    "version": ',
            vm.toString(uint256(REGISTRY_VERSION)),
            ',\n    "publishedAt": ',
            vm.toString(uint256(TIMESTAMP / 1000)),
            ',\n    "minSignatures": ',
            vm.toString(uint256(MIN_SIGNATURES)),
            ',\n    "nodeKeys": "',
            vm.toString(nodeKeys),
            '",\n    "providerLog": [\n      "',
            vm.toString(_addEntry(1, 0)),
            '",\n      "',
            vm.toString(_addEntry(PROVIDER_KEY_ID, 7)),
            '"\n    ]\n  },\n  "cases": [\n'
        );
    }

    function _addEntry(uint32 keyId, uint32 memberId) private view returns (bytes memory) {
        return abi.encodePacked(uint8(1), keyId, uint64(TIMESTAMP / 1000), memberId, _key(_providerSecret(keyId)));
    }

    function _providerSecret(uint32 keyId) private pure returns (uint256) {
        return MolphaSigLib.testSecret(200 + keyId);
    }

    function _key(uint256 secret) private view returns (bytes memory) {
        LibSecp256k1.Point memory p = MolphaSigLib.publicKey(secret);
        return abi.encodePacked(p.x, p.y);
    }

    function _build(bytes32 value, uint64 nodes, uint32 keyId) private view returns (IVerifier.Attestation memory) {
        uint256 secret = keyId == 0 ? 0 : _providerSecret(keyId);
        for (uint256 i; i < NODE_COUNT; ++i) {
            if ((nodes >> i) & 1 != 0) secret = addmod(secret, MolphaSigLib.testSecret(i + 1), LibSecp256k1.Q());
        }
        IVerifier.AttestationPayload memory payload = IVerifier.AttestationPayload({
            value: value,
            sourceId: SOURCE_ID,
            registryVersion: REGISTRY_VERSION,
            signaturesRequired: SIGNATURES_REQUIRED,
            timestamp: TIMESTAMP
        });
        return MolphaSigLib.attest(payload, nodes, keyId, secret);
    }

    function _case(
        string memory name,
        string memory kind,
        IVerifier.Attestation memory att,
        bytes memory encodedFields,
        string memory extra
    ) private pure returns (string memory) {
        return string.concat(
            "    {\n",
            '      "name": "',
            name,
            '",\n      "kind": "',
            kind,
            '",\n',
            bytes(encodedFields).length == 0
                ? ""
                : string.concat('      "encodedFields": "', vm.toString(encodedFields), '",\n'),
            '      "attestation": {\n',
            _payloadJson(att.payload),
            _signatureJson(att.signature),
            "      },\n",
            _policyJson(att.payload.sourceId),
            _expectedJson(att, extra),
            "    }"
        );
    }

    function _payloadJson(IVerifier.AttestationPayload memory p) private pure returns (string memory) {
        return string.concat(
            '        "payload": {\n          "value": "',
            vm.toString(p.value),
            '",\n          "sourceId": "',
            vm.toString(p.sourceId),
            '",\n          "registryVersion": ',
            vm.toString(uint256(p.registryVersion)),
            ',\n          "signaturesRequired": ',
            vm.toString(uint256(p.signaturesRequired)),
            ',\n          "timestamp": ',
            vm.toString(uint256(p.timestamp)),
            "\n        },\n"
        );
    }

    function _signatureJson(IVerifier.SchnorrSignature memory sig) private pure returns (string memory) {
        return string.concat(
            '        "signature": {\n          "signature": "',
            vm.toString(sig.signature),
            '",\n          "commitment": "',
            vm.toString(sig.commitment),
            '",\n          "nodeBitmap": ',
            vm.toString(uint256(sig.nodeBitmap)),
            ',\n          "providerKeyId": ',
            vm.toString(uint256(sig.providerKeyId)),
            "\n        }\n"
        );
    }

    function _policyJson(bytes32 sourceId) private pure returns (string memory) {
        return string.concat(
            '      "policy": { "sourceId": "',
            vm.toString(sourceId),
            '", "minSignatures": ',
            vm.toString(uint256(SIGNATURES_REQUIRED)),
            ', "maxAge": 0 },\n'
        );
    }

    function _expectedJson(IVerifier.Attestation memory att, string memory extra) private pure returns (string memory) {
        return string.concat(
            '      "expected": {\n',
            '        "verifyOk": true,\n        "verifyCode": 0,\n        "libOk": true,\n        "libCode": 0,\n',
            '        "messageHash": "',
            vm.toString(MolphaSigLib.message(att.payload, att.signature.nodeBitmap, att.signature.providerKeyId)),
            '",\n        "replayKey": "',
            vm.toString(keccak256(abi.encodePacked(att.payload.sourceId, att.payload.timestamp))),
            '",\n        ',
            extra,
            "\n      }\n"
        );
    }
}
