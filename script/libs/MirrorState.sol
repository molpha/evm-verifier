// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {stdJson} from "forge-std/StdJson.sol";

import {IRegistryMirror} from "../../src/interfaces/IRegistryMirror.sol";
import {Verifier} from "../../src/Verifier.sol";

/// @title MirrorState
/// @notice The state a mirror starts at, as `scripts/mirror-state.mjs` reads it from Solana.
library MirrorState {
    using stdJson for string;

    /// @dev The deployed contract disagrees with the roots in the file, which are Solana's own.
    error RootsDifferFromSolana();

    /// @dev The ABI-encoded constructor arguments.
    function constructorArgs(string memory json) internal view returns (bytes memory) {
        (
            IRegistryMirror.MirrorConfig memory config,
            IRegistryMirror.InitialRegistry memory registry,
            bytes[] memory entries
        ) = read(json);
        return abi.encode(config, registry, entries);
    }

    function read(string memory json)
        internal
        view
        returns (
            IRegistryMirror.MirrorConfig memory config,
            IRegistryMirror.InitialRegistry memory registry,
            bytes[] memory entries
        )
    {
        config = IRegistryMirror.MirrorConfig({
            programId: json.readBytes32(".config.programId"),
            registrySourceId: json.readBytes32(".config.registrySourceId"),
            providerLogSourceId: json.readBytes32(".config.providerLogSourceId"),
            maxAge: uint64(json.readUint(".config.maxAge"))
        });
        registry = IRegistryMirror.InitialRegistry({
            version: uint32(json.readUint(".registry.version")),
            previousRoot: json.readBytes32(".registry.previousRoot"),
            publishedAt: uint64(json.readUint(".registry.publishedAt")),
            minSignatures: uint8(json.readUint(".registry.minSignatures")),
            nodeKeys: json.readBytes(".registry.nodeKeys")
        });
        entries = json.readBytesArrayOr(".providerLog", new bytes[](0));
    }

    /// @dev The contract works both roots out from the data. Equal to Solana's, the data is Solana's.
    function requireSolanaRoots(string memory json, Verifier verifier) internal view {
        (, bytes32 logRoot) = verifier.getProviderLog();
        if (
            verifier.getRegistryRoot() != json.readBytes32(".solana.root")
                || logRoot != json.readBytes32(".solana.providerLogRoot")
        ) revert RootsDifferFromSolana();
    }
}
