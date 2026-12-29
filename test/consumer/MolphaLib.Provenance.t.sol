// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {MolphaLib} from "../../src/consumer/MolphaLib.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";
import {MolphaLibHarness} from "./MolphaLibHarness.sol";

/// @notice `MolphaLib.verifyProvenance` against the real `Verifier`: the verifier's own checks run
///         first, then the library looks up whose key the attestation names.
contract MolphaLibProvenanceTest is VerifierTestBase {
    uint32 internal constant ID_A = 100;
    uint32 internal constant ID_B = 200;
    uint32 internal constant ID_MOLPHA = 0;

    uint64 internal constant NODES = 0x3f; // six nodes
    uint32 internal constant KEY_MOLPHA = 1;

    uint32 internal keyA;
    uint32 internal keyB;
    MolphaLibHarness internal harness;
    IVerifier internal v;

    function setUp() public override {
        super.setUp();
        harness = new MolphaLibHarness();
        v = IVerifier(address(verifier));
        keyA = signer.addProvider(ID_A);
        keyB = signer.addProvider(ID_B);
    }

    function _signed(uint64 nodes, uint32 keyId) internal view returns (IVerifier.Attestation memory) {
        return _signed(6, nodes, keyId);
    }

    function _provenance(IVerifier.Attestation memory att, uint32 id) internal view returns (bool ok, uint8 code) {
        return harness.verifyProvenance(v, att, 0, id);
    }

    function _assertProvenance(IVerifier.Attestation memory att, uint32 id, bool expectedOk, uint8 expectedCode)
        internal
        view
    {
        (bool ok, uint8 code) = _provenance(att, id);
        assertEq(ok, expectedOk, "ok");
        assertEq(code, expectedCode, "code");
    }

    // ---------------------------------------------------------------------
    // provider present
    // ---------------------------------------------------------------------

    function test_namedProviderSigned_isOk() public view {
        IVerifier.Attestation memory att = _signed(NODES, keyA);
        _assertProvenance(att, ID_A, true, VerifyCodes.R_OK);
    }

    function test_otherProviderId_isAbsent() public view {
        IVerifier.Attestation memory att = _signed(NODES, keyA);
        _assertProvenance(att, ID_B, false, MolphaLib.L_PROVIDER_ABSENT);
        _assertProvenance(att, 12345, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    function test_committeeOnlyAttestation_isAbsentForEveryId() public view {
        IVerifier.Attestation memory att = _signed(NODES, 0);
        // The attestation itself is good.
        (bool ok, uint8 code) = v.verify(att, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);

        _assertProvenance(att, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
        _assertProvenance(att, ID_B, false, MolphaLib.L_PROVIDER_ABSENT);
        // Id 0 is the Molpha signer, not what "no provider" looks like.
        _assertProvenance(att, ID_MOLPHA, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    function test_theMolphaSigner_isMatchedByZeroOnly() public view {
        IVerifier.Attestation memory att = _signed(NODES, KEY_MOLPHA);
        _assertProvenance(att, ID_MOLPHA, true, VerifyCodes.R_OK);
        _assertProvenance(att, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    /// @dev A provider round as the gateway produces it: `t - 1` nodes plus the provider.
    function test_providerRound_tMinusOneNodesPlusTheProvider_isOk() public view {
        IVerifier.Attestation memory att = _signed(0x1f, keyB);
        _assertProvenance(att, ID_B, true, VerifyCodes.R_OK);
        _assertProvenance(att, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    // ---------------------------------------------------------------------
    // the verifier's own codes pass through
    // ---------------------------------------------------------------------

    function test_aProviderNeverRescuesARejectedAttestation() public view {
        // The provider alone: no node signed.
        _assertProvenance(_signed(1, 0, keyA), ID_A, false, VerifyCodes.R_MALFORMED);

        // Four nodes and the provider are five signers against a threshold of six.
        _assertProvenance(_signed(0x0f, keyA), ID_A, false, VerifyCodes.R_MALFORMED);

        // A tampered value fails the signature, provider or not.
        IVerifier.Attestation memory tampered = _signed(NODES, keyA);
        tampered.payload.value = bytes32(uint256(VALUE) + 1);
        _assertProvenance(tampered, ID_A, false, VerifyCodes.R_BAD_SIGNATURE);

        // A key id nobody holds.
        _assertProvenance(_unknownKey(), ID_A, false, VerifyCodes.R_BAD_QUORUM);

        // An unknown registry version.
        IVerifier.Attestation memory badVersion = _signed(NODES, keyA);
        badVersion.payload.registryVersion = 9999;
        _assertProvenance(badVersion, ID_A, false, VerifyCodes.R_BAD_REGISTRY_VERSION);
    }

    function test_maxAgeIsForwardedToTheVerifier() public {
        IVerifier.Attestation memory att = _signed(NODES, keyA);
        vm.warp(block.timestamp + 100);

        (bool ok, uint8 code) = harness.verifyProvenance(v, att, 50, ID_A);
        assertFalse(ok);
        assertEq(code, VerifyCodes.R_STALE);

        (ok, code) = harness.verifyProvenance(v, att, 200, ID_A);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    // ---------------------------------------------------------------------
    // requireProvenance: policy, then the verifier, then the provider
    // ---------------------------------------------------------------------

    function _policy(uint8 minSignatures) internal pure returns (MolphaLib.Policy memory p) {
        p.sourceId = SOURCE;
        p.minSignatures = minSignatures;
    }

    function test_requireProvenance_passesForTheNamedProvider() public view {
        harness.requireProvenance(v, _signed(0x1f, keyA), _policy(6), ID_A);
    }

    function test_requireProvenance_revertsProviderAbsentForAnotherId() public {
        IVerifier.Attestation memory att = _signed(0x1f, keyA);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.ProviderAbsent.selector, ID_B));
        harness.requireProvenance(v, att, _policy(6), ID_B);
    }

    function test_requireProvenance_revertsProviderAbsentForACommitteeRound() public {
        IVerifier.Attestation memory att = _signed(NODES, 0);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.ProviderAbsent.selector, ID_A));
        harness.requireProvenance(v, att, _policy(6), ID_A);
    }

    /// @dev The policy is checked first: a provider round on the wrong source never reaches the
    ///      provider check.
    function test_requireProvenance_policyComesFirst() public {
        IVerifier.Attestation memory att = _signed(0x1f, keyA);
        MolphaLib.Policy memory p = _policy(6);
        p.sourceId = bytes32(uint256(SOURCE) + 1);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.WrongSource.selector, p.sourceId, SOURCE));
        harness.requireProvenance(v, att, p, ID_A);
    }

    function test_requireProvenance_verifierFailureRevertsBeforeTheProvider() public {
        IVerifier.Attestation memory att = _unknownKey();
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.VerifyFailed.selector, VerifyCodes.R_BAD_QUORUM));
        harness.requireProvenance(v, att, _policy(6), ID_A);
    }

    // ---------------------------------------------------------------------
    // a key id never changes hands
    // ---------------------------------------------------------------------

    /// @dev Revoking a key does not touch rounds from before, whose provider stays known.
    function test_revokedKey_stillNamedByAnEarlierRound() public {
        IVerifier.Attestation memory att = _signed(NODES, keyA);
        vm.warp(block.timestamp + 1);
        signer.revokeProviderKey(keyA);
        _assertProvenance(att, ID_A, true, VerifyCodes.R_OK);
        _assertProvenance(_signed(NODES, keyA), ID_A, false, VerifyCodes.R_BAD_QUORUM);
    }

    /// @dev A provider that rotates keeps its id, so the consumer changes nothing.
    function test_rotatedKey_keepsTheProviderId() public {
        IVerifier.Attestation memory oldKey = _signed(NODES, keyA);
        uint32 next = signer.addProvider(ID_A);
        assertTrue(next != keyA);
        _assertProvenance(oldKey, ID_A, true, VerifyCodes.R_OK);
        _assertProvenance(_signed(NODES, next), ID_A, true, VerifyCodes.R_OK);
        _assertProvenance(_signed(NODES, next), ID_B, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    function _unknownKey() internal view returns (IVerifier.Attestation memory att) {
        att = _signed(NODES, keyA);
        att.signature.providerKeyId = 999;
    }
}
