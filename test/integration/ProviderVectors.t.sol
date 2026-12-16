// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {SSTORE2} from "solady/utils/SSTORE2.sol";

import {Verifier} from "../../src/Verifier.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {MolphaLib} from "../../src/consumer/MolphaLib.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {PubkeyBlobLib} from "../../src/libs/PubkeyBlobLib.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";
import {MolphaLibHarness} from "../consumer/MolphaLibHarness.sol";

/// @title ProviderVectorsTest
/// @notice The EVM verifier against the Rust verifier's provider vectors
///         (`molpha-verifier/tests/fixtures/provider_bits.vectors`, converted to
///         `test/fixtures/provider_bits.json` by `scripts/convert-provider-vectors.mjs`).
/// @dev The vectors' signatures are used verbatim, never re-signed here. The registries are built
///      through the real `addNode` / `addProvider` / `removeProvider` path, and every stored key is
///      compared with the vectors' records before any case runs.
///
///      The vectors name the registries v12 (`base`), v13 (`ejected`) and v14 (`reused`); their
///      signed messages commit to those numbers. Building them on the EVM takes more transitions
///      (12 nodes, then one per provider change), so they land on v14, v15 and v16. The test then
///      points the entries of v12..v14 at the built ones with `vm.store`; `registryEntries` is
///      storage slot 0, which `_aliasVersion` checks through `getRegistryPointer` before relying on it.
///
///      Outcome names map as on every chain: `InsufficientSigners` -> `R_MALFORMED`,
///      `InvalidSignersBitmap` -> `R_BAD_QUORUM`, `InvalidAggregateSignature` -> `R_BAD_SIGNATURE`,
///      `ProviderAbsent` -> `MolphaLib.L_PROVIDER_ABSENT`. A threshold of 0 is `R_MALFORMED` here
///      (`InsufficientSigners` in Rust).
contract ProviderVectorsTest is Test {
    using stdJson for string;
    using PubkeyBlobLib for bytes;

    string internal constant FIXTURE_PATH = "test/fixtures/provider_bits.json";
    /// @dev Storage slot of `Verifier.registryEntries`; checked by `_aliasVersion`.
    uint256 internal constant REGISTRY_ENTRIES_SLOT = 0;

    string internal json;
    Verifier internal verifier;
    MolphaLibHarness internal harness;

    /// @dev Registry name -> the EVM version it was built at.
    mapping(string name => uint256 version) internal builtAt;

    function setUp() public {
        json = vm.readFile(FIXTURE_PATH);
        harness = new MolphaLibHarness();
        verifier = new Verifier(address(this));

        // Register at the vectors' time, so each version is active (and its successor within the
        // grace window) at the attestation timestamp.
        vm.warp(json.readUint(".timestampMs") / 1000);

        // Node slot i = testSecret(i + 1); every registry shares the 12 nodes (checked below).
        uint256 nodeCount = json.readUint(".registries.base.nodeCount");
        for (uint256 i; i < nodeCount; ++i) {
            _addNode(MolphaSigLib.testSecret(i + 1));
        }
        assertEq(verifier.getRegistryVersion(), 12);

        // base: providers 7 (slot 1) and 9 (slot 2).
        _addProvider(1, 7);
        _addProvider(2, 9);
        builtAt["base"] = verifier.getRegistryVersion();
        // ejected: provider 7 removed.
        verifier.removeProvider(1);
        builtAt["ejected"] = verifier.getRegistryVersion();
        // reused: provider 11 takes slot 1.
        _addProvider(1, 11);
        builtAt["reused"] = verifier.getRegistryVersion();
    }

    function test_vectors_registriesMatchTheRecords() public view {
        string[] memory names = json.readStringArray(".registryNames");
        assertEq(names.length, 3, "registry count");
        for (uint256 r; r < names.length; ++r) {
            string memory key = string.concat(".registries.", names[r]);
            bytes memory blob = SSTORE2.read(verifier.getRegistryPointer(builtAt[names[r]]));

            bytes32[] memory xs = json.readBytes32Array(string.concat(key, ".keyX"));
            bytes32[] memory ys = json.readBytes32Array(string.concat(key, ".keyY"));
            assertEq(blob.getNodesLength(), xs.length, string.concat(names[r], ": table length"));
            for (uint256 i; i < xs.length; ++i) {
                LibSecp256k1.Point memory p = blob.getNode(i);
                assertEq(bytes32(p.x), xs[i], string.concat(names[r], ": key x"));
                assertEq(bytes32(p.y), ys[i], string.concat(names[r], ": key y"));
            }

            int256[] memory ids = json.readIntArray(string.concat(key, ".providerIds"));
            for (uint256 slot; slot < ids.length; ++slot) {
                (bool known, uint32 id) = verifier.providerIdAt(builtAt[names[r]], slot);
                assertEq(known, ids[slot] >= 0, string.concat(names[r], ": provider slot occupancy"));
                if (known) assertEq(int256(uint256(id)), ids[slot], string.concat(names[r], ": provider id"));
            }
        }
    }

    function test_vectors_everyCaseMatchesTheRustOutcome() public {
        _aliasVersion(json.readUint(".registries.base.version"), builtAt["base"]);
        _aliasVersion(json.readUint(".registries.ejected.version"), builtAt["ejected"]);
        _aliasVersion(json.readUint(".registries.reused.version"), builtAt["reused"]);

        IVerifier v = IVerifier(address(verifier));
        string[] memory names = json.readStringArray(".caseNames");
        assertGt(names.length, 20, "case count");
        for (uint256 c; c < names.length; ++c) {
            string memory key = string.concat(".cases.", names[c]);
            IVerifier.Attestation memory att = _attestation(key);
            uint32 providerId = uint32(json.readUint(string.concat(key, ".providerId")));

            (bool ok, uint8 code) = v.verify(att, 0);
            (bool expectOk, uint8 expectCode) = _expected(json.readString(string.concat(key, ".verify")));
            assertEq(ok, expectOk, string.concat(names[c], ": verify ok"));
            assertEq(code, expectCode, string.concat(names[c], ": verify code"));

            (ok, code) = harness.verifyProvenance(v, att, 0, providerId);
            (expectOk, expectCode) = _expected(json.readString(string.concat(key, ".provenance")));
            assertEq(ok, expectOk, string.concat(names[c], ": provenance ok"));
            assertEq(code, expectCode, string.concat(names[c], ": provenance code"));
        }
    }

    function _attestation(string memory key) internal view returns (IVerifier.Attestation memory att) {
        string memory registry = json.readString(string.concat(key, ".registry"));
        att.payload = IVerifier.AttestationPayload({
            value: json.readBytes32(".value"),
            sourceId: json.readBytes32(".sourceId"),
            registryVersion: uint32(json.readUint(string.concat(".registries.", registry, ".version"))),
            signaturesRequired: uint8(json.readUint(string.concat(key, ".required"))),
            timestamp: uint64(json.readUint(".timestampMs"))
        });
        att.signature = IVerifier.SchnorrSignature({
            signature: json.readBytes32(string.concat(key, ".s")),
            commitment: json.readAddress(string.concat(key, ".commitment")),
            signersBitmap: uint256(json.readBytes32(string.concat(key, ".bitmap")))
        });
    }

    function _expected(string memory outcome) internal pure returns (bool ok, uint8 code) {
        bytes32 h = keccak256(bytes(outcome));
        if (h == keccak256("ok")) return (true, VerifyCodes.R_OK);
        if (h == keccak256("InsufficientSigners")) return (false, VerifyCodes.R_MALFORMED);
        if (h == keccak256("InvalidSignersBitmap")) return (false, VerifyCodes.R_BAD_QUORUM);
        if (h == keccak256("InvalidAggregateSignature")) return (false, VerifyCodes.R_BAD_SIGNATURE);
        if (h == keccak256("ProviderAbsent")) return (false, MolphaLib.L_PROVIDER_ABSENT);
        revert(string.concat("unmapped outcome ", outcome));
    }

    /// @dev Makes version `alias_` read exactly as version `built` does.
    function _aliasVersion(uint256 alias_, uint256 built) internal {
        address pointer = verifier.getRegistryPointer(built);
        bytes32 entry = vm.load(address(verifier), keccak256(abi.encode(built, REGISTRY_ENTRIES_SLOT)));
        assertTrue(entry != bytes32(0), "built entry found at the assumed storage slot");
        vm.store(address(verifier), keccak256(abi.encode(alias_, REGISTRY_ENTRIES_SLOT)), entry);
        assertEq(verifier.getRegistryPointer(alias_), pointer, "alias reads the built registry");
    }

    function _addNode(uint256 secret) internal {
        bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));
        verifier.addNode(compressed, MolphaSigLib.proofOfPossession(address(verifier), compressed, secret));
    }

    /// @dev Provider id = testSecret(200 + id), as in the vectors.
    function _addProvider(uint256 slot, uint32 id) internal {
        uint256 secret = MolphaSigLib.testSecret(200 + id);
        bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));
        verifier.addProvider(
            slot, compressed, MolphaSigLib.providerProofOfPossession(address(verifier), compressed, secret), id
        );
    }
}
