// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";

import {Verifier} from "../../src/Verifier.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {IRegistryMirror} from "../../src/interfaces/IRegistryMirror.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {VerifierLib} from "../../src/libs/VerifierLib.sol";
import {MolphaTestSigner} from "../../src/test-utils/MolphaTestSigner.sol";

/// @dev Helpers over `MolphaTestSigner`, which signs with real keys and changes the registry through
///      real syncs. Nothing here writes the verifier's storage except `_injectSuccessor`.
abstract contract VerifierTestBase is Test {
    uint256 internal constant BASE_TIME = 1_700_000_000;
    uint256 internal constant GRACE = 600;

    bytes32 internal constant SOURCE = keccak256("MOLPHA_TEST_SOURCE");
    bytes32 internal constant VALUE = bytes32(uint256(777));

    /// @dev Storage slots of `Verifier`; `_injectSuccessor` checks them through the public views.
    uint256 internal constant ENTRIES_SLOT = 0;
    uint256 internal constant PROVIDER_RECORDS_SLOT = 2;
    uint256 internal constant HEAD_SLOT = 5;

    MolphaTestSigner internal signer;
    Verifier internal verifier;

    function setUp() public virtual {
        vm.warp(BASE_TIME);
        _deploy(8);
    }

    function _deploy(uint256 nodes) internal {
        signer = new MolphaTestSigner(nodes);
        verifier = signer.verifier();
    }

    /// @dev `timestamp` is unix milliseconds; chain clocks and registry times are seconds.
    function _ms(uint256 secondsValue) internal pure returns (uint64) {
        return uint64(secondsValue * 1000);
    }

    /// @dev A round over the newest version, dated now, signed by exactly `nodes` and `keyId`.
    function _signed(uint8 required, uint64 nodes, uint32 keyId) internal view returns (IVerifier.Attestation memory) {
        return _signedAt(required, nodes, keyId, _ms(block.timestamp));
    }

    function _signedAt(uint8 required, uint64 nodes, uint32 keyId, uint64 timestamp)
        internal
        view
        returns (IVerifier.Attestation memory)
    {
        return signer.attestAs(signer.payload(SOURCE, VALUE, required, timestamp), nodes, keyId);
    }

    function _assertCode(IVerifier.Attestation memory att, uint8 expected, string memory what) internal view {
        _assertCode(att, 0, expected, what);
    }

    function _assertCode(IVerifier.Attestation memory att, uint64 maxAge, uint8 expected, string memory what)
        internal
        view
    {
        (bool ok, uint8 code) = verifier.verify(att, maxAge);
        assertEq(code, expected, what);
        assertEq(ok, expected == VerifyCodes.R_OK, what);
    }

    /// @dev Makes `target` hold one more version, published at `publishedAt`, with the same nodes.
    ///      For tests about the window alone, where no batch could lead to that state.
    function _injectSuccessor(Verifier target, uint64 publishedAt) internal {
        uint256 version = target.getRegistryVersion();
        bytes32 slot = keccak256(abi.encode(version, ENTRIES_SLOT));
        uint256 entry = uint256(vm.load(address(target), slot));
        uint256 next = VerifierLib.packEntry(
            VerifierLib.pointerOf(entry),
            VerifierLib.slotCount(entry),
            VerifierLib.liveNodes(entry),
            uint8(VerifierLib.minSignatures(entry)),
            publishedAt
        );
        vm.store(address(target), slot, bytes32(VerifierLib.superseded(entry)));
        vm.store(address(target), keccak256(abi.encode(version + 1, ENTRIES_SLOT)), bytes32(next));
        uint256 head = uint256(vm.load(address(target), bytes32(HEAD_SLOT)));
        assertEq(uint32(head), version, "head slot");
        vm.store(address(target), bytes32(HEAD_SLOT), bytes32(head + 1));

        assertEq(target.getRegistryVersion(), version + 1, "injected version");
        assertEq(target.retiredAt(version), publishedAt, "injected publish time");
        assertFalse(target.isLatestVersion(version));
    }

    function _config() internal view returns (IRegistryMirror.MirrorConfig memory) {
        return IRegistryMirror.MirrorConfig({
            programId: signer.PROGRAM_ID(),
            registrySourceId: signer.REGISTRY_SOURCE(),
            providerLogSourceId: signer.PROVIDER_LOG_SOURCE(),
            maxAge: 3600
        });
    }
}
