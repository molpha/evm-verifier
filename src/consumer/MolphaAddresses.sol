// SPDX-License-Identifier: Apache-2.0
pragma solidity >=0.8.4 <0.9.0;

/// @title MolphaAddresses
/// @notice Canonical Molpha deployment addresses for consumers to pin.
/// @dev `Verifier` is deployed through Arachnid's deterministic-deployment proxy with a fixed salt
///      and a pinned constructor argument (the admin), so it lands on the same address on every chain where
///      that proxy exists and standard CREATE2 semantics apply. That is a claim about the chains
///      actually listed in `deployments.json` — NOT about every chain. Chains without the proxy, or
///      with non-standard CREATE2 (e.g. zkSync Era), must read `deployments.json` instead.
///
///      The address is a pure function of (factory, salt, creation code, constructor args). The
///      build therefore sets `bytecode_hash = "none"` so it does not also depend on comments,
///      natspec, or file paths. `test/deploy/MolphaAddresses.t.sol` re-derives everything here and
///      fails if any ingredient drifts.
library MolphaAddresses {
    /// @notice The Molpha verifier (`verify(Attestation,uint64)`).
    /// @dev PROVISIONAL: zero until the provider-signer verifier (64 node slots plus 191 provider
    ///      slots in the signers bitmap, `addProvider` / `removeProvider`, `providerIdAt`) is
    ///      deployed, with provider keys kept apart from the node table. The stable-slots
    ///      deployment, 0xae75409cb23EB85023d23A7AE37B322e53B9d485, is listed under `deprecated` in
    ///      `deployments.json`. The address this build lands on is
    ///      0x1663c6eA00A9D8732BA00582E2193D9a212E30f7.
    address internal constant VERIFIER = address(0);

    /// @notice `keccak256` of the verifier's CREATE2 init code (creation code ++ constructor args).
    bytes32 internal constant VERIFIER_INIT_CODE_HASH =
        0xd24baa23673e8a9b4e80fb9d11dd54e10a4158ea4a05c1dcc35c375a4b377e0c;

    /// @notice Arachnid's deterministic deployment proxy, identical on every supported chain.
    address internal constant CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// @notice CREATE2 salt: `keccak256("MOLPHA_VERIFIER_CHIVCHYN")`.
    bytes32 internal constant VERIFIER_SALT = 0x1a13ffd79d1e3978d58b0c0917160c77790755e53333227fc04e68f2963e93cc;

    /// @notice The verifier's `owner()` at deployment, and a CREATE2 constructor argument.
    address internal constant INITIAL_PROTOCOL_ADMIN = 0x6c6bCc50dDAA6884125e1060DCd6363F8866380A;
}
