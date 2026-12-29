// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

/// @title DeployConstants
/// @notice Shared CREATE2 deployment parameters for cross-chain deterministic addresses.
/// @dev The predicted address depends on: CREATE2 factory, salt, init code (bytecode + constructor args),
///      and compiler settings. The constructor args are the mirror state file (`MirrorState`), so every
///      chain gets the same address only when it is deployed from the same file with the same Foundry
///      profile. A mirror deployed from an older file catches up by syncing.
library DeployConstants {
    /// @dev Fixed salt for `Verifier` CREATE2 deployment.
    bytes32 internal constant VERIFIER_SALT = keccak256("MOLPHA_VERIFIER_CHIVCHYN");
}
