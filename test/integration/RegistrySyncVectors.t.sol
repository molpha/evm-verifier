// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {stdJson} from "forge-std/StdJson.sol";

import {Verifier} from "../../src/Verifier.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {IRegistryMirror} from "../../src/interfaces/IRegistryMirror.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {RegistrySyncLib} from "../../src/libs/RegistrySyncLib.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";

contract RegistrySyncHarness {
    function applyPreimage(
        bytes memory table,
        bytes calldata preimage,
        uint256 version,
        uint256 publishedAt,
        uint256 minSignatures
    ) external pure returns (bytes32 nodeKeysHash) {
        RegistrySyncLib.applyPreimage(table, preimage, version, publishedAt, minSignatures);
        return keccak256(table);
    }

    function syncFloor(uint256 liveNodes) external pure returns (uint256) {
        return RegistrySyncLib.syncFloor(liveNodes);
    }
}

/// @title RegistrySyncVectorsTest
/// @notice The mirror against the Rust reference's vectors
///         (`molpha-verifier/tests/fixtures/registry_sync.vectors`, converted by
///         `scripts/convert-vectors.mjs`): roots, logs, malformed data, and whole batches with their
///         real signatures.
/// @dev Every accepted batch must be accepted here and every refused one refused. The reason is
///      compared too, through `_reasons`: this contract checks the signature before it reads the batch,
///      so where two rules refuse the same batch it may name the other one.
contract RegistrySyncVectorsTest is VerifierTestBase {
    using stdJson for string;

    uint32 internal constant FIRST_VERSION = 7;

    // The records of the JSON file.
    struct Version {
        uint32 version;
        uint64 publishedAt;
        uint8 minSignatures;
        bytes32 previousRoot;
        bytes32 nodeKeysHash;
        bytes32 root;
        bytes preimage;
        bytes nodeKeys;
    }

    struct LogLine {
        bytes entry;
        bytes32 root;
    }

    struct Reject {
        string name;
        uint256 version;
        bytes preimage;
        string reason;
    }

    struct LogReject {
        string name;
        uint256 logEntries;
        bytes entry;
        string reason;
    }

    struct Batch {
        string name;
        uint32 version;
        uint64 successorPublishedAt;
        uint256 logEntries;
        uint256 clock;
        uint64 maxAge;
        IVerifier.Attestation attestation;
        string outcome;
        bytes[] items;
    }

    struct Window {
        string name;
        uint64 timestamp;
        uint64 publishedAt;
        uint64 successorPublishedAt;
        bool accepted;
    }

    string internal constant VERSION_TYPE =
        "Version(uint32 version,uint64 publishedAt,uint8 minSignatures,bytes32 previousRoot,bytes32 nodeKeysHash,bytes32 root,bytes preimage,bytes nodeKeys)";
    string internal constant BATCH_TYPE =
        "Batch(string name,uint32 version,uint64 successorPublishedAt,uint256 logEntries,uint256 clock,uint64 maxAge,Attestation attestation,string outcome,bytes[] items)Attestation(AttestationPayload payload,SchnorrSignature signature)AttestationPayload(bytes32 value,bytes32 sourceId,uint32 registryVersion,uint8 signaturesRequired,uint64 timestamp)SchnorrSignature(bytes32 signature,address commitment,uint64 nodeBitmap,uint32 providerKeyId)";

    string internal json;
    RegistrySyncHarness internal harness;

    function setUp() public override {
        json = vm.readFile("test/fixtures/registry_sync.json");
        harness = new RegistrySyncHarness();
    }

    // ---- Roots ----

    /// @dev The constructor computes the root itself, so this checks the encoding and the table hash.
    function test_aMirrorDeployedAtAnyVersionHasItsRoot() public {
        Version[] memory versions = _versions();
        LogLine[] memory log = _log();
        assertEq(versions.length, 9);
        for (uint256 i; i < versions.length; ++i) {
            Verifier mirror = _mirror(versions[i], log, 0, 3600);
            assertEq(mirror.getRegistryVersion(), FIRST_VERSION + i);
            assertEq(mirror.getRegistryRoot(), versions[i].root, "root");
            assertEq(keccak256(versions[i].nodeKeys), versions[i].nodeKeysHash, "node table");
        }
    }

    /// @dev The first version has no previous root on Solana; both ways to say so agree.
    function test_theFirstVersionStartsFromTheAnchor() public {
        Version memory first = _versions()[0];
        assertEq(RegistrySyncLib.registryAnchor(json.readBytes32(".programId")), first.previousRoot, "anchor");
        first.previousRoot = 0;
        assertEq(_mirror(first, _log(), 0, 3600).getRegistryRoot(), first.root);
    }

    function test_everyPreimageLeadsToTheNextTable() public view {
        Version[] memory versions = _versions();
        for (uint256 i = 1; i < versions.length; ++i) {
            Version memory from = versions[i - 1];
            bytes32 hash = harness.applyPreimage(
                from.nodeKeys, versions[i].preimage, from.version, from.publishedAt, from.minSignatures
            );
            assertEq(hash, versions[i].nodeKeysHash);
        }
    }

    function test_everyLogRoot() public {
        Version memory first = _versions()[0];
        LogLine[] memory log = _log();
        assertEq(log.length, 8);
        for (uint256 i; i < log.length; ++i) {
            (uint256 entries, bytes32 root) = _mirror(first, log, i, 3600).getProviderLog();
            assertEq(entries, i);
            assertEq(root, log[i].root, "log root");
        }
    }

    // ---- Malformed data ----

    function test_everyRefusedPreimage() public {
        Reject[] memory rejects = abi.decode(
            vm.parseJsonTypeArray(json, ".rejects", "Reject(string name,uint256 version,bytes preimage,string reason)"),
            (Reject[])
        );
        assertEq(rejects.length, 14);
        Version[] memory versions = _versions();
        for (uint256 i; i < rejects.length; ++i) {
            Version memory from = versions[rejects[i].version - FIRST_VERSION];
            try harness.applyPreimage(
                from.nodeKeys, rejects[i].preimage, from.version, from.publishedAt, from.minSignatures
            ) {
                revert(rejects[i].name);
            } catch (bytes memory error) {
                assertEq(error, _error(rejects[i].reason), rejects[i].name);
            }
        }
    }

    function test_everyRefusedEntry() public {
        LogReject[] memory rejects = abi.decode(
            vm.parseJsonTypeArray(
                json, ".logRejects", "LogReject(string name,uint256 logEntries,bytes entry,string reason)"
            ),
            (LogReject[])
        );
        assertEq(rejects.length, 20);
        IRegistryMirror.InitialRegistry memory registry = _registry(_versions()[0]);
        LogLine[] memory log = _log();
        for (uint256 i; i < rejects.length; ++i) {
            bytes[] memory entries = new bytes[](rejects[i].logEntries + 1);
            for (uint256 e; e < rejects[i].logEntries; ++e) {
                entries[e] = log[e + 1].entry;
            }
            entries[rejects[i].logEntries] = rejects[i].entry;
            try new Verifier(_vectorConfig(3600), registry, entries) {
                revert(rejects[i].name);
            } catch (bytes memory error) {
                assertEq(error, _error(rejects[i].reason), rejects[i].name);
            }
        }
    }

    // ---- Batches ----

    function test_everyNodeBatch() public {
        assertEq(_runBatches(".syncs", 37, true), _accepted(".syncs"));
    }

    function test_everyProviderBatch() public {
        assertEq(_runBatches(".psyncs", 26, false), _accepted(".psyncs"));
    }

    function _accepted(string memory kind) private view returns (uint256 count) {
        Batch[] memory batches = _batches(kind);
        for (uint256 i; i < batches.length; ++i) {
            if (_same(batches[i].outcome, "ok")) ++count;
        }
        assertGt(count, 5, "the vectors accept some");
    }

    function _runBatches(string memory kind, uint256 count, bool nodes) private returns (uint256 accepted) {
        Batch[] memory batches = _batches(kind);
        Version[] memory versions = _versions();
        LogLine[] memory log = _log();
        assertEq(batches.length, count);
        for (uint256 i; i < count; ++i) {
            Batch memory b = batches[i];
            Verifier mirror = _mirror(versions[b.version - FIRST_VERSION], log, b.logEntries, b.maxAge);
            if (b.successorPublishedAt != 0) _injectSuccessor(mirror, b.successorPublishedAt);
            vm.warp(b.clock);
            bytes32 before = _stateHash(mirror);

            (bool ok, bytes memory error) = address(mirror)
                .call(
                    nodes
                        ? abi.encodeCall(IRegistryMirror.syncNodes, (b.attestation, b.items))
                        : abi.encodeCall(IRegistryMirror.syncProviders, (b.attestation, b.items))
                );
            if (_same(b.outcome, "ok")) {
                assertTrue(ok, b.name);
                ++accepted;
                if (nodes) {
                    _assertHoldsEveryVersion(mirror, versions, b);
                } else {
                    (uint256 entries, bytes32 root) = mirror.getProviderLog();
                    assertEq(entries, b.logEntries + b.items.length, b.name);
                    assertEq(root, log[entries].root, b.name);
                    assertEq(root, b.attestation.payload.value, b.name);
                }
            } else {
                assertFalse(ok, b.name);
                _assertReason(error, b.outcome, b.name);
                assertEq(_stateHash(mirror), before, b.name);
            }
        }
    }

    /// @dev A batch stores each version it passes through, not only the last one.
    function _assertHoldsEveryVersion(Verifier mirror, Version[] memory versions, Batch memory b) private view {
        uint256 head = b.attestation.payload.registryVersion;
        assertEq(mirror.getRegistryVersion(), head, b.name);
        assertEq(head, b.version + b.items.length, b.name);
        for (uint256 v = b.version; v <= head; ++v) {
            Version memory expected = versions[v - FIRST_VERSION];
            assertEq(mirror.getRegistryRoot(v), expected.root, b.name);
            assertEq(mirror.activatesAt(v), expected.publishedAt, b.name);
            assertEq(mirror.minSignatures(v), expected.minSignatures, b.name);
            assertEq(mirror.isLatestVersion(v), v == head, b.name);
            assertEq(RegistrySyncLib.loadTable(mirror.getRegistryPointer(v)), expected.nodeKeys, b.name);
        }
    }

    function _stateHash(Verifier mirror) private view returns (bytes32) {
        (uint256 entries, bytes32 root) = mirror.getProviderLog();
        return keccak256(abi.encode(mirror.getRegistryVersion(), mirror.getRegistryRoot(), entries, root));
    }

    // ---- Window and floor ----

    function test_everyWindow() public {
        Window[] memory windows = abi.decode(
            vm.parseJsonTypeArray(
                json,
                ".windows",
                "Window(string name,uint64 timestamp,uint64 publishedAt,uint64 successorPublishedAt,bool accepted)"
            ),
            (Window[])
        );
        assertEq(windows.length, 5);
        for (uint256 i; i < windows.length; ++i) {
            Window memory w = windows[i];
            vm.warp(w.publishedAt);
            _deploy(3);
            IVerifier.Attestation memory att = _signedAt(3, 7, 0, w.timestamp);
            if (w.successorPublishedAt != 0) _injectSuccessor(verifier, w.successorPublishedAt);

            (bool ok, uint8 code) = verifier.verify(att, 0);
            assertEq(ok, w.accepted, w.name);
            if (!ok) assertTrue(code == VerifyCodes.R_NOT_YET_ACTIVE || code == VerifyCodes.R_VERSION_EXPIRED, w.name);
        }
    }

    function test_everyFloor() public view {
        uint256[] memory floors = json.readUintArray(".floors");
        assertEq(floors.length, 65);
        for (uint256 live; live < 65; ++live) {
            if (floors[live] == 0) assertLt(live, 3, "no batch with fewer than three nodes");
            else assertEq(harness.syncFloor(live), floors[live]);
        }
    }

    // ---- Reading the vectors ----

    function _versions() private view returns (Version[] memory) {
        return abi.decode(vm.parseJsonTypeArray(json, ".versions", VERSION_TYPE), (Version[]));
    }

    function _log() private view returns (LogLine[] memory) {
        return abi.decode(vm.parseJsonTypeArray(json, ".log", "LogLine(bytes entry,bytes32 root)"), (LogLine[]));
    }

    function _batches(string memory kind) private view returns (Batch[] memory) {
        return abi.decode(vm.parseJsonTypeArray(json, kind, BATCH_TYPE), (Batch[]));
    }

    function _vectorConfig(uint64 maxAge) private view returns (IRegistryMirror.MirrorConfig memory) {
        return IRegistryMirror.MirrorConfig({
            programId: json.readBytes32(".programId"),
            registrySourceId: json.readBytes32(".registrySourceId"),
            providerLogSourceId: json.readBytes32(".providerLogSourceId"),
            maxAge: maxAge
        });
    }

    function _registry(Version memory v) private pure returns (IRegistryMirror.InitialRegistry memory) {
        return IRegistryMirror.InitialRegistry({
            version: v.version,
            previousRoot: v.previousRoot,
            publishedAt: v.publishedAt,
            minSignatures: v.minSignatures,
            nodeKeys: v.nodeKeys
        });
    }

    function _mirror(Version memory v, LogLine[] memory log, uint256 logEntries, uint64 maxAge)
        private
        returns (Verifier)
    {
        bytes[] memory entries = new bytes[](logEntries);
        for (uint256 i; i < logEntries; ++i) {
            entries[i] = log[i + 1].entry;
        }
        return new Verifier(_vectorConfig(maxAge), _registry(v), entries);
    }

    function _same(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    // ---- Reasons ----

    function _error(string memory reason) private pure returns (bytes memory) {
        return abi.encodePacked(bytes4(keccak256(bytes(string.concat(reason, "()")))));
    }

    function _rejected(uint8 code) private pure returns (bytes32) {
        return keccak256(abi.encodeWithSelector(IRegistryMirror.AttestationRejected.selector, code));
    }

    function _assertReason(bytes memory error, string memory reason, string memory name) private pure {
        bytes32 got = keccak256(error);
        if (got == keccak256(_error(reason))) return;

        bytes32 r = keccak256(bytes(reason));
        bool named;
        if (r == keccak256("SignerNotShared")) {
            // A node that is not live here, or that signed with a key this mirror does not hold.
            named = got == _rejected(VerifyCodes.R_BAD_QUORUM) || got == _rejected(VerifyCodes.R_BAD_SIGNATURE);
        } else if (r == keccak256("VersionNotValid")) {
            named = got == _rejected(VerifyCodes.R_NOT_YET_ACTIVE) || got == _rejected(VerifyCodes.R_VERSION_EXPIRED);
        } else if (r == keccak256("WrongVersion")) {
            named = got == _rejected(VerifyCodes.R_BAD_REGISTRY_VERSION);
        } else if (
            r == keccak256("SignaturesRequiredTooLow") || r == keccak256("Attestation.UnknownProviderKey")
                || r == keccak256("Attestation.ProviderKeyNotActive")
                || r == keccak256("Attestation.ProviderKeyRevoked")
        ) {
            named = got == _rejected(VerifyCodes.R_BAD_QUORUM);
        } else if (
            r == keccak256("Attestation.InsufficientSigners") || r == keccak256("Attestation.InvalidSignersBitmap")
        ) {
            named = got == _rejected(VerifyCodes.R_MALFORMED);
        } else if (r == keccak256("Attestation.InvalidAggregateSignature")) {
            named = got == _rejected(VerifyCodes.R_BAD_SIGNATURE);
        }
        assertTrue(named, string.concat(name, ": expected ", reason, ", got ", vm.toString(error)));
    }
}
