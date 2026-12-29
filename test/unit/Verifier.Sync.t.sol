// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Verifier} from "../../src/Verifier.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {IRegistryMirror} from "../../src/interfaces/IRegistryMirror.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {RegistrySyncLib} from "../../src/libs/RegistrySyncLib.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";

/// @notice Deployment, sync and views. Which batches are accepted is `RegistrySyncVectors.t.sol`; this
///         is about this contract: who may call, what is stored, and what an attacker cannot do.
contract VerifierSyncTest is VerifierTestBase {
    using LibSecp256k1 for LibSecp256k1.Point;

    uint32 internal constant MOLPHA = 1;

    // ---------------------------------------------------------------------
    // Building batches by hand
    // ---------------------------------------------------------------------

    function _key(uint256 secret) internal view returns (bytes memory) {
        LibSecp256k1.Point memory p = MolphaSigLib.publicKey(secret);
        return abi.encodePacked(p.x, p.y);
    }

    /// @dev The preimage of version 2 that writes one slot, and the root it leads to.
    function _oneWrite(uint8 slot, bytes memory key) internal view returns (bytes[] memory items, bytes32 root) {
        uint64 at = uint64(block.timestamp);
        items = new bytes[](1);
        items[0] = abi.encodePacked(uint32(2), at, uint8(3), uint8(1), slot, key);
        bytes memory table = RegistrySyncLib.loadTable(verifier.getRegistryPointer());
        for (uint256 i; i < 64; ++i) {
            table[uint256(slot) * 64 + i] = key[i];
        }
        root = RegistrySyncLib.registryRoot(verifier.getRegistryRoot(), 2, at, 3, keccak256(table));
    }

    function _nodeSync(bytes32 root, uint64 nodes) internal view returns (IVerifier.Attestation memory) {
        IVerifier.AttestationPayload memory p = signer.payload(signer.REGISTRY_SOURCE(), root, 3, _ms(block.timestamp));
        p.registryVersion = 2;
        return signer.attestAs(p, nodes, MOLPHA);
    }

    function _add(uint32 keyId, uint32 member, uint256 secret) internal view returns (bytes[] memory items) {
        items = new bytes[](1);
        items[0] = abi.encodePacked(uint8(1), keyId, uint64(block.timestamp), member, _key(secret));
    }

    function _providerSync(bytes[] memory items) internal view returns (IVerifier.Attestation memory) {
        (, bytes32 root) = verifier.getProviderLog();
        for (uint256 i; i < items.length; ++i) {
            root = RegistrySyncLib.providerLogRoot(root, items[i]);
        }
        return signer.attestAs(
            signer.payload(signer.PROVIDER_LOG_SOURCE(), root, 3, _ms(block.timestamp)), signer.nodeBitmap(), MOLPHA
        );
    }

    // ---------------------------------------------------------------------
    // Deployment
    // ---------------------------------------------------------------------

    function test_constructor_fixesItsConfiguration() public view {
        assertEq(verifier.programId(), signer.PROGRAM_ID());
        assertEq(verifier.registrySourceId(), signer.REGISTRY_SOURCE());
        assertEq(verifier.providerLogSourceId(), signer.PROVIDER_LOG_SOURCE());
        assertEq(verifier.syncMaxAge(), 3600);
        assertEq(verifier.getRegistryVersion(), 1);
        assertEq(verifier.getTotalNodes(), 8);
        (uint256 entries,) = verifier.getProviderLog();
        assertEq(entries, 1);
    }

    function _registry() internal view returns (IRegistryMirror.InitialRegistry memory r) {
        r.version = 5;
        r.previousRoot = bytes32(uint256(1));
        r.publishedAt = uint64(block.timestamp);
        r.minSignatures = 3;
        r.nodeKeys = bytes.concat(_key(11), _key(12), _key(13));
    }

    function test_constructor_refusesABadConfiguration() public {
        IRegistryMirror.InitialRegistry memory r = _registry();
        bytes[] memory none = new bytes[](0);
        IRegistryMirror.MirrorConfig memory c = _config();
        c.maxAge = 0;
        vm.expectRevert(IRegistryMirror.InvalidConfig.selector);
        new Verifier(c, r, none);
        c = _config();
        c.registrySourceId = 0;
        vm.expectRevert(IRegistryMirror.InvalidConfig.selector);
        new Verifier(c, r, none);
        c = _config();
        c.providerLogSourceId = 0;
        vm.expectRevert(IRegistryMirror.InvalidConfig.selector);
        new Verifier(c, r, none);
        c = _config();
        c.providerLogSourceId = c.registrySourceId;
        vm.expectRevert(IRegistryMirror.InvalidConfig.selector);
        new Verifier(c, r, none);
    }

    function test_constructor_refusesABadRegistry() public {
        IRegistryMirror.MirrorConfig memory c = _config();
        bytes[] memory none = new bytes[](0);
        IRegistryMirror.InitialRegistry memory r = _registry();
        r.minSignatures = 2;
        vm.expectRevert(IRegistryMirror.MinSignaturesTooLow.selector);
        new Verifier(c, r, none);
        r = _registry();
        r.nodeKeys = bytes.concat(r.nodeKeys, hex"00");
        vm.expectRevert(IRegistryMirror.InvalidNodeTable.selector);
        new Verifier(c, r, none);
        r = _registry();
        r.nodeKeys = new bytes(65 * 64);
        vm.expectRevert(IRegistryMirror.InvalidNodeTable.selector);
        new Verifier(c, r, none);
    }

    /// @dev Trailing empty slots change neither the root nor what is stored.
    function test_constructor_padsAndTrimsTheNodeTable() public {
        IRegistryMirror.InitialRegistry memory r = _registry();
        Verifier short = new Verifier(_config(), r, new bytes[](0));
        r.nodeKeys = bytes.concat(r.nodeKeys, new bytes(61 * 64));
        Verifier full = new Verifier(_config(), r, new bytes[](0));
        assertEq(short.getRegistryRoot(), full.getRegistryRoot());
        assertEq(full.getTotalNodes(), 3);
        assertEq(full.getRegistryPointer().code.length, 1 + 3 * 64);
    }

    /// @dev Without nodes a mirror works but nothing can move it.
    function test_anEmptyMirrorRefusesEverything() public {
        IRegistryMirror.InitialRegistry memory r = _registry();
        r.nodeKeys = "";
        Verifier empty = new Verifier(_config(), r, new bytes[](0));
        assertEq(empty.getTotalNodes(), 0);
        (bytes[] memory items, bytes32 root) = _oneWrite(0, _key(99));
        IVerifier.Attestation memory att = _nodeSync(root, 0xff);
        vm.expectRevert(IRegistryMirror.BelowSyncFloor.selector);
        empty.syncNodes(att, items);
    }

    // ---------------------------------------------------------------------
    // Sync
    // ---------------------------------------------------------------------

    /// @dev The attestation is the authorization.
    function test_anyoneMaySync() public {
        (bytes[] memory items, bytes32 root) = _oneWrite(8, _key(99));
        IVerifier.Attestation memory att = _nodeSync(root, 0xff);
        vm.expectEmit(address(verifier));
        emit IRegistryMirror.RegistryAdvanced(2, root, uint64(block.timestamp));
        vm.prank(address(0xCAFE));
        verifier.syncNodes(att, items);
        assertEq(verifier.getRegistryRoot(), root);
        assertEq(verifier.getTotalNodes(), 9);

        items = _add(2, 7, 1234);
        att = _providerSync(items);
        vm.expectEmit(address(verifier));
        emit IRegistryMirror.ProviderKeyAdded(2, 7, uint64(block.timestamp));
        vm.expectEmit(address(verifier));
        emit IRegistryMirror.ProviderLogAdvanced(2, att.payload.value);
        vm.prank(address(0xCAFE));
        verifier.syncProviders(att, items);
    }

    function test_aRevocationIsAnnounced() public {
        uint32 keyId = signer.addProvider(7);
        vm.expectEmit(address(verifier));
        emit IRegistryMirror.ProviderKeyRevoked(keyId, 7, uint64(block.timestamp));
        signer.revokeProviderKey(keyId);
        (,, uint64 revokedAt,,) = verifier.getProviderKey(keyId);
        assertEq(revokedAt, block.timestamp);
    }

    /// @dev The attack the "keys held before" rule exists for. The attacker puts a node key in the batch
    ///      that cancels the honest signers' keys, so the sum is a key only the attacker knows.
    function test_aRogueNodeKeyInTheBatchCannotSignForIt() public {
        uint256 alone = 424_242;
        // The honest signers are nodes 0..7 and the Molpha signer; the rogue key goes in slot 8.
        uint256 honest = signer.aggregateSecret(0xff, MOLPHA);
        uint256 q = LibSecp256k1.Q();
        bytes memory rogue = _key(addmod(alone, q - honest, q));
        (bytes[] memory items, bytes32 root) = _oneWrite(8, rogue);

        IVerifier.AttestationPayload memory p = signer.payload(signer.REGISTRY_SOURCE(), root, 3, _ms(block.timestamp));
        p.registryVersion = 2;
        IVerifier.Attestation memory forged = MolphaSigLib.attest(p, 0x1ff, MOLPHA, alone);

        vm.expectRevert(abi.encodeWithSelector(IRegistryMirror.AttestationRejected.selector, VerifyCodes.R_BAD_QUORUM));
        verifier.syncNodes(forged, items);

        // Naming only the honest nodes does not help: their real keys do not sum to the attacker's.
        forged = MolphaSigLib.attest(p, 0xff, MOLPHA, alone);
        vm.expectRevert(
            abi.encodeWithSelector(IRegistryMirror.AttestationRejected.selector, VerifyCodes.R_BAD_SIGNATURE)
        );
        verifier.syncNodes(forged, items);
    }

    /// @dev The same with a provider key: a batch cannot bring the Molpha key that signs it.
    function test_aRogueMolphaKeyInTheBatchCannotSignForIt() public {
        uint256 alone = 424_242;
        uint256 q = LibSecp256k1.Q();
        uint256 rogue = addmod(alone, q - signer.aggregateSecret(0xff, 0), q);
        bytes[] memory items = _add(2, 0, rogue);
        IVerifier.AttestationPayload memory p = _providerSync(items).payload;
        IVerifier.Attestation memory forged = MolphaSigLib.attest(p, 0xff, 2, alone);

        vm.expectRevert(abi.encodeWithSelector(IRegistryMirror.AttestationRejected.selector, VerifyCodes.R_BAD_QUORUM));
        verifier.syncProviders(forged, items);
    }

    /// @dev The node checks and the ordinary ones use the version the mirror holds: a removed node
    ///      cannot sign its own removal, and nobody signs for a slot they do not hold.
    function test_aNodeTheBatchChangesMayNotSign() public {
        (bytes[] memory items, bytes32 root) = _oneWrite(3, new bytes(64));
        IVerifier.Attestation memory att = _nodeSync(root, 0xff);
        vm.expectRevert(IRegistryMirror.SignerNotShared.selector);
        verifier.syncNodes(att, items);

        att = _nodeSync(root, 0xff & ~uint64(1 << 3));
        verifier.syncNodes(att, items);
        assertEq(verifier.getTotalNodes(), 8);
        assertFalse(verifier.isNode(MolphaSigLib.publicKey(signer.nodeSecret(3)).toAddress()));
    }

    /// @dev An attestation made for one kind of batch is no use for the other, nor is an ordinary round.
    function test_eachSyncTakesOnlyItsOwnSource() public {
        (bytes[] memory nodes, bytes32 root) = _oneWrite(8, _key(99));
        bytes[] memory providers = _add(2, 7, 1234);
        IVerifier.Attestation memory nodeAtt = _nodeSync(root, 0xff);
        IVerifier.Attestation memory providerAtt = _providerSync(providers);

        vm.expectRevert(IRegistryMirror.WrongSource.selector);
        verifier.syncNodes(providerAtt, nodes);
        vm.expectRevert(IRegistryMirror.WrongSource.selector);
        verifier.syncProviders(nodeAtt, providers);
        nodeAtt.payload.sourceId = SOURCE;
        vm.expectRevert(IRegistryMirror.WrongSource.selector);
        verifier.syncNodes(nodeAtt, nodes);
    }

    /// @dev A sync's own age limit does not depend on what the caller of `verify` uses.
    function test_anOldAttestationCannotSync() public {
        (bytes[] memory items, bytes32 root) = _oneWrite(8, _key(99));
        IVerifier.Attestation memory att = _nodeSync(root, 0xff);
        vm.warp(block.timestamp + 3601);
        vm.expectRevert(IRegistryMirror.AttestationTooOld.selector);
        verifier.syncNodes(att, items);
        vm.warp(block.timestamp - 1);
        verifier.syncNodes(att, items);
    }

    function test_aBatchAppliesOnce() public {
        (bytes[] memory items, bytes32 root) = _oneWrite(8, _key(99));
        IVerifier.Attestation memory att = _nodeSync(root, 0xff);
        verifier.syncNodes(att, items);
        vm.expectRevert(IRegistryMirror.VersionNotNext.selector);
        verifier.syncNodes(att, items);
    }

    /// @dev A version without key changes reads the same stored table.
    function test_aVersionWithoutWritesStoresNoTable() public {
        address table = verifier.getRegistryPointer();
        signer.setMinSignatures(4);
        assertEq(verifier.getRegistryPointer(2), table);
        assertEq(verifier.getTotalNodes(), 8);
        signer.addNode();
        assertTrue(verifier.getRegistryPointer(3) != table);
        assertEq(verifier.getRegistryPointer(1), table);
    }

    /// @dev Holes and trims: a node keeps its slot whatever happens to the others.
    function test_slotsAreStable() public {
        signer.removeNode(7);
        assertEq(verifier.getTotalNodes(), 7, "trailing slots are trimmed");
        signer.removeNode(2);
        assertEq(verifier.getTotalNodes(), 7, "holes are kept");
        assertEq(signer.addNode(), 2, "the hole is reused");
        assertEq(signer.addNode(), 7);
        _assertCode(_signed(8, 0xff, 0), VerifyCodes.R_OK, "all");
        assertEq(verifier.getRegistryVersion(), 5);
    }

    /// @dev A new Molpha key is taken with the old one, and can then sign alone for the old one's end.
    function test_rotatingTheMolphaSigner() public {
        uint32 next = signer.addProvider(0);
        assertEq(next, 2);
        vm.warp(block.timestamp + 10);

        bytes[] memory items = new bytes[](1);
        items[0] = abi.encodePacked(uint8(2), MOLPHA, uint64(block.timestamp));
        IVerifier.AttestationPayload memory p = _providerSync(items).payload;
        verifier.syncProviders(signer.attestAs(p, 0xff, next), items);

        _assertCode(_signed(3, 0xff, MOLPHA), VerifyCodes.R_BAD_QUORUM, "old key");
        _assertCode(_signed(3, 0xff, next), VerifyCodes.R_OK, "new key");

        // The last one stays: without it no batch could ever be signed again.
        items[0] = abi.encodePacked(uint8(2), next, uint64(block.timestamp));
        p = _providerSync(items).payload;
        IVerifier.Attestation memory att = signer.attestAs(p, 0xff, next);
        vm.expectRevert(IRegistryMirror.MolphaSignerMissing.selector);
        verifier.syncProviders(att, items);
    }

    /// @dev Entries that fail take the whole batch with them.
    function test_aProviderBatchIsAllOrNothing() public {
        bytes[] memory items = new bytes[](2);
        items[0] = _add(2, 7, 1234)[0];
        items[1] = _add(4, 7, 1235)[0];
        IVerifier.Attestation memory att = _providerSync(items);
        vm.expectRevert(IRegistryMirror.KeyIdNotNext.selector);
        verifier.syncProviders(att, items);
        (bool known,) = verifier.providerOf(2);
        assertFalse(known);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function test_views_perVersion() public {
        uint256 t0 = BASE_TIME;
        bytes32 root1 = verifier.getRegistryRoot();
        vm.warp(t0 + 50);
        signer.addNode();

        assertEq(verifier.getRegistryRoot(1), root1);
        assertEq(verifier.getRegistryRoot(2), verifier.getRegistryRoot());
        assertEq(verifier.activatesAt(1), t0);
        assertEq(verifier.activatesAt(2), t0 + 50);
        assertEq(verifier.retiredAt(1), t0 + 50);
        assertFalse(verifier.isLatestVersion(1));
        assertTrue(verifier.isLatestVersion(2));
    }

    function test_views_refuseAnUnknownVersion() public {
        vm.expectRevert(IVerifier.InvalidRegistryVersion.selector);
        verifier.getRegistryRoot(2);
        vm.expectRevert(IVerifier.InvalidRegistryVersion.selector);
        verifier.getRegistryPointer(0);
        vm.expectRevert(IVerifier.InvalidRegistryVersion.selector);
        verifier.activatesAt(2);
        vm.expectRevert(IVerifier.InvalidRegistryVersion.selector);
        verifier.minSignatures(2);
        vm.expectRevert(IVerifier.InvalidRegistryVersion.selector);
        verifier.isLatestVersion(2);
        // The newest version has not been superseded.
        vm.expectRevert(IVerifier.InvalidRegistryVersion.selector);
        verifier.retiredAt(1);
    }

    function test_isNode() public view {
        assertTrue(verifier.isNode(MolphaSigLib.publicKey(signer.nodeSecret(0)).toAddress()));
        assertTrue(verifier.isNode(MolphaSigLib.publicKey(signer.nodeSecret(7)).toAddress()));
        assertFalse(verifier.isNode(address(0)));
        // The address of the empty slot's zero point.
        assertFalse(verifier.isNode(LibSecp256k1.Point(0, 0).toAddress()));
    }

    function test_providerViews() public {
        uint32 keyId = signer.addProvider(77);
        (bool known, uint32 member) = verifier.providerOf(keyId);
        assertTrue(known);
        assertEq(member, 77);
        (known, member) = verifier.providerOf(0);
        assertFalse(known);
        (known, member) = verifier.providerOf(3);
        assertFalse(known);

        (uint32 id, uint64 from, uint64 revoked, bytes32 x, bytes32 y) = verifier.getProviderKey(keyId);
        assertEq(id, 77);
        assertEq(from, block.timestamp);
        assertEq(revoked, 0);
        assertTrue(LibSecp256k1.Point(uint256(x), uint256(y)).isOnCurve());
        vm.expectRevert(IVerifier.UnknownProviderKey.selector);
        verifier.getProviderKey(0);
    }

    /// @dev Provider keys that are not points must not panic `verify`. Solana cannot admit them.
    function test_aProviderKeyThatIsNotAPointIsRefused() public {
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encodePacked(uint8(1), uint32(2), uint64(1), uint32(7), bytes32(0), bytes32(uint256(5)));
        items[1] = abi.encodePacked(uint8(1), uint32(3), uint64(1), uint32(7), type(uint256).max, uint256(5));
        verifier.syncProviders(_providerSync(items), items);
        IVerifier.Attestation memory att = _signed(3, 0xff, 0);
        att.signature.providerKeyId = 2;
        _assertCode(att, VerifyCodes.R_BAD_AGGREGATE, "x = 0");
        att.signature.providerKeyId = 3;
        (bool ok,) = verifier.verify(att, 0);
        assertFalse(ok, "x past the field prime");
    }
}
