// SPDX-License-Identifier: Apache-2.0
pragma solidity >=0.8.4 <0.9.0;

/// @title IVerifier
/// @notice Verifies Molpha attestations, and shows the registry they are checked against.
/// @dev How the registry changes is `IRegistryMirror`; a consumer does not need it.
interface IVerifier {
    /// @dev The registry version is not held by this verifier.
    error InvalidRegistryVersion();
    /// @dev No provider key has this id.
    error UnknownProviderKey();

    /// @notice The aggregate Schnorr signature of a round, and who made it.
    /// @dev The aggregate key is the sum of every signer's key. A set bit on an empty slot is refused
    ///      (`R_BAD_QUORUM`), and so is a provider key that is unknown or was not valid at the round's
    ///      time.
    /// @param signature Schnorr scalar `s`
    /// @param commitment Ethereum address of the commitment point `R`
    /// @param nodeBitmap Bit `i` is set iff the node in slot `i` of `registryVersion` signed
    /// @param providerKeyId The provider key that signed, or 0 for none. It counts toward
    ///        `signaturesRequired` like one node.
    struct SchnorrSignature {
        bytes32 signature;
        address commitment;
        uint64 nodeBitmap;
        uint32 providerKeyId;
    }

    /// @notice The signed half of an attestation: everything covered by the aggregate signature.
    /// @dev Field order is load-bearing. It defines the signed preimage built by
    ///      `VerifierLib.constructMessage` and mirrored by the Cairo, Rust, and node signers.
    ///      The signature's `nodeBitmap` and `providerKeyId` close that preimage.
    ///      Never reorder, insert, or widen a field without a coordinated cross-VM release.
    /// @param value Opaque 32-byte result. Either one ABI-encoded word (kind A) or
    ///        `keccak256(abi.encode(fields...))` (kind B). The verifier never learns which.
    /// @param sourceId Canonical data source identifier
    /// @param registryVersion The registry version
    /// @param signaturesRequired The number of signers required, a provider counting as one
    /// @param timestamp Gateway-assigned round time in unix MILLISECONDS. `maxAge` and registry
    ///        times are in seconds, so compare against `block.timestamp` using
    ///        `timestamp / 1000`.
    struct AttestationPayload {
        bytes32 value;
        bytes32 sourceId;
        uint32 registryVersion;
        uint8 signaturesRequired;
        uint64 timestamp;
    }

    /// @notice A signed payload: what a consumer receives and forwards to `verify`.
    /// @dev Both members are static structs, so `Attestation` is itself static and encodes
    ///      inline in the calldata head — the wrapper costs nothing over passing the two
    ///      members separately.
    /// @param payload The signed fields
    /// @param signature The aggregate Schnorr signature over `payload`
    struct Attestation {
        AttestationPayload payload;
        SchnorrSignature signature;
    }

    /// @notice Verify an attestation's aggregate Schnorr signature
    /// @dev Total function: never reverts on the verification path. Every rejection is
    ///      `(false, code)`. Consumers that want reverting semantics should use `MolphaLib`.
    ///      Any `signaturesRequired` live signers may sign. The verifier does not check which nodes
    ///      the round was assigned to, nor which provider a source names (use
    ///      `MolphaLib.verifyProvenance`).
    /// @param attestation The signed payload and its aggregate signature
    /// @param maxAge Maximum age in seconds for `attestation.payload.timestamp / 1000` relative
    ///        to `block.timestamp` (freshness is second-resolution; the timestamp itself is unix
    ///        milliseconds). Pass `0` to skip the freshness check.
    /// @return success True when the signature is valid
    /// @return code Result code; see `VerifyCodes`
    function verify(Attestation calldata attestation, uint64 maxAge) external view returns (bool success, uint8 code);

    // ---- Nodes ----

    /// @notice The newest registry version this verifier holds
    /// @dev Solana may be ahead. A round stamped with a version this verifier does not have yet is
    ///      `R_BAD_REGISTRY_VERSION` until someone syncs it.
    function getRegistryVersion() external view returns (uint256 registryVersion);

    /// @notice Node slots of the newest version up to the last live one, holes included
    function getTotalNodes() external view returns (uint256 totalNodes);

    /// @notice The registry root of the newest version, equal to Solana's for that version
    function getRegistryRoot() external view returns (bytes32 root);

    /// @notice The registry root of `registryVersion`
    function getRegistryRoot(uint256 registryVersion) external view returns (bytes32 root);

    /// @notice Where the newest version's node keys are stored
    /// @dev The code at the pointer is one zero byte, then 64 bytes `x || y` per slot of
    ///      `getTotalNodes()`, zeros for a hole.
    function getRegistryPointer() external view returns (address registryPointer);

    /// @notice Where the node keys of `registryVersion` are stored
    function getRegistryPointer(uint256 registryVersion) external view returns (address registryPointer);

    /// @notice When Solana published `registryVersion`, unix seconds: the first second it is valid in
    function activatesAt(uint256 registryVersion) external view returns (uint256 ts);

    /// @notice When Solana published the version after `registryVersion`, unix seconds
    /// @dev The version still accepts rounds dated up to 600 seconds later. Reverts
    ///      `InvalidRegistryVersion` while no successor is known here.
    function retiredAt(uint256 registryVersion) external view returns (uint256 ts);

    /// @notice The lowest `signaturesRequired` a round over `registryVersion` may have
    function minSignatures(uint256 registryVersion) external view returns (uint256 signatures);

    /// @notice Whether `registryVersion` is the newest version this verifier holds
    function isLatestVersion(uint256 registryVersion) external view returns (bool latest);

    /// @notice Whether the key with the Ethereum address `node` is live in the newest version
    /// @dev Reads the whole node table: meant for calls from outside the chain.
    function isNode(address node) external view returns (bool);

    // ---- Provider keys ----

    /// @notice Who a provider key belongs to
    /// @param keyId The attestation's `providerKeyId`
    /// @return known False when no key has this id
    /// @return memberId The provider's stable id, the one its Solana registration gave it. Member 0 is
    ///         the Molpha signer. An id never changes its key or its member.
    function providerOf(uint32 keyId) external view returns (bool known, uint32 memberId);

    /// @notice A provider key's whole record; reverts `UnknownProviderKey` when there is none
    /// @return memberId The provider's stable id
    /// @return activeFrom First second it may sign for, unix seconds
    /// @return revokedAt First second it may no longer sign for, 0 while it is not revoked
    /// @return x The key's x coordinate
    /// @return y The key's y coordinate
    function getProviderKey(uint32 keyId)
        external
        view
        returns (uint32 memberId, uint64 activeFrom, uint64 revokedAt, bytes32 x, bytes32 y);
}
