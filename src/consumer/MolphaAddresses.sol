// SPDX-License-Identifier: Apache-2.0
pragma solidity >=0.8.4 <0.9.0;

/// @title MolphaAddresses
/// @notice Canonical Molpha deployment addresses for consumers to pin.
/// @dev `Verifier` is deployed through Arachnid's deterministic-deployment proxy with a fixed salt.
///      Its constructor arguments are the registry state it starts to mirror (`mirror-state.json`), so it
///      lands on the same address on every chain that is deployed from the same state file, where that
///      proxy exists and standard CREATE2 semantics apply. That is a claim about the chains actually
///      listed in `deployments.json`, NOT about every chain. Chains without the proxy, or with
///      non-standard CREATE2 (e.g. zkSync Era), must read `deployments.json` instead.
///
///      The address is a pure function of (factory, salt, creation code, constructor args). The
///      build therefore sets `bytecode_hash = "none"` so it does not also depend on comments,
///      natspec, or file paths. `test/deploy/MolphaAddresses.t.sol` re-derives everything here and
///      fails if any ingredient drifts.
library MolphaAddresses {
    /// @notice The Molpha verifier (`verify(Attestation,uint64)`).
    /// @dev PROVISIONAL: zero until the registry-mirror verifier is deployed. Earlier deployments are
    ///      listed under `deprecated` in `deployments.json`; none of them has this interface.
    address internal constant VERIFIER = address(0);

    /// @notice `keccak256` of the verifier's CREATE2 init code (creation code ++ constructor args).
    /// @dev PROVISIONAL, like `VERIFIER`.
    bytes32 internal constant VERIFIER_INIT_CODE_HASH = bytes32(0);

    /// @notice Arachnid's deterministic deployment proxy, identical on every supported chain.
    address internal constant CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// @notice CREATE2 salt: `keccak256("MOLPHA_VERIFIER_CHIVCHYN")`.
    bytes32 internal constant VERIFIER_SALT = 0x1a13ffd79d1e3978d58b0c0917160c77790755e53333227fc04e68f2963e93cc;
}
