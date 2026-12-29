// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {Verifier} from "../../src/Verifier.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {IRegistryMirror} from "../../src/interfaces/IRegistryMirror.sol";
import {MolphaLib} from "../../src/consumer/MolphaLib.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {ProviderRecordLib} from "../../src/libs/ProviderRecordLib.sol";
import {MolphaLibHarness} from "../consumer/MolphaLibHarness.sol";

/// @title ProviderVectorsTest
/// @notice `verify` and `MolphaLib.verifyProvenance` against the Rust verifier's vectors
///         (`molpha-verifier/tests/fixtures/provider_keys.vectors`, converted by
///         `scripts/convert-vectors.mjs`). The signatures are used verbatim.
/// @dev Each registry of the vectors becomes a mirror at that version, with the provider keys put in
///      by log entries. The key with the large id is written to storage: a log cannot skip to it.
///
///      Rust checks a signature against records it is handed; this contract also owns the registry.
///      So two outcomes differ by design, both stricter here: a threshold below the version's minimum is
///      `R_BAD_QUORUM`, and what the calldata alone shows to be wrong is `R_MALFORMED`.
contract ProviderVectorsTest is Test {
    using stdJson for string;

    uint256 internal constant PROVIDER_RECORDS_SLOT = 2;
    uint64 internal constant PUBLISHED_AT = 1_705_248_421;

    string internal json;
    MolphaLibHarness internal harness;
    Verifier[2] internal mirrors;

    function setUp() public {
        json = vm.readFile("test/fixtures/provider_keys.json");
        harness = new MolphaLibHarness();
        bytes[] memory entries = _entries();
        for (uint256 i; i < 2; ++i) {
            string memory p = string.concat(".registries[", vm.toString(i), "]");
            mirrors[i] = new Verifier(
                IRegistryMirror.MirrorConfig(bytes32(uint256(1)), bytes32(uint256(2)), bytes32(uint256(3)), 1),
                IRegistryMirror.InitialRegistry({
                    version: uint32(json.readUint(string.concat(p, ".version"))),
                    previousRoot: bytes32(uint256(4)),
                    publishedAt: PUBLISHED_AT,
                    minSignatures: 3,
                    nodeKeys: json.readBytes(string.concat(p, ".nodeKeys"))
                }),
                entries
            );
            assertEq(mirrors[i].getTotalNodes(), json.readUint(string.concat(p, ".slotCount")), "slots");
            _injectLargeKey(mirrors[i]);
        }
    }

    function test_everyKeyIsStoredAsInTheVectors() public view {
        for (uint256 i; i < 7; ++i) {
            string memory p = string.concat(".keys[", vm.toString(i), "]");
            (uint32 member, uint64 from, uint64 revoked, bytes32 x, bytes32 y) =
                mirrors[0].getProviderKey(uint32(json.readUint(string.concat(p, ".keyId"))));
            assertEq(member, json.readUint(string.concat(p, ".memberId")), "member");
            assertEq(from, json.readUint(string.concat(p, ".activeFrom")), "from");
            assertEq(revoked, json.readUint(string.concat(p, ".revokedAt")), "revoked");
            assertEq(x, json.readBytes32(string.concat(p, ".x")), "x");
            assertEq(y, json.readBytes32(string.concat(p, ".y")), "y");
        }
    }

    function test_everyCase() public view {
        uint256 cases;
        uint256 accepted;
        for (; vm.keyExistsJson(json, _case(cases)); ++cases) {
            string memory p = _case(cases);
            string memory name = json.readString(string.concat(p, ".name"));
            Verifier mirror = mirrors[json.readUint(string.concat(p, ".registry"))];
            IVerifier.Attestation memory att = _attestation(p, uint32(mirror.getRegistryVersion()));

            uint8 expected = _expected(json.readString(string.concat(p, ".verify")), att);
            (bool ok, uint8 code) = mirror.verify(att, 0);
            assertEq(code, expected, name);
            assertEq(ok, expected == VerifyCodes.R_OK, name);
            if (ok) ++accepted;

            expected = _expected(json.readString(string.concat(p, ".provenance")), att);
            (ok, code) = harness.verifyProvenance(
                IVerifier(address(mirror)), att, 0, uint32(json.readUint(string.concat(p, ".providerId")))
            );
            assertEq(code, expected, string.concat(name, ": provenance"));
            assertEq(ok, expected == VerifyCodes.R_OK, string.concat(name, ": provenance"));
        }
        assertEq(cases, 43, "case count");
        assertGt(accepted, 10, "accepted cases");
    }

    function _case(uint256 i) private pure returns (string memory) {
        return string.concat(".cases[", vm.toString(i), "]");
    }

    function _attestation(string memory p, uint32 version) private view returns (IVerifier.Attestation memory att) {
        att.payload = IVerifier.AttestationPayload({
            value: json.readBytes32(".value"),
            sourceId: json.readBytes32(".sourceId"),
            registryVersion: version,
            signaturesRequired: uint8(json.readUint(string.concat(p, ".required"))),
            timestamp: uint64(json.readUint(string.concat(p, ".timestamp")))
        });
        att.signature = IVerifier.SchnorrSignature({
            signature: json.readBytes32(string.concat(p, ".s")),
            commitment: json.readAddress(string.concat(p, ".commitment")),
            nodeBitmap: uint64(json.readUint(string.concat(p, ".nodeBitmap"))),
            providerKeyId: uint32(json.readUint(string.concat(p, ".providerKeyId")))
        });
    }

    function _expected(string memory outcome, IVerifier.Attestation memory att) private pure returns (uint8) {
        uint256 s = uint256(att.signature.signature);
        if (s == 0 || s >= LibSecp256k1.Q() || att.signature.commitment == address(0) || att.signature.nodeBitmap == 0)
        {
            assertFalse(_same(outcome, "ok"), "Rust refuses it too");
            return VerifyCodes.R_MALFORMED;
        }
        if (_same(outcome, "InsufficientSigners")) return VerifyCodes.R_MALFORMED;
        if (att.payload.signaturesRequired < 3) return VerifyCodes.R_BAD_QUORUM;
        if (_same(outcome, "ok")) return VerifyCodes.R_OK;
        if (_same(outcome, "ProviderAbsent")) return MolphaLib.L_PROVIDER_ABSENT;
        if (_same(outcome, "InvalidAggregateSignature")) return VerifyCodes.R_BAD_SIGNATURE;
        if (
            _same(outcome, "InvalidSignersBitmap") || _same(outcome, "UnknownProviderKey")
                || _same(outcome, "ProviderKeyNotActive") || _same(outcome, "ProviderKeyRevoked")
        ) return VerifyCodes.R_BAD_QUORUM;
        revert(string.concat("unmapped outcome ", outcome));
    }

    function _same(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    /// @dev Keys 1 to 6: an ADD each, then a REVOKE for those the vectors list as revoked.
    function _entries() private view returns (bytes[] memory entries) {
        entries = new bytes[](8);
        uint256 revocations = 6;
        for (uint256 i; i < 6; ++i) {
            string memory p = string.concat(".keys[", vm.toString(i), "]");
            uint32 keyId = uint32(json.readUint(string.concat(p, ".keyId")));
            entries[i] = abi.encodePacked(
                uint8(1),
                keyId,
                uint64(json.readUint(string.concat(p, ".activeFrom"))),
                uint32(json.readUint(string.concat(p, ".memberId"))),
                json.readBytes32(string.concat(p, ".x")),
                json.readBytes32(string.concat(p, ".y"))
            );
            uint64 revokedAt = uint64(json.readUint(string.concat(p, ".revokedAt")));
            if (revokedAt != 0) entries[revocations++] = abi.encodePacked(uint8(2), keyId, revokedAt);
        }
        assertEq(revocations, 8, "keys 2 and 6 are revoked");
    }

    function _injectLargeKey(Verifier mirror) private {
        uint256 record = ProviderRecordLib.store(
            uint32(json.readUint(".keys[6].memberId")),
            uint64(json.readUint(".keys[6].activeFrom")),
            json.readBytes32(".keys[6].x"),
            json.readBytes32(".keys[6].y")
        );
        uint256 keyId = json.readUint(".keys[6].keyId");
        vm.store(address(mirror), keccak256(abi.encode(keyId, PROVIDER_RECORDS_SLOT)), bytes32(record));
    }
}
