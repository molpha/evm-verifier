// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/Test.sol";

import {IVerifier} from "../../src/interfaces/IVerifier.sol";
import {VerifierTestBase} from "../shared/VerifierTestBase.sol";

/// @dev Run with `FOUNDRY_PROFILE=gas forge test -vv`. Execution plus calldata plus the 21,000 of a
///      transaction, with cold storage: what the call costs on its own.
contract VerifierGasTest is VerifierTestBase {
    uint256 internal constant BASE_TRANSACTION_GAS = 21_000;

    function _calldataCost(bytes memory data) private pure returns (uint256 cost) {
        for (uint256 i; i < data.length; ++i) {
            cost += data[i] == 0 ? 4 : 16;
        }
    }

    function _measure(string memory label, bytes memory data) private {
        vm.cool(address(verifier));
        vm.cool(verifier.getRegistryPointer());
        uint256 gasBefore = gasleft();
        (bool ok,) = address(verifier).call(data);
        uint256 execution = gasBefore - gasleft();
        assertTrue(ok);
        uint256 calldataCost = _calldataCost(data);
        console2.log(
            string.concat(
                label,
                ": execution=",
                vm.toString(execution),
                " calldata=",
                vm.toString(calldataCost),
                " total=",
                vm.toString(execution + calldataCost + BASE_TRANSACTION_GAS)
            )
        );
    }

    function _verify(uint256 nodes, uint8 required, uint64 signers, uint32 keyId, uint64 maxAge) private {
        IVerifier.Attestation memory att = _signed(required, signers, keyId);
        _measure(
            string.concat(
                "verify nodes=", vm.toString(nodes), " t=", vm.toString(required), keyId == 0 ? "" : " provider"
            ),
            abi.encodeCall(IVerifier.verify, (att, maxAge))
        );
        (bool ok,) = verifier.verify(att, maxAge);
        assertTrue(ok);
    }

    function testGas_verify() public {
        _verify(8, 5, 0x1f, 0, 0);
        _verify(8, 5, 0x0f, 1, 0);
        _verify(8, 5, 0x1f, 0, 60);
        _deploy(64);
        _verify(64, 3, 0x7, 0, 0);
        _verify(64, 5, 0x1f, 0, 0);
        _verify(64, 9, 0x1ff, 0, 0);
        _verify(64, 18, 0x3ffff, 0, 0);
        _verify(64, 18, 0x1ffff, 1, 0);
        _verify(64, 64, type(uint64).max, 0, 0);
    }

    /// @dev The signer signs with every live node it can, so these are upper bounds for the size.
    function testGas_sync() public {
        _sync(8);
        _sync(63);
    }

    function _sync(uint256 nodes) private {
        _deploy(nodes);
        string memory label = string.concat("sync nodes=", vm.toString(nodes));
        _replay(string.concat(label, " add node"), 0);
        _replay(string.concat(label, " minSignatures"), 1);
        _replay(string.concat(label, " add provider"), 2);
        _replay(string.concat(label, " revoke provider"), 3);
    }

    /// @dev Lets the signer make its batch, takes the calldata of the sync, and measures it again from
    ///      the state before.
    function _replay(string memory label, uint256 change) private {
        uint256 snapshot = vm.snapshotState();
        vm.startStateDiffRecording();
        _change(change);
        bytes memory data = _syncCalldata();
        vm.revertToState(snapshot);
        _measure(label, data);
        vm.revertToState(snapshot);
        _change(change);
    }

    function _change(uint256 change) private {
        if (change == 0) signer.addNode();
        else if (change == 1) signer.setMinSignatures(4);
        else if (change == 2) signer.addProvider(7);
        else signer.revokeProviderKey(2);
    }

    function _syncCalldata() private returns (bytes memory) {
        VmAccess[] memory accesses = _accesses();
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].account != address(verifier) || accesses[i].data.length < 4) continue;
            bytes4 selector = bytes4(accesses[i].data);
            if (selector == verifier.syncNodes.selector || selector == verifier.syncProviders.selector) {
                return accesses[i].data;
            }
        }
        revert("no sync");
    }

    struct VmAccess {
        address account;
        bytes data;
    }

    function _accesses() private returns (VmAccess[] memory out) {
        Vm.AccountAccess[] memory all = vm.stopAndReturnStateDiff();
        out = new VmAccess[](all.length);
        for (uint256 i; i < all.length; ++i) {
            out[i] = VmAccess(all[i].account, all[i].data);
        }
    }
}
