// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {IRegistryMirror} from "../../src/interfaces/IRegistryMirror.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";
import {Verifier} from "../../src/Verifier.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";

/// @notice `verify`, rule by rule. The cross-VM outcomes are in `test/integration/ProviderVectors.t.sol`.
contract VerifierVerifyTest is VerifierTestBase {
    /// @dev The selector and the calldata layout are what other languages encode by hand.
    function test_abiOfVerify() public view {
        assertEq(IVerifier.verify.selector, bytes4(0x4b0c99d6));
        assertEq(abi.encodeCall(IVerifier.verify, (_signed(3, 7, 0), 0)).length, 4 + 10 * 32);
    }

    // ---------------------------------------------------------------------
    // Signers
    // ---------------------------------------------------------------------

    function test_acceptsExactlyTheRequiredSigners() public view {
        _assertCode(_signed(5, 0x1f, 0), VerifyCodes.R_OK, "t of n");
    }

    function test_acceptsMoreSignersThanRequired() public view {
        _assertCode(_signed(3, 0xff, 0), VerifyCodes.R_OK, "n of n");
    }

    function test_acceptsAnyLiveSigners() public view {
        _assertCode(_signed(3, 0x92, 0), VerifyCodes.R_OK, "nodes 1, 4 and 7");
    }

    function test_tooFewSignersIsMalformed() public view {
        _assertCode(_signed(5, 0x0f, 0), VerifyCodes.R_MALFORMED, "4 of 5");
        _assertCode(_signed(5, 0x07, 1), VerifyCodes.R_MALFORMED, "3 and a provider of 5");
    }

    /// @dev `t - 1` nodes plus the provider, as the gateway produces it.
    function test_theProviderCountsAsOneSigner() public view {
        _assertCode(_signed(5, 0x0f, 1), VerifyCodes.R_OK, "4 and a provider of 5");
    }

    function test_aProviderAloneIsMalformed() public view {
        _assertCode(_signed(1, 0, 1), VerifyCodes.R_MALFORMED, "no node");
    }

    function test_aBitOnAnEmptySlotIsBadQuorum() public {
        _assertCode(_signed(3, 0x107, 0), VerifyCodes.R_BAD_QUORUM, "past the last node");
        _assertCode(_signed(3, uint64(7) | (uint64(1) << 63), 0), VerifyCodes.R_BAD_QUORUM, "slot 63");
        signer.removeNode(2);
        _assertCode(_signed(3, 0x0f, 0), VerifyCodes.R_BAD_QUORUM, "a hole");
    }

    function test_all64Nodes() public {
        _deploy(64);
        _assertCode(_signed(64, type(uint64).max, 0), VerifyCodes.R_OK, "all");
        _assertCode(_signed(3, uint64(7) << 61, 1), VerifyCodes.R_OK, "the last three and a provider");
    }

    /// @dev Solana takes a key and its negation, since both have an owner. Their sum is no key at all.
    function test_signersThatCancelOutAreBadAggregate() public {
        uint256 q = LibSecp256k1.Q();
        bytes memory keys;
        uint256[4] memory secrets = [uint256(11), q - 11, 12, q - 12];
        for (uint256 i; i < 4; ++i) {
            LibSecp256k1.Point memory key = MolphaSigLib.publicKey(secrets[i]);
            keys = bytes.concat(keys, abi.encode(key.x, key.y));
        }
        verifier = new Verifier(
            _config(),
            IRegistryMirror.InitialRegistry({
                version: 1, previousRoot: 0, publishedAt: uint64(BASE_TIME), minSignatures: 3, nodeKeys: keys
            }),
            new bytes[](0)
        );
        _assertCode(_signed(3, 0x0f, 0), VerifyCodes.R_BAD_AGGREGATE, "nothing left");

        // The sum passes through infinity on its way to a real key.
        IVerifier.AttestationPayload memory p = signer.payload(SOURCE, VALUE, 3, _ms(BASE_TIME));
        _assertCode(MolphaSigLib.attest(p, 0x07, 0, 12), VerifyCodes.R_OK, "something left");
    }

    /// @dev Nothing else says no to a threshold the registry version does not allow.
    function test_belowTheVersionsMinimumIsBadQuorum() public {
        _assertCode(_signed(2, 0xff, 0), VerifyCodes.R_BAD_QUORUM, "2 is below 3");
        IVerifier.Attestation memory before = _signed(3, 0xff, 0);

        signer.setMinSignatures(5);

        _assertCode(before, VerifyCodes.R_OK, "the old version keeps its minimum");
        _assertCode(_signed(4, 0xff, 0), VerifyCodes.R_BAD_QUORUM, "4 is below 5");
        _assertCode(_signed(5, 0xff, 0), VerifyCodes.R_OK, "5");
        assertEq(verifier.minSignatures(1), 3);
        assertEq(verifier.minSignatures(2), 5);
    }

    function testFuzz_anySubsetOfLiveNodes(uint64 nodes, bool provider) public view {
        nodes = uint64(bound(nodes, 1, 0xff));
        uint256 signers = provider ? 1 : 0;
        for (uint64 bits = nodes; bits != 0; bits &= bits - 1) {
            ++signers;
        }
        IVerifier.Attestation memory att = _signed(uint8(signers), nodes, provider ? 1 : 0);
        _assertCode(att, signers < 3 ? VerifyCodes.R_BAD_QUORUM : VerifyCodes.R_OK, "subset");
    }

    // ---------------------------------------------------------------------
    // Registry version and its window
    // ---------------------------------------------------------------------

    function test_unknownVersion() public view {
        IVerifier.Attestation memory att = _signed(3, 0xff, 0);
        att.payload.registryVersion = 0;
        _assertCode(att, VerifyCodes.R_BAD_REGISTRY_VERSION, "0");
        att.payload.registryVersion = 2;
        _assertCode(att, VerifyCodes.R_BAD_REGISTRY_VERSION, "not synced yet");
        att.payload.registryVersion = type(uint32).max;
        _assertCode(att, VerifyCodes.R_BAD_REGISTRY_VERSION, "largest");
    }

    /// @dev Both ends are inclusive, at one-second resolution of a millisecond timestamp.
    function test_theWindowOfASupersededVersion() public {
        uint256 published = block.timestamp;
        IVerifier.Attestation memory early = _signedAt(3, 0xff, 0, _ms(published) - 1);
        IVerifier.Attestation memory first = _signedAt(3, 0xff, 0, _ms(published));
        uint256 successor = published + 5000;
        IVerifier.Attestation memory last = _signedAt(3, 0xff, 0, _ms(successor + GRACE) + 999);
        IVerifier.Attestation memory late = _signedAt(3, 0xff, 0, _ms(successor + GRACE + 1));

        _assertCode(early, VerifyCodes.R_NOT_YET_ACTIVE, "one ms before");
        _assertCode(first, VerifyCodes.R_OK, "the publish second");
        _assertCode(late, VerifyCodes.R_OK, "no upper end while newest");

        vm.warp(successor);
        signer.addNode();
        assertEq(verifier.retiredAt(1), successor);
        _assertCode(first, VerifyCodes.R_OK, "still");
        _assertCode(last, VerifyCodes.R_OK, "last ms of the grace period");
        _assertCode(late, VerifyCodes.R_VERSION_EXPIRED, "one second after");
    }

    /// @dev The window is about the round's time, so an old round stays verifiable for ever.
    function test_anOldRoundOfAnOldVersionStaysValid() public {
        IVerifier.Attestation memory att = _signed(3, 0xff, 0);
        vm.warp(block.timestamp + 3000);
        signer.addNode();
        signer.rotateNode(0);
        vm.warp(block.timestamp + 365 days);
        _assertCode(att, VerifyCodes.R_OK, "a year later");
    }

    /// @dev Every version keeps its own keys.
    function test_eachVersionUsesItsOwnKeys() public {
        IVerifier.Attestation memory oldKey = _signed(3, 0x07, 0);
        signer.rotateNode(0);
        IVerifier.Attestation memory newKey = _signed(3, 0x07, 0);
        _assertCode(oldKey, VerifyCodes.R_OK, "old");
        _assertCode(newKey, VerifyCodes.R_OK, "new");
        oldKey.payload.registryVersion = 2;
        _assertCode(oldKey, VerifyCodes.R_BAD_SIGNATURE, "restamped");
    }

    // ---------------------------------------------------------------------
    // Provider key validity: the round's time decides, never the registry version or this clock
    // ---------------------------------------------------------------------

    function test_providerKeyIsValidInsideItsActiveTimeOnly() public {
        uint256 from = block.timestamp + 100;
        vm.warp(from);
        uint32 keyId = signer.addProvider(7);
        _assertCode(_signedAt(3, 0xff, keyId, _ms(from) - 1), VerifyCodes.R_BAD_QUORUM, "before");
        _assertCode(_signedAt(3, 0xff, keyId, _ms(from)), VerifyCodes.R_OK, "first second");
        _assertCode(_signedAt(3, 0xff, keyId, _ms(from + 1000)), VerifyCodes.R_OK, "not revoked");

        vm.warp(from + 500);
        signer.revokeProviderKey(keyId);
        _assertCode(_signedAt(3, 0xff, keyId, _ms(from + 500) - 1), VerifyCodes.R_OK, "last ms");
        _assertCode(_signedAt(3, 0xff, keyId, _ms(from + 500)), VerifyCodes.R_BAD_QUORUM, "no grace period");
    }

    function test_unknownProviderKeyIsBadQuorum() public view {
        IVerifier.Attestation memory att = _signed(3, 0xff, 0);
        att.signature.providerKeyId = 2;
        _assertCode(att, VerifyCodes.R_BAD_QUORUM, "2");
        att.signature.providerKeyId = type(uint32).max;
        _assertCode(att, VerifyCodes.R_BAD_QUORUM, "largest");
    }

    function test_aRegistryChangeDoesNotTouchProviderKeys() public {
        IVerifier.Attestation memory att = _signed(3, 0xff, 1);
        signer.addNode();
        _assertCode(att, VerifyCodes.R_OK, "old version");
        _assertCode(_signed(3, 0xff, 1), VerifyCodes.R_OK, "new version");
    }

    // ---------------------------------------------------------------------
    // Freshness
    // ---------------------------------------------------------------------

    function test_maxAge() public {
        IVerifier.Attestation memory att = _signed(3, 0xff, 0);
        vm.warp(block.timestamp + 60);
        _assertCode(att, 60, VerifyCodes.R_OK, "exactly maxAge");
        vm.warp(block.timestamp + 1);
        _assertCode(att, 60, VerifyCodes.R_STALE, "one second more");
        _assertCode(att, 0, VerifyCodes.R_OK, "0 skips the check");
    }

    function test_futureTimestamp() public view {
        IVerifier.Attestation memory att = _signedAt(3, 0xff, 0, _ms(block.timestamp) + 999);
        _assertCode(att, 60, VerifyCodes.R_OK, "this second");
        att = _signedAt(3, 0xff, 0, _ms(block.timestamp + 1));
        _assertCode(att, 60, VerifyCodes.R_MALFORMED, "ahead of the clock");
        _assertCode(att, 0, VerifyCodes.R_OK, "0 skips the check");
    }

    // ---------------------------------------------------------------------
    // Signature
    // ---------------------------------------------------------------------

    function test_malformedSignatures() public view {
        IVerifier.Attestation memory att = _signed(3, 0xff, 0);
        bytes32 good = att.signature.signature;
        att.signature.signature = 0;
        _assertCode(att, VerifyCodes.R_MALFORMED, "s = 0");
        att.signature.signature = bytes32(LibSecp256k1.Q());
        _assertCode(att, VerifyCodes.R_MALFORMED, "s = Q");
        att.signature.signature = good;
        att.signature.commitment = address(0);
        _assertCode(att, VerifyCodes.R_MALFORMED, "no commitment");

        att = _signed(0, 0xff, 0);
        _assertCode(att, VerifyCodes.R_MALFORMED, "t = 0");
    }

    function test_everySignedFieldIsBound() public view {
        IVerifier.Attestation memory att = _signed(5, 0x3f, 1);
        _assertCode(att, VerifyCodes.R_OK, "untouched");

        att.payload.value = bytes32(uint256(1));
        _assertCode(att, VerifyCodes.R_BAD_SIGNATURE, "value");
        att = _signed(5, 0x3f, 1);
        att.payload.sourceId = bytes32(uint256(1));
        _assertCode(att, VerifyCodes.R_BAD_SIGNATURE, "sourceId");
        att = _signed(5, 0x3f, 1);
        att.payload.signaturesRequired = 4;
        _assertCode(att, VerifyCodes.R_BAD_SIGNATURE, "signaturesRequired");
        att = _signed(5, 0x3f, 1);
        att.payload.timestamp += 1;
        _assertCode(att, VerifyCodes.R_BAD_SIGNATURE, "timestamp");
        att = _signed(5, 0x3f, 1);
        att.signature.nodeBitmap = 0x7f;
        _assertCode(att, VerifyCodes.R_BAD_SIGNATURE, "nodeBitmap");
        att = _signed(5, 0x3f, 1);
        att.signature.providerKeyId = 0;
        _assertCode(att, VerifyCodes.R_BAD_SIGNATURE, "providerKeyId dropped");
    }

    function test_aNamedProviderThatDidNotSign() public view {
        IVerifier.AttestationPayload memory p = signer.payload(SOURCE, VALUE, 3, _ms(block.timestamp));
        IVerifier.Attestation memory att = signer.attestAs(p, 0xff, 0);
        att.signature.providerKeyId = 1;
        _assertCode(att, VerifyCodes.R_BAD_SIGNATURE, "provider");
    }

    /// @dev `verify` answers with a code whatever it is given.
    function testFuzz_verifyNeverReverts(
        bytes32 value,
        uint32 version,
        uint8 required,
        uint64 timestamp,
        bytes32 s,
        address commitment,
        uint64 nodes,
        uint32 keyId,
        uint64 maxAge
    ) public view {
        IVerifier.Attestation memory att = IVerifier.Attestation({
            payload: IVerifier.AttestationPayload(value, SOURCE, version % 3, required, timestamp),
            signature: IVerifier.SchnorrSignature(s, commitment, nodes, keyId % 3)
        });
        (bool ok, uint8 code) = verifier.verify(att, maxAge);
        assertFalse(ok);
        assertTrue(code != VerifyCodes.R_OK);
    }
}
