// SPDX-License-Identifier: Apache-2.0
pragma solidity >=0.8.4 <0.9.0;

/// @title IVerifier
/// @notice Interface for the Verifier
interface IVerifier {
    error InvalidPoP();
    error InvalidPublicKey();
    error InvalidRegistryVersion();
    error MaxNodesReached();
    error NodeNotEligible();
    error IndexWitnessMismatch();
    error ZeroAddress();
    error ZeroAdmin();
    /// @dev Provider slot outside `1..191`; slot 0 is reserved for the Molpha signer.
    error InvalidProviderSlot();
    /// @dev The provider slot already holds a key.
    error ProviderSlotTaken();
    /// @dev The provider slot holds no key.
    error ProviderNotFound();
    /// @dev The key is, or ever was, a node or a provider.
    error ProviderNotEligible();
    /// @dev The provider id was used before. Ids are never reused.
    error ProviderIdTaken();

    /// @notice Generic Schnorr proof data used for PoP and aggregate verification inputs.
    /// @param signature Schnorr scalar `s`
    /// @param commitment Ethereum address of commitment point `R`
    struct SchnorrProof {
        bytes32 signature;
        address commitment;
    }

    /// @notice Schnorr signature data struct containing aggregated signature information
    /// @dev `signersBitmap` uses 0-based bit positions: bit i set iff the key in slot i signed.
    ///      Bits 0..63 are the node slots and bits 64..255 the provider slots (provider slot p is
    ///      bit 64 + p). A removed key leaves a hole, and every other key keeps its slot; a set bit
    ///      on a hole or past the last slot is rejected (`R_BAD_QUORUM`), and so is more than one
    ///      set provider bit. A provider bit counts toward `signaturesRequired` like a node bit and
    ///      adds its key to the aggregate.
    /// @param signature The aggregated Schnorr signature
    /// @param commitment The commitment point used in the signature
    /// @param signersBitmap Bitmap of participating signer slots (bit i ↔ 0-based key slot i)
    struct SchnorrSignature {
        bytes32 signature;
        address commitment;
        uint256 signersBitmap;
    }

    /// @notice The signed half of an attestation: everything covered by the aggregate signature.
    /// @dev Field order is load-bearing. It defines the signed preimage built by
    ///      `VerifierLib.constructMessage` and mirrored by the Cairo, Rust, and node signers.
    ///      Never reorder, insert, or widen a field without a coordinated cross-VM release.
    /// @param value Opaque 32-byte result. Either one ABI-encoded word (kind A) or
    ///        `keccak256(abi.encode(fields...))` (kind B). The verifier never learns which.
    /// @param sourceId Canonical data source identifier
    /// @param registryVersion The registry version
    /// @param signaturesRequired The number of signatures required
    /// @param timestamp Gateway-assigned round time in unix MILLISECONDS. `maxAge` and registry
    ///        activation are in seconds, so compare against `block.timestamp` using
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

    /// @notice Emitted when a new node is added to the set
    /// @param node The address of the new node
    /// @param index The 0-based key slot assigned to the new node: the lowest hole, else the next slot
    /// @param rawKeysPointer The storage pointer to the updated raw keys array
    event LogNodeAdded(address indexed node, uint256 index, address rawKeysPointer);

    /// @notice Emitted when a node is removed from the set
    /// @param node The address of the removed node
    /// @param oldIndex The key slot of the removed node, now a hole (or trimmed if it was last)
    /// @param rawKeysPointer The storage pointer to the updated raw keys array
    event LogNodeRemoved(address indexed node, uint256 oldIndex, address rawKeysPointer);

    /// @notice Emitted when a provider signer is added
    /// @param key The Ethereum address of the provider key
    /// @param id The stable provider id
    /// @param slot The provider slot; the key signs at bit `64 + slot`
    /// @param keyPointer The SSTORE2 pointer to the provider's key (`x ‖ y`, 64 bytes)
    event LogProviderAdded(address indexed key, uint32 indexed id, uint256 slot, address keyPointer);

    /// @notice Emitted when a provider signer is removed
    /// @param key The Ethereum address of the removed provider key
    /// @param id The provider id the key held
    /// @param slot The provider slot, now empty from the new version on
    /// @param keyPointer The SSTORE2 pointer to the removed key, which older versions still read
    event LogProviderRemoved(address indexed key, uint32 indexed id, uint256 slot, address keyPointer);

    /// @notice Emitted after every registry mutation from the common transition tail
    /// @dev `op`: 1 node added, 2 node removed, 3 provider added, 4 provider removed.
    event RegistryAdvanced(uint256 indexed newVersion, bytes32 newRoot, uint8 op);

    /// @notice Add a new node to the verifier
    /// @dev Nodes take the lowest hole in slots 0..63, else the slot after the last node. When all
    ///      64 node slots are live this reverts `MaxNodesReached`. Provider keys live apart, so they
    ///      neither block a node slot nor add to the blob a node change rewrites.
    /// @param compressedPubKey Compressed public key of the node
    /// @param pop Schnorr proof-of-possession by the same key over the registration domain message
    function addNode(bytes memory compressedPubKey, SchnorrProof calldata pop) external;

    /// @notice Add a provider signer at bit `64 + slot`
    /// @dev Owner only. Publishes a new registry version that keeps the node blob; the key signs
    ///      for that version and every later one until it is removed. The slot must be empty. The
    ///      key may not be, or ever have been, a node or a provider, and `id` may not have been used
    ///      before. The proof of possession is
    ///      the node construction over the provider domain:
    ///      `keccak256(keccak256("MOLPHA_PROVIDER_POP_V1") ‖ address(this) ‖ compressedPubKey)`.
    /// @param slot Provider slot `1..191`; slot 0 is reserved for the Molpha signer
    /// @param compressedPubKey Compressed public key of the provider
    /// @param pop Schnorr proof-of-possession by the same key over the provider domain message
    /// @param id Stable provider id, never reused. It is the id the Solana registry assigned, so a
    ///        consumer names the same provider on every chain.
    function addProvider(uint256 slot, bytes memory compressedPubKey, SchnorrProof calldata pop, uint32 id) external;

    /// @notice Remove the provider signer in `slot`
    /// @dev Owner only. Publishes a new registry version that keeps the node blob; from it on the
    ///      slot is empty and may take a new key and id. Older versions still resolve the slot to
    ///      the removed key, and `providerIdOfKey` still answers for it.
    /// @param slot Provider slot `1..191`
    function removeProvider(uint256 slot) external;

    /// @notice Remove a node from the verifier
    /// @dev The node's slot becomes a hole; no other node moves. Trailing holes are trimmed.
    /// @param node The address of the node to remove
    /// @param index 0-based key slot of the node to remove
    function removeNode(address node, uint256 index) external;

    /// @notice Verify an attestation's aggregate Schnorr signature
    /// @dev Total function: never reverts on the verification path. Every rejection is
    ///      `(false, code)`. Consumers that want reverting semantics should use `MolphaLib`.
    ///      Any `signaturesRequired` live signers may sign, a provider counting as one and at most
    ///      one provider per attestation: the verifier does not check which nodes the round was
    ///      assigned to, nor which provider a source names (use `MolphaLib.verifyProvenance`).
    /// @param attestation The signed payload and its aggregate signature
    /// @param maxAge Maximum age in seconds for `attestation.payload.timestamp / 1000` relative
    ///        to `block.timestamp` (freshness is second-resolution; the timestamp itself is unix
    ///        milliseconds). Pass `0` to skip the freshness check.
    /// @return success True when the signature is valid
    /// @return code Result code; see `VerifyCodes`
    function verify(Attestation calldata attestation, uint64 maxAge) external view returns (bool success, uint8 code);

    /// @notice Get the current registry version
    /// @return registryVersion The current registry version
    function getRegistryVersion() external view returns (uint256 registryVersion);

    /// @notice Get the current registry pointer
    /// @return registryPointer The current registry pointer
    function getRegistryPointer() external view returns (address registryPointer);

    /// @notice Get the registry pointer for a specific registry version
    /// @param registryVersion The registry version
    /// @return registryPointer The registry pointer for the specific registry version
    function getRegistryPointer(uint256 registryVersion) external view returns (address registryPointer);

    /// @notice Get the number of node key slots in the current registry version
    /// @dev Holes count, so this can exceed the number of live nodes. Provider slots are not part of
    ///      the node table and never count.
    /// @return totalNodes The slot count
    function getTotalNodes() external view returns (uint256 totalNodes);

    /// @notice Membership status of `node`: `0` never, `1` active, `2` retired
    function nodeStatus(address node) external view returns (uint8);

    /// @notice Whether `node` is currently registered in the live registry version
    function isNode(address node) external view returns (bool);

    /// @notice Membership status of the provider key `key`: `0` never, `1` active, `2` retired
    function providerStatus(address key) external view returns (uint8);

    /// @notice The provider id a key was registered under, kept after removal
    /// @dev Keys are unique across nodes and providers, so a key names at most one id. Old
    ///      registry versions keep the key in their table, hence the mapping outlives the provider.
    /// @param key The Ethereum address of a provider key
    /// @return known False when `key` was never registered as a provider
    /// @return id The provider id; meaningful only when `known`
    function providerIdOfKey(address key) external view returns (bool known, uint32 id);

    /// @notice The provider id of the key that held provider slot `slot` in `registryVersion`
    /// @dev Reads the slot's record for that version, so a reused slot names the holder of that version.
    ///      Reverts `InvalidRegistryVersion` for an unknown version and `InvalidProviderSlot` for a
    ///      slot past 191. An empty slot (slot 0 included while it is unassigned) is `known == false`.
    /// @return known False when the slot held no key in that version
    /// @return id The provider id; meaningful only when `known`
    function providerIdAt(uint256 registryVersion, uint256 slot) external view returns (bool known, uint32 id);

    /// @notice Get the chained registry root for the current version
    /// @return root The registry root
    function getRegistryRoot() external view returns (bytes32 root);

    /// @notice Get the chained registry root for a specific registry version
    /// @param registryVersion The registry version
    /// @return root The registry root
    function getRegistryRoot(uint256 registryVersion) external view returns (bytes32 root);

    /// @notice Activation timestamp for a registry version (`block.timestamp` at publish)
    /// @param registryVersion The registry version
    /// @return ts Unix seconds when the version became live
    function activatesAt(uint256 registryVersion) external view returns (uint256 ts);

    /// @notice Retirement timestamp for a registry version (`activatesAt` of the successor)
    /// @param registryVersion The registry version
    /// @return ts Unix seconds when the version was superseded
    function retiredAt(uint256 registryVersion) external view returns (uint256 ts);

    /// @notice Whether `registryVersion` is the current head of the version chain
    /// @param registryVersion The registry version
    /// @return latest True when this version is the live registry head
    function isLatestVersion(uint256 registryVersion) external view returns (bool latest);
}
