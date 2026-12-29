// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";

import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {MolphaLib} from "../../src/consumer/MolphaLib.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";
import {MolphaTestSigner} from "../../src/test-utils/MolphaTestSigner.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {MolphaLibHarness} from "./MolphaLibHarness.sol";

/// @notice Exercises the shipped test utility exactly as an integrator would, with real
///         signatures against a real local `Verifier`.
contract MolphaTestSignerTest is Test {
    bytes32 internal constant SOURCE = keccak256("MOLPHA_TEST_SOURCE");
    uint8 internal constant THRESHOLD = 5;

    MolphaTestSigner internal signer;
    MolphaLibHarness internal harness;
    IVerifier internal v;

    function setUp() public {
        vm.warp(1_700_000_000);
        signer = new MolphaTestSigner(8);
        harness = new MolphaLibHarness();
        v = IVerifier(address(signer.verifier()));
    }

    function _policy() internal pure returns (MolphaLib.Policy memory) {
        return MolphaLib.Policy({sourceId: SOURCE, minSignatures: THRESHOLD, maxAge: MolphaLib.NO_MAX_AGE});
    }

    /// @dev A provider round from the utility: `t - 1` nodes plus the provider, which the verifier
    ///      and `MolphaLib`'s provenance checks accept for the provider's id.
    function test_providerRound_verifiesAndNamesTheProvider() public {
        uint32 keyId = signer.addProvider(77);
        assertEq(signer.verifier().getTotalNodes(), 8, "a provider is not a node slot");

        IVerifier.Attestation memory att =
            signer.attestWithProvider(SOURCE, bytes32(uint256(42)), THRESHOLD, keyId, uint64(block.timestamp) * 1000);
        assertEq(att.signature.providerKeyId, keyId, "the provider key");
        assertEq(_popCount(att.signature.nodeBitmap), THRESHOLD - 1, "t - 1 nodes");

        harness.requireValid(v, att, _policy());
        harness.requireProvenance(v, att, _policy(), 77);
        (bool ok, uint8 code) = harness.verifyProvenance(v, att, 0, 78);
        assertFalse(ok);
        assertEq(code, MolphaLib.L_PROVIDER_ABSENT);

        signer.revokeProviderKey(keyId);
        att = signer.attestWithProvider(SOURCE, bytes32(uint256(42)), THRESHOLD, keyId, uint64(block.timestamp) * 1000);
        (ok, code) = v.verify(att, 0);
        assertFalse(ok);
        assertEq(code, VerifyCodes.R_BAD_QUORUM, "revoked");
    }

    function _popCount(uint256 x) internal pure returns (uint256 n) {
        for (; x != 0; x &= x - 1) {
            ++n;
        }
    }

    function test_registersTheRequestedNodeCount() public view {
        assertEq(signer.nodeBitmap(), 0xff);
        assertEq(signer.verifier().getTotalNodes(), 8);
        assertEq(signer.verifier().getRegistryVersion(), 1);
    }

    function test_attestationVerifiesAgainstTheRealVerifier() public view {
        IVerifier.Attestation memory att =
            signer.attest(SOURCE, bytes32(uint256(1234)), THRESHOLD, uint64(block.timestamp) * 1000);
        (bool ok, uint8 code) = v.verify(att, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function test_attestationSatisfiesMolphaLib() public view {
        IVerifier.Attestation memory att =
            signer.attest(SOURCE, bytes32(uint256(1234)), THRESHOLD, uint64(block.timestamp) * 1000);
        harness.requireValid(v, att, _policy());
        (bool ok, uint8 code) = harness.isValid(v, att, _policy());
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function test_overSigningStillVerifies() public view {
        IVerifier.Attestation memory att =
            signer.attest(SOURCE, bytes32(uint256(1)), THRESHOLD, THRESHOLD + 2, uint64(block.timestamp) * 1000);
        (bool ok,) = v.verify(att, 0);
        assertTrue(ok);
        harness.requireValid(v, att, _policy());
    }

    function test_kindBAttestationCommitsToTheEncodedFields() public view {
        bytes memory fields = abi.encode(uint256(42), bytes32("tag"), "payload");
        IVerifier.Attestation memory att =
            signer.attestFields(SOURCE, fields, THRESHOLD, uint64(block.timestamp) * 1000);

        assertEq(att.payload.value, keccak256(fields), "value must be the digest");
        harness.requireValidFields(v, att, _policy(), fields);

        (bool ok, uint8 code) = harness.isValidFields(v, att, _policy(), fields);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function test_kindBRejectsTamperedFields() public {
        bytes memory fields = abi.encode(uint256(42));
        IVerifier.Attestation memory att =
            signer.attestFields(SOURCE, fields, THRESHOLD, uint64(block.timestamp) * 1000);

        vm.expectPartialRevert(MolphaLib.PayloadMismatch.selector);
        harness.requireValidFields(v, att, _policy(), abi.encode(uint256(43)));
    }

    function test_attestationStillVerifiesAfterANodeIsRemoved() public {
        signer.removeNode(3);
        // Slot 3 is a hole; nothing moved into it.
        assertEq(signer.nodeBitmap(), 0xf7);

        IVerifier.Attestation memory att =
            signer.attest(SOURCE, bytes32(uint256(9)), THRESHOLD, uint64(block.timestamp) * 1000);
        (bool ok, uint8 code) = v.verify(att, 0);
        assertTrue(ok, "mirrors must track the registry's stable slots");
        assertEq(code, VerifyCodes.R_OK);
        assertEq(att.signature.nodeBitmap & (1 << 3), 0, "the hole never signs");
    }

    function test_aNewNodeTakesTheHoleAndStillVerifies() public {
        signer.removeNode(3);
        assertEq(signer.addNode(), 3, "the new node took slot 3");

        IVerifier.Attestation memory att =
            signer.attest(SOURCE, bytes32(uint256(9)), 6, 6, uint64(block.timestamp) * 1000);
        assertTrue(att.signature.nodeBitmap & (1 << 3) != 0, "slot 3 signs again");
        (bool ok, uint8 code) = v.verify(att, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function test_tamperedSignatureIsRejectedByTheVerifier() public {
        IVerifier.Attestation memory att =
            signer.attest(SOURCE, bytes32(uint256(1234)), THRESHOLD, uint64(block.timestamp) * 1000);
        att.payload.value = bytes32(uint256(9999));

        (bool ok, uint8 code) = v.verify(att, 0);
        assertFalse(ok);
        assertEq(code, VerifyCodes.R_BAD_SIGNATURE);

        vm.expectRevert(abi.encodeWithSelector(MolphaLib.VerifyFailed.selector, VerifyCodes.R_BAD_SIGNATURE));
        harness.requireValid(v, att, _policy());
    }

    function test_staleAttestationIsRejectedUnderAMaxAgePolicy() public {
        IVerifier.Attestation memory att =
            signer.attest(SOURCE, bytes32(uint256(1)), THRESHOLD, uint64(block.timestamp) * 1000);
        MolphaLib.Policy memory p = _policy();
        p.maxAge = 3600;

        vm.warp(block.timestamp + 3601);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.VerifyFailed.selector, VerifyCodes.R_STALE));
        harness.requireValid(v, att, p);
    }

    /// @dev `MolphaSigLib` uses no cheatcodes, so the signer works from a plain contract frame.
    function test_signerNeedsNoCheatcodes() public {
        MolphaTestSigner fresh = new MolphaTestSigner(4);
        IVerifier.Attestation memory att = fresh.attest(SOURCE, bytes32(uint256(7)), 3, uint64(block.timestamp) * 1000);
        (bool ok,) = IVerifier(address(fresh.verifier())).verify(att, 0);
        assertTrue(ok);
    }

    function test_asksForMoreNodesThanThereAre() public {
        vm.expectRevert(MolphaSigLib.NotEnoughNodes.selector);
        signer.attest(SOURCE, bytes32(uint256(1)), 9, uint64(block.timestamp) * 1000);
    }
}
