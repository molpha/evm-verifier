// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {console2} from "forge-std/Test.sol";

import {Verifier} from "../../src/Verifier.sol";
import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";
import {VerifyCodes} from "../../src/libs/VerifyCodes.sol";
import {MolphaSigLib} from "../../src/test-utils/MolphaSigLib.sol";
import {MolphaLibHarness} from "../consumer/MolphaLibHarness.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";

/// @dev Provider-signer gas. Run with `FOUNDRY_PROFILE=gas forge test -vv --match-contract VerifierProviderGasTest`.
///
///      Every scenario starts from 12 nodes. A provider slot sets the key table's length (`65 + slot`
///      slots), and every later registry mutation rewrites the whole table, so node operations are
///      measured with no provider, a provider in slot 1 and a provider in slot 191.
contract VerifierProviderGasTest is VerifierTestBase {
    using LibSecp256k1 for LibSecp256k1.Point;

    uint256 internal constant BASE_TRANSACTION_GAS = 21_000;
    uint256 internal constant NODES = 12;
    uint256 internal constant THRESHOLD = 5;
    bytes32 internal constant SOURCE = keccak256("MOLPHA_PROVIDER_GAS_JOB");

    function _calldataCost(bytes memory data) internal pure returns (uint256 cost) {
        for (uint256 i; i < data.length; ++i) {
            cost += data[i] == 0 ? 4 : 16;
        }
    }

    /// @dev Execution gas of one call, cold (the target's account and storage cooled first) or warm.
    function _gasOf(address to, bytes memory data, bool cold) internal returns (uint256 used, bytes memory ret) {
        if (cold) vm.cool(to);
        uint256 before = gasleft();
        bool ok;
        (ok, ret) = to.call(data);
        used = before - gasleft();
        require(ok, "call reverted");
    }

    function _log(string memory label, uint256 execution, bytes memory data) internal view {
        uint256 calldataCost = _calldataCost(data);
        console2.log(
            string.concat(
                label,
                " execution=",
                vm.toString(execution),
                " calldata=",
                vm.toString(calldataCost),
                " total=",
                vm.toString(execution + calldataCost + BASE_TRANSACTION_GAS)
            )
        );
    }

    /// @dev 12 nodes, then a provider in `providerSlot` (0 = none).
    function _registry(uint256 providerSlot) internal returns (Verifier target) {
        target = new Verifier(address(this));
        _addNodes(target, NODES);
        if (providerSlot != 0) _appendProvider(target, providerSlot, 7);
    }

    function _providerCall(Verifier target, uint256 slot, uint32 id) internal view returns (bytes memory) {
        uint256 secret = _providerSecret(slot);
        bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));
        return abi.encodeCall(
            IVerifier.addProvider,
            (slot, compressed, MolphaSigLib.providerProofOfPossession(address(target), compressed, secret), id)
        );
    }

    function _nodeCall(Verifier target, uint256 secretIndex) internal view returns (bytes memory) {
        uint256 secret = _secret(secretIndex);
        bytes memory compressed = LibSecp256k1.compress(LibSecp256k1.mulAffine(LibSecp256k1.G(), secret));
        return abi.encodeCall(IVerifier.addNode, (compressed, _proofOfPossession(address(target), compressed, secret)));
    }

    function testGas_providerRegistry() public {
        uint256[2] memory slots = [uint256(1), 191];
        for (uint256 i; i < slots.length; ++i) {
            vm.pauseGasMetering();
            Verifier target = _registry(0);
            bytes memory data = _providerCall(target, slots[i], 7);
            vm.resumeGasMetering();
            (uint256 gasUsed,) = _gasOf(address(target), data, true);
            vm.pauseGasMetering();
            _log(string.concat("addProvider nodes=12 slot=", vm.toString(slots[i]), " (cold)"), gasUsed, data);
            vm.resumeGasMetering();
        }
        for (uint256 i; i < slots.length; ++i) {
            vm.pauseGasMetering();
            Verifier target = _registry(slots[i]);
            bytes memory data = abi.encodeCall(IVerifier.removeProvider, (slots[i]));
            vm.resumeGasMetering();
            (uint256 gasUsed,) = _gasOf(address(target), data, true);
            vm.pauseGasMetering();
            _log(string.concat("removeProvider nodes=12 slot=", vm.toString(slots[i]), " (cold)"), gasUsed, data);
            vm.resumeGasMetering();
        }
    }

    /// @dev The 12th node, and a node removal, with no provider / a provider in slot 1 / in slot 191.
    function testGas_nodeOpsBesideAProvider() public {
        uint256[3] memory slots = [uint256(0), 1, 191];
        for (uint256 i; i < slots.length; ++i) {
            vm.pauseGasMetering();
            Verifier target = new Verifier(address(this));
            _addNodes(target, NODES - 1);
            if (slots[i] != 0) _appendProvider(target, slots[i], 7);
            bytes memory data = _nodeCall(target, NODES);
            vm.resumeGasMetering();
            (uint256 gasUsed,) = _gasOf(address(target), data, true);
            vm.pauseGasMetering();
            _log(string.concat("addNode 12th, provider slot=", vm.toString(slots[i]), " (cold)"), gasUsed, data);
            vm.resumeGasMetering();
        }
        for (uint256 i; i < slots.length; ++i) {
            vm.pauseGasMetering();
            Verifier target = _registry(slots[i]);
            bytes memory data = abi.encodeCall(IVerifier.removeNode, (pubkeys[4].toAddress(), 4));
            vm.resumeGasMetering();
            (uint256 gasUsed,) = _gasOf(address(target), data, true);
            vm.pauseGasMetering();
            _log(string.concat("removeNode slot 4, provider slot=", vm.toString(slots[i]), " (cold)"), gasUsed, data);
            vm.resumeGasMetering();
        }
    }

    /// @dev On one registry (12 nodes + a provider): five nodes, against four nodes and the provider.
    function testGas_providerRounds() public {
        uint256[2] memory slots = [uint256(1), 191];
        MolphaLibHarness harness = new MolphaLibHarness();
        for (uint256 i; i < slots.length; ++i) {
            vm.pauseGasMetering();
            Verifier target = _registry(slots[i]);
            uint256 nodeOnly = 0x1f; // nodes 0..4
            uint256 withProvider = 0x0f | (uint256(1) << (NODE_SLOTS + slots[i])); // nodes 0..3 + provider
            bytes memory nodeOnlyCall = abi.encodeCall(
                IVerifier.verify,
                (_signedWithBitmap(target, THRESHOLD, nodeOnly, SOURCE, bytes32(uint256(1)), _ms(BASE_TIME + 1)), 0)
            );
            IVerifier.Attestation memory providerAtt =
                _signedWithBitmap(target, THRESHOLD, withProvider, SOURCE, bytes32(uint256(2)), _ms(BASE_TIME + 1));
            bytes memory providerCall = abi.encodeCall(IVerifier.verify, (providerAtt, 0));
            bytes memory provenanceCall =
                abi.encodeCall(MolphaLibHarness.verifyProvenance, (IVerifier(address(target)), providerAtt, 0, 7));
            bytes memory idAtCall = abi.encodeCall(IVerifier.providerIdAt, (target.getRegistryVersion(), slots[i]));
            string memory tag = string.concat(" provider slot=", vm.toString(slots[i]));
            vm.resumeGasMetering();

            (uint256 cold, bytes memory ret) = _gasOf(address(target), nodeOnlyCall, true);
            _assertOk(ret);
            (uint256 warm,) = _gasOf(address(target), nodeOnlyCall, false);
            vm.pauseGasMetering();
            _log(string.concat("verify 5 nodes,", tag, " (cold)"), cold, nodeOnlyCall);
            _log(string.concat("verify 5 nodes,", tag, " (warm)"), warm, nodeOnlyCall);
            vm.resumeGasMetering();

            (cold, ret) = _gasOf(address(target), providerCall, true);
            _assertOk(ret);
            (warm,) = _gasOf(address(target), providerCall, false);
            vm.pauseGasMetering();
            _log(string.concat("verify 4 nodes + provider,", tag, " (cold)"), cold, providerCall);
            _log(string.concat("verify 4 nodes + provider,", tag, " (warm)"), warm, providerCall);
            vm.resumeGasMetering();

            vm.cool(address(harness));
            (cold, ret) = _gasOf(address(target), idAtCall, true);
            (warm,) = _gasOf(address(target), idAtCall, false);
            vm.pauseGasMetering();
            _log(string.concat("providerIdAt,", tag, " (cold)"), cold, idAtCall);
            _log(string.concat("providerIdAt,", tag, " (warm)"), warm, idAtCall);
            vm.resumeGasMetering();

            vm.cool(address(target));
            (cold, ret) = _gasOf(address(harness), provenanceCall, true);
            _assertOk(ret);
            (warm,) = _gasOf(address(harness), provenanceCall, false);
            vm.pauseGasMetering();
            _log(string.concat("verifyProvenance via a consumer,", tag, " (cold)"), cold, provenanceCall);
            _log(string.concat("verifyProvenance via a consumer,", tag, " (warm)"), warm, provenanceCall);
            vm.resumeGasMetering();
        }
    }

    function _assertOk(bytes memory ret) internal pure {
        (bool ok, uint8 code) = abi.decode(ret, (bool, uint8));
        require(ok && code == VerifyCodes.R_OK, "not R_OK");
    }
}
