// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {MirrorState} from "../../script/libs/MirrorState.sol";
import {IRegistryMirror} from "../../src/interfaces/IRegistryMirror.sol";
import {Verifier} from "../../src/Verifier.sol";

/// @notice Real data: `mirror-state.json` is what `scripts/mirror-state.mjs` read from the program on
///         Solana devnet in December 2026 (the two source ids are placeholders). The verifier
///         must work out the roots that program stored.
contract MirrorStateTest is Test {
    using stdJson for string;

    string internal json;

    function setUp() public {
        json = vm.readFile("test/fixtures/mirror-state.json");
    }

    function _deploy(string memory state) internal returns (Verifier) {
        (
            IRegistryMirror.MirrorConfig memory config,
            IRegistryMirror.InitialRegistry memory registry,
            bytes[] memory entries
        ) = MirrorState.read(state);
        return new Verifier(config, registry, entries);
    }

    function requireSolanaRoots(string memory state, Verifier verifier) external view {
        MirrorState.requireSolanaRoots(state, verifier);
    }

    function test_theVerifierReachesSolanasRoots() public {
        Verifier verifier = _deploy(json);
        this.requireSolanaRoots(json, verifier);
        assertEq(verifier.getRegistryVersion(), 5);
        assertEq(verifier.getTotalNodes(), 5);
        (bool known, uint32 member) = verifier.providerOf(1);
        assertTrue(known);
        assertEq(member, 0, "the Molpha signer");
        assertEq(verifier.programId(), json.readBytes32(".config.programId"));
    }

    function test_aChangedStateIsNoticed() public {
        (
            IRegistryMirror.MirrorConfig memory config,
            IRegistryMirror.InitialRegistry memory registry,
            bytes[] memory entries
        ) = MirrorState.read(json);
        registry.publishedAt += 1;
        Verifier verifier = new Verifier(config, registry, entries);
        vm.expectRevert(MirrorState.RootsDifferFromSolana.selector);
        this.requireSolanaRoots(json, verifier);

        registry.publishedAt -= 1;
        verifier = new Verifier(config, registry, new bytes[](0));
        vm.expectRevert(MirrorState.RootsDifferFromSolana.selector);
        this.requireSolanaRoots(json, verifier);
    }
}
