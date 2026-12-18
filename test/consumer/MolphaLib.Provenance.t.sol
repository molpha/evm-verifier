// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {MolphaLib} from "../../src/consumer/MolphaLib.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";
import {MolphaLibHarness} from "./MolphaLibHarness.sol";

/// @notice `MolphaLib.verifyProvenance` against the real `Verifier`: the verifier's own checks run
///         first, then the library looks for a set provider bit whose key is registered under the id.
contract MolphaLibProvenanceTest is VerifierTestBase {
    bytes32 internal constant SOURCE = keccak256("MOLPHA_PROVENANCE_SOURCE");
    bytes32 internal constant VALUE = bytes32(uint256(777));

    uint32 internal constant ID_A = 100; // slot 1
    uint32 internal constant ID_B = 200; // slot 2
    uint32 internal constant ID_ZERO = 0; // slot 3

    uint256 internal constant NODES = 0x3f; // six nodes
    uint256 internal constant BIT_A = uint256(1) << 65;
    uint256 internal constant BIT_B = uint256(1) << 66;
    uint256 internal constant BIT_ZERO = uint256(1) << 67;

    MolphaLibHarness internal harness;
    IVerifier internal v;

    function setUp() public override {
        super.setUp();
        harness = new MolphaLibHarness();
        v = IVerifier(address(verifier));

        _addNodes(verifier, 6);
        _appendProvider(verifier, 1, ID_A);
        _appendProvider(verifier, 2, ID_B);
        _appendProvider(verifier, 3, ID_ZERO);
    }

    function _signed(uint256 bitmap) internal view returns (IVerifier.Attestation memory) {
        return _signedWithBitmap(verifier, 6, bitmap, SOURCE, VALUE, _ms(block.timestamp));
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
        IVerifier.Attestation memory att = _signed(NODES | BIT_A);
        _assertProvenance(att, ID_A, true, VerifyCodes.R_OK);
    }

    function test_otherProviderId_isAbsent() public view {
        IVerifier.Attestation memory att = _signed(NODES | BIT_A);
        _assertProvenance(att, ID_B, false, MolphaLib.L_PROVIDER_ABSENT);
        _assertProvenance(att, 12345, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    function test_committeeOnlyAttestation_isAbsentForEveryId() public view {
        IVerifier.Attestation memory att = _signed(NODES);
        // The attestation itself is good.
        (bool ok, uint8 code) = v.verify(att, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);

        _assertProvenance(att, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
        _assertProvenance(att, ID_B, false, MolphaLib.L_PROVIDER_ABSENT);
        // Id 0 is an ordinary id, not what "no provider" looks like.
        _assertProvenance(att, ID_ZERO, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    function test_providerWithIdZero_isMatchedByZeroOnly() public view {
        IVerifier.Attestation memory att = _signed(NODES | BIT_ZERO);
        _assertProvenance(att, ID_ZERO, true, VerifyCodes.R_OK);
        _assertProvenance(att, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    /// @dev The verifier refuses two provider bits, and its code passes through for every id.
    function test_severalProviderBits_areTheVerifiersBadQuorum() public view {
        IVerifier.Attestation memory att = _signed(NODES | BIT_A | BIT_B);
        _assertProvenance(att, ID_A, false, VerifyCodes.R_BAD_QUORUM);
        _assertProvenance(att, ID_B, false, VerifyCodes.R_BAD_QUORUM);
        _assertProvenance(att, ID_ZERO, false, VerifyCodes.R_BAD_QUORUM);
    }

    /// @dev A provider round as the gateway produces it: `t - 1` nodes plus the provider.
    function test_providerRound_tMinusOneNodesPlusTheProvider_isOk() public view {
        IVerifier.Attestation memory att = _signed(0x1f | BIT_B);
        _assertProvenance(att, ID_B, true, VerifyCodes.R_OK);
        _assertProvenance(att, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    function test_highestProviderSlot_isFound() public {
        _appendProvider(verifier, 191, 9191);
        IVerifier.Attestation memory att = _signed(NODES | (uint256(1) << 255));
        _assertProvenance(att, 9191, true, VerifyCodes.R_OK);
        _assertProvenance(att, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
    }

    // ---------------------------------------------------------------------
    // the verifier's own codes pass through
    // ---------------------------------------------------------------------

    function test_aProviderBitNeverRescuesARejectedAttestation() public view {
        // Provider bit alone against a threshold of two: one signer, whoever signed.
        IVerifier.Attestation memory alone = _signedWithBitmap(verifier, 2, BIT_A, SOURCE, VALUE, _ms(block.timestamp));
        _assertProvenance(alone, ID_A, false, VerifyCodes.R_MALFORMED);

        // Four nodes and the provider are five signers against a threshold of six.
        IVerifier.Attestation memory short = _signed(0x0f | BIT_A);
        _assertProvenance(short, ID_A, false, VerifyCodes.R_MALFORMED);

        // A tampered value fails the signature, provider bit or not.
        IVerifier.Attestation memory tampered = _signed(NODES | BIT_A);
        tampered.payload.value = bytes32(uint256(VALUE) + 1);
        _assertProvenance(tampered, ID_A, false, VerifyCodes.R_BAD_SIGNATURE);

        // A provider bit on an empty slot names no key.
        IVerifier.Attestation memory empty = _signed(NODES | BIT_A);
        empty.signature.signersBitmap = NODES | (uint256(1) << 100);
        _assertProvenance(empty, ID_A, false, VerifyCodes.R_BAD_QUORUM);

        // An unknown registry version.
        IVerifier.Attestation memory badVersion = _signed(NODES | BIT_A);
        badVersion.payload.registryVersion = 9999;
        _assertProvenance(badVersion, ID_A, false, VerifyCodes.R_BAD_REGISTRY_VERSION);
    }

    function test_maxAgeIsForwardedToTheVerifier() public {
        IVerifier.Attestation memory att = _signed(NODES | BIT_A);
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
        harness.requireProvenance(v, _signed(0x1f | BIT_A), _policy(6), ID_A);
    }

    function test_requireProvenance_revertsProviderAbsentForAnotherId() public {
        IVerifier.Attestation memory att = _signed(0x1f | BIT_A);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.ProviderAbsent.selector, ID_B));
        harness.requireProvenance(v, att, _policy(6), ID_B);
    }

    function test_requireProvenance_revertsProviderAbsentForACommitteeRound() public {
        IVerifier.Attestation memory att = _signed(NODES);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.ProviderAbsent.selector, ID_A));
        harness.requireProvenance(v, att, _policy(6), ID_A);
    }

    /// @dev The policy is checked first: a provider round on the wrong source never reaches the
    ///      provider check.
    function test_requireProvenance_policyComesFirst() public {
        IVerifier.Attestation memory att = _signed(0x1f | BIT_A);
        MolphaLib.Policy memory p = _policy(6);
        p.sourceId = bytes32(uint256(SOURCE) + 1);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.WrongSource.selector, p.sourceId, SOURCE));
        harness.requireProvenance(v, att, p, ID_A);
    }

    function test_requireProvenance_verifierFailureRevertsBeforeTheProvider() public {
        IVerifier.Attestation memory att = _signed(NODES | BIT_A | BIT_B);
        vm.expectRevert(abi.encodeWithSelector(MolphaLib.VerifyFailed.selector, VerifyCodes.R_BAD_QUORUM));
        harness.requireProvenance(v, att, _policy(6), ID_A);
    }

    // ---------------------------------------------------------------------
    // the key is read from the version the attestation names
    // ---------------------------------------------------------------------

    /// @dev After removal the provider's key stays in the table of the version it signed under,
    ///      and the id mapping outlives it, so an attestation within the grace window still names it.
    function test_removedProvider_stillNamedByAnAttestationAtItsVersion() public {
        IVerifier.Attestation memory att = _signed(NODES | BIT_A);

        verifier.removeProvider(1);

        _assertProvenance(att, ID_A, true, VerifyCodes.R_OK);
    }

    /// @dev A new key in the same slot is a different provider, and an attestation names the key of
    ///      its own version: the replacement's id does not match an attestation the old key signed.
    function test_replacedSlot_followsTheVersionNotTheLiveTable() public {
        IVerifier.Attestation memory oldKey = _signed(NODES | BIT_A);

        verifier.removeProvider(1);
        _appendProviderWithSecret(verifier, 1, 300, _providerSecret(900));
        IVerifier.Attestation memory newKey = _signed(NODES | BIT_A);

        _assertProvenance(oldKey, ID_A, true, VerifyCodes.R_OK);
        _assertProvenance(oldKey, 300, false, MolphaLib.L_PROVIDER_ABSENT);

        _assertProvenance(newKey, 300, true, VerifyCodes.R_OK);
        _assertProvenance(newKey, ID_A, false, MolphaLib.L_PROVIDER_ABSENT);
    }
}
