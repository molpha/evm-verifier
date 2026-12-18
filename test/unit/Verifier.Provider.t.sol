// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "solady/auth/Ownable.sol";
import {SSTORE2} from "solady/utils/SSTORE2.sol";

import {Verifier} from "../../src/Verifier.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {PubkeyBlobLib} from "../../src/libs/PubkeyBlobLib.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";

/// @notice Provider signers (bits 64..255) and what they change in `verify`.
/// @dev Provider slot `p` signs at bit `64 + p`. Its keys live in versioned records apart from the
///      node blob. A provider bit counts toward the threshold like a node bit, at most one provider
///      bit may be set, and the aggregate key is the plain sum of every set bit, providers included
///      (Provider Signer Spec, Update 1).
contract VerifierProviderTest is VerifierTestBase {
    using LibSecp256k1 for LibSecp256k1.Point;
    using PubkeyBlobLib for bytes;

    bytes32 internal constant SOURCE = bytes32("provider-source");
    bytes32 internal constant VALUE = bytes32("provider-value");
    uint64 internal constant ID = 42;
    address internal alice = makeAddr("alice");

    // ---------------------------------------------------------------------
    // addProvider
    // ---------------------------------------------------------------------

    function test_addProvider_storesTheKeyApartAndPublishesAVersion() public {
        _addNodes(verifier, 5);
        bytes32 previousRoot = verifier.getRegistryRoot();
        uint256 previousVersion = verifier.getRegistryVersion();
        address previousPointer = verifier.getRegistryPointer();

        vm.recordLogs();
        address key = _appendProvider(verifier, 2, uint32(ID));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(verifier.getRegistryVersion(), previousVersion + 1);
        assertFalse(verifier.isLatestVersion(previousVersion));
        assertTrue(verifier.isLatestVersion(previousVersion + 1));

        // The new version reuses the node blob: same pointer, same slot count.
        assertEq(verifier.getRegistryPointer(), previousPointer, "the node blob is not rewritten");
        assertEq(verifier.getTotalNodes(), 5, "a provider is not a node slot");

        // The root chains the change itself.
        assertEq(
            verifier.getRegistryRoot(),
            _expectedProviderRoot(previousRoot, previousVersion + 1, 3, 2, uint32(ID), pubkeys[66], block.timestamp)
        );

        // Membership: a provider key is not a node, and the id resolves at the new version only.
        assertEq(verifier.providerStatus(key), ACTIVE);
        assertEq(verifier.nodeStatus(key), NEVER);
        assertFalse(verifier.isNode(key));
        (bool known, uint32 id) = verifier.providerIdOfKey(key);
        assertTrue(known);
        assertEq(id, ID);
        (known, id) = verifier.providerIdAt(previousVersion + 1, 2);
        assertTrue(known);
        assertEq(id, ID);
        (known,) = verifier.providerIdAt(previousVersion, 2);
        assertFalse(known, "not in the version before it was added");

        // Events: RegistryAdvanced with op 3, then LogProviderAdded with the key's own pointer.
        assertEq(logs.length, 2);
        assertEq(logs[0].topics[0], IVerifier.RegistryAdvanced.selector);
        (, uint8 op) = abi.decode(logs[0].data, (bytes32, uint8));
        assertEq(op, 3, "provider added");
        assertEq(logs[1].topics[0], IVerifier.LogProviderAdded.selector);
        assertEq(address(uint160(uint256(logs[1].topics[1]))), key);
        assertEq(uint256(logs[1].topics[2]), ID);
        (uint256 slot, address pointer) = abi.decode(logs[1].data, (uint256, address));
        assertEq(slot, 2);
        assertEq(SSTORE2.read(pointer), abi.encodePacked(pubkeys[66].x, pubkeys[66].y), "x || y");
    }

    function test_addProvider_unknownKeyIsNotKnown() public view {
        (bool known, uint32 id) = verifier.providerIdOfKey(address(0xBEEF));
        assertFalse(known);
        assertEq(id, 0);
        assertEq(verifier.providerStatus(address(0xBEEF)), NEVER);
    }

    function test_addProvider_slotsAreIndependentOfEachOther() public {
        _addNodes(verifier, 3);
        _appendProvider(verifier, 5, 5);
        _appendProvider(verifier, 2, 2);
        uint256 latest = verifier.getRegistryVersion();
        assertEq(verifier.getTotalNodes(), 3);

        (bool known, uint32 id) = verifier.providerIdAt(latest, 5);
        assertTrue(known);
        assertEq(id, 5);
        (known, id) = verifier.providerIdAt(latest, 2);
        assertTrue(known);
        assertEq(id, 2);
        (known,) = verifier.providerIdAt(latest, 3);
        assertFalse(known, "a slot between them is empty");
        (known,) = verifier.providerIdAt(latest - 1, 2);
        assertFalse(known, "slot 2 was empty when slot 5 was added");
    }

    function test_addProvider_acceptsTheFirstAndLastSlot() public {
        _addNodes(verifier, 2);
        _appendProvider(verifier, 1, 1);
        _appendProvider(verifier, 191, 191);
        assertEq(verifier.getTotalNodes(), 2);
        (bool known, uint32 id) = verifier.providerIdAt(verifier.getRegistryVersion(), 191);
        assertTrue(known);
        assertEq(id, 191);
    }

    function test_addProvider_revertsForSlotZeroAndPastTheBitmap() public {
        _addNodes(verifier, 1);
        (bytes memory compressed, IVerifier.SchnorrProof memory pop) = _providerRegistration(1);

        vm.expectRevert(IVerifier.InvalidProviderSlot.selector);
        verifier.addProvider(0, compressed, pop, 1);

        vm.expectRevert(IVerifier.InvalidProviderSlot.selector);
        verifier.addProvider(192, compressed, pop, 1);

        vm.expectRevert(IVerifier.InvalidProviderSlot.selector);
        verifier.addProvider(type(uint256).max, compressed, pop, 1);
    }

    function test_addProvider_revertsForNonOwner() public {
        _addNodes(verifier, 1);
        (bytes memory compressed, IVerifier.SchnorrProof memory pop) = _providerRegistration(1);
        uint256 version = verifier.getRegistryVersion();

        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        verifier.addProvider(1, compressed, pop, 1);

        assertEq(verifier.getRegistryVersion(), version, "nothing published");
    }

    function test_removeProvider_revertsForNonOwner() public {
        _addNodes(verifier, 1);
        _appendProvider(verifier, 1, 1);
        uint256 version = verifier.getRegistryVersion();

        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        verifier.removeProvider(1);

        assertEq(verifier.getRegistryVersion(), version, "nothing published");
    }

    function test_addProvider_revertsForATakenSlot() public {
        _addNodes(verifier, 1);
        _appendProvider(verifier, 3, 3);

        (bytes memory compressed, IVerifier.SchnorrProof memory pop) = _providerRegistration(9);
        vm.expectRevert(IVerifier.ProviderSlotTaken.selector);
        verifier.addProvider(3, compressed, pop, 9);
    }

    function test_addProvider_revertsForAnIdUsedBefore() public {
        _addNodes(verifier, 1);
        _appendProvider(verifier, 1, 7);

        (bytes memory compressed, IVerifier.SchnorrProof memory pop) = _providerRegistration(2);
        vm.expectRevert(IVerifier.ProviderIdTaken.selector);
        verifier.addProvider(2, compressed, pop, 7);

        // Removal does not free the id: ids are never reused.
        verifier.removeProvider(1);
        vm.expectRevert(IVerifier.ProviderIdTaken.selector);
        verifier.addProvider(2, compressed, pop, 7);
    }

    function test_addProvider_idZeroIsAnOrdinaryId() public {
        _addNodes(verifier, 1);
        address key = _appendProvider(verifier, 1, 0);
        (bool known, uint32 id) = verifier.providerIdOfKey(key);
        assertTrue(known, "known is what tells id 0 from no provider");
        assertEq(id, 0);
    }

    function test_addProvider_revertsForAKeyThatIsOrWasANode() public {
        _addNodes(verifier, 2);

        // A live node key.
        uint256 nodeSecret = _secret(1);
        bytes memory nodeCompressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), nodeSecret));
        IVerifier.SchnorrProof memory pop =
            MolphaSigLib.providerProofOfPossession(address(verifier), nodeCompressed, nodeSecret);
        vm.expectRevert(IVerifier.ProviderNotEligible.selector);
        verifier.addProvider(1, nodeCompressed, pop, 1);

        // A retired node key stays retired.
        _removeNode(verifier, 0);
        vm.expectRevert(IVerifier.ProviderNotEligible.selector);
        verifier.addProvider(1, nodeCompressed, pop, 1);
    }

    function test_addProvider_revertsForAKeyThatIsOrWasAProvider() public {
        _addNodes(verifier, 1);
        _appendProvider(verifier, 1, 1);
        (bytes memory compressed, IVerifier.SchnorrProof memory pop) = _providerRegistration(1);

        // Live under another slot and id.
        vm.expectRevert(IVerifier.ProviderNotEligible.selector);
        verifier.addProvider(2, compressed, pop, 2);

        // Retired: the key may not come back, so a revoked provider must rotate keys.
        verifier.removeProvider(1);
        vm.expectRevert(IVerifier.ProviderNotEligible.selector);
        verifier.addProvider(1, compressed, pop, 2);
    }

    function test_addNode_revertsForAProviderKey() public {
        _addNodes(verifier, 1);
        _appendProvider(verifier, 1, 1);

        uint256 secret = _providerSecret(1);
        bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));
        IVerifier.SchnorrProof memory pop = _proofOfPossession(address(verifier), compressed, secret);
        vm.expectRevert(IVerifier.NodeNotEligible.selector);
        verifier.addNode(compressed, pop);
    }

    /// @dev The two proofs are over different domains, so neither stands in for the other.
    function test_addProvider_proofOfPossessionIsDomainSeparated() public {
        _addNodes(verifier, 1);
        uint256 secret = _providerSecret(1);
        bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));

        // A node proof does not register a provider.
        IVerifier.SchnorrProof memory nodeProof = _proofOfPossession(address(verifier), compressed, secret);
        vm.expectRevert(IVerifier.InvalidPoP.selector);
        verifier.addProvider(1, compressed, nodeProof, 1);

        // A provider proof does not register a node.
        IVerifier.SchnorrProof memory providerProof =
            MolphaSigLib.providerProofOfPossession(address(verifier), compressed, secret);
        vm.expectRevert(IVerifier.InvalidPoP.selector);
        verifier.addNode(compressed, providerProof);

        // A provider proof for another verifier deployment does not register here.
        IVerifier.SchnorrProof memory otherDeployment =
            MolphaSigLib.providerProofOfPossession(address(0xD00D), compressed, secret);
        vm.expectRevert(IVerifier.InvalidPoP.selector);
        verifier.addProvider(1, compressed, otherDeployment, 1);

        // The right proof under the right domain does.
        verifier.addProvider(1, compressed, providerProof, 1);
        assertEq(verifier.providerStatus(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret).toAddress()), ACTIVE);
    }

    // ---------------------------------------------------------------------
    // removeProvider
    // ---------------------------------------------------------------------

    function test_removeProvider_emptiesTheSlotFromTheNewVersionOn() public {
        _addNodes(verifier, 3);
        address first = _appendProvider(verifier, 1, 11);
        address second = _appendProvider(verifier, 4, 44);
        uint256 versionBefore = verifier.getRegistryVersion();
        address pointerBefore = verifier.getRegistryPointer();
        bytes32 rootBefore = verifier.getRegistryRoot();

        vm.recordLogs();
        verifier.removeProvider(1);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 latest = verifier.getRegistryVersion();
        assertEq(latest, versionBefore + 1);
        assertEq(verifier.getTotalNodes(), 3);
        assertEq(verifier.getRegistryPointer(), pointerBefore, "the node blob is not rewritten");
        assertEq(
            verifier.getRegistryRoot(),
            _expectedProviderRoot(rootBefore, latest, 4, 1, 11, pubkeys[65], block.timestamp)
        );

        (bool known, uint32 id) = verifier.providerIdAt(latest, 1);
        assertFalse(known, "slot 1 is empty from the removal on");
        (known, id) = verifier.providerIdAt(versionBefore, 1);
        assertTrue(known, "the version before still has the key");
        assertEq(id, 11);
        (known, id) = verifier.providerIdAt(latest, 4);
        assertTrue(known, "slot 4 is untouched");
        assertEq(id, 44);

        assertEq(verifier.providerStatus(first), RETIRED);
        assertEq(verifier.providerStatus(second), ACTIVE);
        (known, id) = verifier.providerIdOfKey(first);
        assertTrue(known, "an older version still holds this key");
        assertEq(id, 11);

        assertEq(logs.length, 2);
        (, uint8 op) = abi.decode(logs[0].data, (bytes32, uint8));
        assertEq(op, 4, "provider removed");
        assertEq(logs[1].topics[0], IVerifier.LogProviderRemoved.selector);
        assertEq(address(uint160(uint256(logs[1].topics[1]))), first);
        assertEq(uint256(logs[1].topics[2]), 11);
        (uint256 slot, address keyPointer) = abi.decode(logs[1].data, (uint256, address));
        assertEq(slot, 1);
        assertEq(SSTORE2.read(keyPointer), abi.encodePacked(pubkeys[65].x, pubkeys[65].y), "the removed key");
    }

    function test_removeProvider_revertsForAnEmptySlot() public {
        _addNodes(verifier, 2);
        _appendProvider(verifier, 3, 3);

        vm.expectRevert(IVerifier.ProviderNotFound.selector);
        verifier.removeProvider(2); // below a held slot

        vm.expectRevert(IVerifier.ProviderNotFound.selector);
        verifier.removeProvider(9); // above it

        verifier.removeProvider(3);
        vm.expectRevert(IVerifier.ProviderNotFound.selector);
        verifier.removeProvider(3); // already removed
    }

    function test_removeProvider_revertsForSlotZeroAndPastTheBitmap() public {
        _addNodes(verifier, 1);
        vm.expectRevert(IVerifier.InvalidProviderSlot.selector);
        verifier.removeProvider(0);
        vm.expectRevert(IVerifier.InvalidProviderSlot.selector);
        verifier.removeProvider(192);
    }

    function test_removeProvider_slotIsReusableByANewKeyAndId() public {
        _addNodes(verifier, 2);
        address first = _appendProvider(verifier, 1, 1);
        verifier.removeProvider(1);

        address replacement = _appendProviderWithSecret(verifier, 1, 2, _providerSecret(500));
        assertEq(verifier.providerStatus(replacement), ACTIVE);
        (bool known, uint32 id) = verifier.providerIdOfKey(replacement);
        assertTrue(known);
        assertEq(id, 2);

        // The previous holder is still named by its own id.
        (known, id) = verifier.providerIdOfKey(first);
        assertTrue(known);
        assertEq(id, 1);
    }

    function test_providerIdAt_readsTheSlotOfTheNamedVersion() public {
        _addNodes(verifier, 2);
        _appendProvider(verifier, 1, 7);
        uint256 withSeven = verifier.getRegistryVersion();
        verifier.removeProvider(1);
        uint256 empty = verifier.getRegistryVersion();
        _appendProviderWithSecret(verifier, 1, 11, _providerSecret(500));
        uint256 withEleven = verifier.getRegistryVersion();

        (bool known, uint32 id) = verifier.providerIdAt(withSeven, 1);
        assertTrue(known);
        assertEq(id, 7);
        (known,) = verifier.providerIdAt(empty, 1);
        assertFalse(known, "removed");
        (known, id) = verifier.providerIdAt(withEleven, 1);
        assertTrue(known);
        assertEq(id, 11);

        // Slot 0 (reserved), a slot never held, and the last slot are all empty here.
        (known,) = verifier.providerIdAt(withEleven, 0);
        assertFalse(known);
        (known,) = verifier.providerIdAt(withEleven, 2);
        assertFalse(known);
        (known,) = verifier.providerIdAt(withEleven, 191);
        assertFalse(known);
        // Version 0, before any key.
        (known,) = verifier.providerIdAt(0, 1);
        assertFalse(known);
    }

    function test_providerIdAt_revertsForAnUnknownVersionOrASlotPastTheBitmap() public {
        _addNodes(verifier, 1);
        uint256 latest = verifier.getRegistryVersion();
        vm.expectRevert(IVerifier.InvalidRegistryVersion.selector);
        verifier.providerIdAt(latest + 1, 1);
        vm.expectRevert(IVerifier.InvalidProviderSlot.selector);
        verifier.providerIdAt(latest, 192);
    }

    function test_removeNode_neverTouchesAProviderKey() public {
        _addNodes(verifier, 2);
        address key = _appendProvider(verifier, 1, 1);

        // `removeNode` is for nodes: the provider key has no node status, whatever index is named.
        vm.expectRevert(IVerifier.NodeNotEligible.selector);
        verifier.removeNode(key, 65);
        assertEq(verifier.providerStatus(key), ACTIVE);
    }

    // ---------------------------------------------------------------------
    // verify
    // ---------------------------------------------------------------------

    /// @dev Control: the unchanged node-only path.
    function test_verify_nodeOnlyQuorumStillVerifies() public {
        _addNodes(verifier, 5);
        _appendProvider(verifier, 1, 1);

        IVerifier.Attestation memory att = _signedWithBitmap(verifier, 5, 0x1f, SOURCE, VALUE, _ms(block.timestamp));
        _assertOk(att);
    }

    /// @dev A provider round is `t - 1` nodes plus the provider: the provider is one of the `t`.
    function test_verify_theProviderCountsTowardTheThreshold() public {
        _addNodes(verifier, 5);
        _appendProvider(verifier, 1, 1);
        uint256 providerBit = uint256(1) << 65;

        // Four nodes and the provider meet a threshold of five.
        IVerifier.Attestation memory att =
            _signedWithBitmap(verifier, 5, 0x0f | providerBit, SOURCE, VALUE, _ms(block.timestamp));
        _assertOk(att);

        // Three nodes and the provider are four signers: short of five.
        att = _signedWithBitmap(verifier, 5, 0x07 | providerBit, SOURCE, VALUE, _ms(block.timestamp));
        _assertFails(att, VerifyCodes.R_MALFORMED);

        // Five nodes and the provider meet six.
        att = _signedWithBitmap(verifier, 6, 0x1f | providerBit, SOURCE, VALUE, _ms(block.timestamp));
        _assertOk(att);

        // More signers than the threshold is fine, as for nodes.
        att = _signedWithBitmap(verifier, 3, 0x1f | providerBit, SOURCE, VALUE, _ms(block.timestamp));
        _assertOk(att);
    }

    /// @dev `t == 1` with the provider alone is a valid one-signer attestation, as one node alone is.
    function test_verify_providerBitAloneSatisfiesAThresholdOfOne() public {
        _addNodes(verifier, 5);
        _appendProvider(verifier, 1, 1);

        IVerifier.Attestation memory att =
            _signedWithBitmap(verifier, 1, uint256(1) << 65, SOURCE, VALUE, _ms(block.timestamp));
        _assertOk(att);

        att = _signedWithBitmap(verifier, 2, uint256(1) << 65, SOURCE, VALUE, _ms(block.timestamp));
        _assertFails(att, VerifyCodes.R_MALFORMED);
    }

    function test_verify_providerBitOnAnEmptySlotIsABadQuorum() public {
        _addNodes(verifier, 5);
        _appendProvider(verifier, 1, 1);

        // Enough nodes, and a provider bit on slot 2, which holds no key. The signature is a
        // placeholder: the quorum check comes first.
        IVerifier.Attestation memory att = _placeholder(5, 0x1f | (uint256(1) << 66));
        _assertFails(att, VerifyCodes.R_BAD_QUORUM);

        // Slot 0 is reserved for the Molpha signer and empty in this build.
        att = _placeholder(5, 0x1f | (uint256(1) << 64));
        _assertFails(att, VerifyCodes.R_BAD_QUORUM);

        // Past the last slot.
        att = _placeholder(5, 0x1f | (uint256(1) << 255));
        _assertFails(att, VerifyCodes.R_BAD_QUORUM);

        // A provider bit with no provider at all in the table.
        Verifier bare = new Verifier(address(this));
        for (uint256 i; i < 5; ++i) {
            // `_appendNode` mirrors into `secrets`/`pubkeys`, which were filled above; only the
            // registration matters for this check.
            uint256 secret = _secret(i + 1);
            bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));
            bare.addNode(compressed, _proofOfPossession(address(bare), compressed, secret));
        }
        att = _placeholder(5, 0x1f | (uint256(1) << 70));
        att.payload.registryVersion = uint32(bare.getRegistryVersion());
        (bool ok, uint8 code) = bare.verify(att, 0);
        assertFalse(ok);
        assertEq(code, VerifyCodes.R_BAD_QUORUM);
    }

    /// @dev A removed provider is a hole in the latest version, so its bit no longer names a key.
    function test_verify_removedProviderBitIsABadQuorumAtTheLatestVersion() public {
        _addNodes(verifier, 5);
        _appendProvider(verifier, 1, 1);
        uint256 bitmap = 0x1f | (uint256(1) << 65);

        IVerifier.Attestation memory before =
            _signedWithBitmap(verifier, 5, bitmap, SOURCE, VALUE, _ms(block.timestamp));
        _assertOk(before);

        verifier.removeProvider(1);

        // Signed with the old key against the new latest version: the slot is a hole.
        IVerifier.Attestation memory stale = _signedWithBitmap(verifier, 5, bitmap, SOURCE, VALUE, _ms(block.timestamp));
        _assertFails(stale, VerifyCodes.R_BAD_QUORUM);

        // The attestation made at the previous version keeps verifying through the grace window.
        _assertOk(before);

        // Expiry is judged on the attestation's own timestamp: one stamped past the successor's
        // activation plus the grace, at the old version, is expired.
        uint256 removedAt = block.timestamp;
        vm.warp(removedAt + PREVIOUS_GRACE + 1);
        IVerifier.AttestationPayload memory late = before.payload;
        late.timestamp = _ms(block.timestamp);
        _assertFails(
            MolphaSigLib.buildAttestationWithBitmap(secrets, pubkeys, late, bitmap), VerifyCodes.R_VERSION_EXPIRED
        );
    }

    /// @dev A slot held by three keys in turn: each version resolves the bit to the key that held
    ///      the slot then (the head for the latest key, the history walk for the older two), and a
    ///      version between two keys resolves it to none.
    function test_verify_eachVersionUsesTheKeyTheSlotHeldThen() public {
        _addNodes(verifier, 3);
        uint256 bitmap = 0x7 | (uint256(1) << 65);
        uint256[3] memory keySecrets = [_providerSecret(1), _providerSecret(501), _providerSecret(502)];
        uint256[3] memory heldAt;
        uint256[3] memory emptyAt;
        for (uint256 k; k < 3; ++k) {
            _appendProviderWithSecret(verifier, 1, uint32(100 + k), keySecrets[k]);
            heldAt[k] = verifier.getRegistryVersion();
            verifier.removeProvider(1);
            emptyAt[k] = verifier.getRegistryVersion();
        }

        // One block: every version is inside the grace window, so only the key decides.
        for (uint256 k; k < 3; ++k) {
            (bool known, uint32 id) = verifier.providerIdAt(heldAt[k], 1);
            assertTrue(known);
            assertEq(id, 100 + k);
            (known,) = verifier.providerIdAt(emptyAt[k], 1);
            assertFalse(known);

            for (uint256 j; j < 3; ++j) {
                IVerifier.Attestation memory att = _signedAtVersion(heldAt[k], bitmap, keySecrets[j]);
                if (j == k) {
                    _assertOk(att);
                } else {
                    _assertFails(att, VerifyCodes.R_BAD_SIGNATURE);
                }
            }
            _assertFails(_signedAtVersion(emptyAt[k], bitmap, keySecrets[k]), VerifyCodes.R_BAD_QUORUM);
        }
        // Before the first key.
        _assertFails(_signedAtVersion(heldAt[0] - 1, bitmap, keySecrets[0]), VerifyCodes.R_BAD_QUORUM);
    }

    /// @dev A node change after a provider change keeps the provider: its record covers the
    ///      node's version, and the node blob carries no provider key.
    function test_verify_providerCarriesOverANodeChange() public {
        _addNodes(verifier, 5);
        _appendProvider(verifier, 3, 3);
        // The node in slot 0 leaves and a new key takes its hole, both after the provider change.
        _removeNode(verifier, 0);
        uint256 newSecret = _secret(9);
        bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), newSecret));
        verifier.addNode(compressed, _proofOfPossession(address(verifier), compressed, newSecret));
        secrets[0] = newSecret;
        pubkeys[0] = LibSecp256k1.mulAffine(LibSecp256k1.G(), newSecret);

        uint256 bitmap = 0x1f | (uint256(1) << 67);
        _assertOk(_signedWithBitmap(verifier, 6, bitmap, SOURCE, VALUE, _ms(block.timestamp)));
    }

    /// @dev The provider's key is summed into the coalition key like any other set bit.
    function test_verify_providerKeyIsPartOfTheAggregate() public {
        _addNodes(verifier, 5);
        _appendProvider(verifier, 1, 1);
        uint256 nodeBits = 0x1f;
        uint256 withProvider = nodeBits | (uint256(1) << 65);

        IVerifier.AttestationPayload memory payload = IVerifier.AttestationPayload({
            value: VALUE,
            sourceId: SOURCE,
            registryVersion: uint32(verifier.getRegistryVersion()),
            signaturesRequired: 5,
            timestamp: _ms(block.timestamp)
        });

        // Signed over nodes plus provider: accepted.
        IVerifier.Attestation memory both =
            MolphaSigLib.buildAttestationWithBitmap(secrets, pubkeys, payload, withProvider);
        _assertOk(both);

        // The bitmap names the provider, but the coalition key was built from the nodes alone.
        uint256[] memory nodeIndices = _pickSignerIndices(nodeBits, 5, 5);
        (bytes32 s, address r) =
            MolphaSigLib.sign(_sumPubkeys(nodeIndices), _sumSecrets(nodeIndices), _message(payload, withProvider), 0);
        IVerifier.Attestation memory nodesOnlyKey = _attestation(
            payload, IVerifier.SchnorrSignature({signature: s, commitment: r, signersBitmap: withProvider})
        );
        _assertFails(nodesOnlyKey, VerifyCodes.R_BAD_SIGNATURE);

        // The coalition key includes the provider, but the bitmap does not name it.
        IVerifier.Attestation memory withoutBit = _attestation(
            payload,
            IVerifier.SchnorrSignature({
                signature: both.signature.signature, commitment: both.signature.commitment, signersBitmap: nodeBits
            })
        );
        _assertFails(withoutBit, VerifyCodes.R_BAD_SIGNATURE);

        // The bitmap is part of the signed message: moving the provider bit changes it.
        IVerifier.Attestation memory moved = _attestation(
            payload,
            IVerifier.SchnorrSignature({
                signature: both.signature.signature,
                commitment: both.signature.commitment,
                signersBitmap: nodeBits | (uint256(1) << 66)
            })
        );
        _assertFails(moved, VerifyCodes.R_BAD_QUORUM); // slot 2 holds nothing
    }

    /// @dev A source names one provider, so two provider bits are refused even when both keys are
    ///      live and the signature is genuine.
    function test_verify_twoProviderBitsAreABadQuorum() public {
        _addNodes(verifier, 6);
        _appendProvider(verifier, 1, 1);
        _appendProvider(verifier, 2, 2);
        uint256 both = (uint256(1) << 65) | (uint256(1) << 66);

        // Validly signed over six nodes and both providers.
        _assertFails(
            _signedWithBitmap(verifier, 6, 0x3f | both, SOURCE, VALUE, _ms(block.timestamp)), VerifyCodes.R_BAD_QUORUM
        );
        _assertFails(
            _signedWithBitmap(verifier, 8, 0x3f | both, SOURCE, VALUE, _ms(block.timestamp)), VerifyCodes.R_BAD_QUORUM
        );

        // The provider cap is checked before the threshold: an unreachable threshold still reads
        // as a bad quorum.
        _assertFails(
            _signedWithBitmap(verifier, 9, 0x3f | both, SOURCE, VALUE, _ms(block.timestamp)), VerifyCodes.R_BAD_QUORUM
        );
        _assertFails(
            _signedWithBitmap(verifier, 2, both, SOURCE, VALUE, _ms(block.timestamp)), VerifyCodes.R_BAD_QUORUM
        );

        // Either provider alone with five nodes is a provider round of six.
        _assertOk(_signedWithBitmap(verifier, 6, 0x1f | (uint256(1) << 65), SOURCE, VALUE, _ms(block.timestamp)));
        _assertOk(_signedWithBitmap(verifier, 6, 0x1f | (uint256(1) << 66), SOURCE, VALUE, _ms(block.timestamp)));
    }

    /// @dev The calldata stage's rule, for any bitmap and threshold: more than one bit in 64..255 is
    ///      a bad quorum; otherwise malformed iff fewer set bits than `signaturesRequired`. The
    ///      registry version does not exist, so a bitmap that clears both stops at the next stage.
    function testFuzz_verify_thresholdCountsEverySetBitAndCapsProviders(uint256 bitmap, uint8 required) public view {
        vm.assume(bitmap != 0 && required != 0);

        uint256 providerBits = _popCount(bitmap >> 64);

        IVerifier.Attestation memory att = IVerifier.Attestation({
            payload: IVerifier.AttestationPayload({
                value: VALUE,
                sourceId: SOURCE,
                registryVersion: 999,
                signaturesRequired: required,
                timestamp: _ms(block.timestamp)
            }),
            signature: IVerifier.SchnorrSignature({
                signature: bytes32(uint256(1)), commitment: address(1), signersBitmap: bitmap
            })
        });
        (bool ok, uint8 code) = verifier.verify(att, 0);
        assertFalse(ok);
        if (providerBits > 1) {
            assertEq(code, VerifyCodes.R_BAD_QUORUM);
        } else if (_popCount(bitmap) < required) {
            assertEq(code, VerifyCodes.R_MALFORMED);
        } else {
            assertEq(code, VerifyCodes.R_BAD_REGISTRY_VERSION);
        }
    }

    /// @dev The same rule with a bitmap shaped like a real one: a few node bits and zero, one or two
    ///      provider bits, so the fuzzer does not spend its runs on the many-provider case.
    function testFuzz_verify_providerCapOnSparseBitmaps(uint64 nodeBits, uint8 p1, uint8 p2, bool two, uint8 required)
        public
        view
    {
        uint256 bitmap = uint256(nodeBits) | (uint256(1) << (64 + uint256(p1) % 192));
        if (two) bitmap |= uint256(1) << (64 + uint256(p2) % 192);
        vm.assume(required != 0);
        testFuzz_verify_thresholdCountsEverySetBitAndCapsProviders(bitmap, required);
    }

    // ---------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------

    function _providerRegistration(uint256 slot)
        internal
        view
        returns (bytes memory compressed, IVerifier.SchnorrProof memory pop)
    {
        uint256 secret = _providerSecret(slot);
        compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));
        pop = MolphaSigLib.providerProofOfPossession(address(verifier), compressed, secret);
    }

    function _placeholder(uint256 signaturesRequired, uint256 bitmap)
        internal
        view
        returns (IVerifier.Attestation memory)
    {
        return IVerifier.Attestation({
            payload: IVerifier.AttestationPayload({
                value: VALUE,
                sourceId: SOURCE,
                registryVersion: uint32(verifier.getRegistryVersion()),
                signaturesRequired: uint8(signaturesRequired),
                timestamp: _ms(block.timestamp)
            }),
            signature: IVerifier.SchnorrSignature({
                signature: bytes32(uint256(1)), commitment: address(1), signersBitmap: bitmap
            })
        });
    }

    /// @dev Signs with the node keys and `providerSecret` at bit 65, against `version`.
    function _signedAtVersion(uint256 version, uint256 bitmap, uint256 providerSecret)
        internal
        returns (IVerifier.Attestation memory)
    {
        secrets[65] = providerSecret;
        pubkeys[65] = LibSecp256k1.mulAffine(LibSecp256k1.G(), providerSecret);
        IVerifier.AttestationPayload memory payload = IVerifier.AttestationPayload({
            value: VALUE,
            sourceId: SOURCE,
            registryVersion: uint32(version),
            signaturesRequired: uint8(_popCount(bitmap)),
            timestamp: _ms(block.timestamp)
        });
        return MolphaSigLib.buildAttestationWithBitmap(secrets, pubkeys, payload, bitmap);
    }

    function _assertOk(IVerifier.Attestation memory att) internal view {
        (bool ok, uint8 code) = verifier.verify(att, 0);
        assertTrue(ok);
        assertEq(code, VerifyCodes.R_OK);
    }

    function _assertFails(IVerifier.Attestation memory att, uint8 expectedCode) internal view {
        (bool ok, uint8 code) = verifier.verify(att, 0);
        assertFalse(ok);
        assertEq(code, expectedCode);
    }

    function _popCount(uint256 x) internal pure returns (uint256 n) {
        for (; x != 0; x &= x - 1) {
            ++n;
        }
    }
}
