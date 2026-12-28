// SPDX-License-Identifier: Apache-2.0
pragma solidity >=0.8.4 <0.9.0;

import {IVerifier} from "./IVerifier.sol";

/// @title IRegistryMirror
/// @notice How the verifier follows Molpha's registry on Solana.
/// @dev Solana is the only place nodes and provider keys change. The verifier holds a copy of two
///      chains of hashes: one root per registry version (the nodes), and one per entry of the provider
///      log (the provider keys). Anyone may advance either with an attestation of its newest value on
///      Solana plus the data that leads there. There is no owner. The encoding and the acceptance
///      rules are `docs/registry-sync.md` in molpha-verifier.
interface IRegistryMirror {
    /// @notice What a mirror fixes at deployment.
    /// @param programId The Molpha program on Solana whose registry this mirrors
    /// @param registrySourceId The source that reads the registry root (`REGISTRY_SOURCE`)
    /// @param providerLogSourceId The source that reads the provider log root (`PROVIDER_LOG_SOURCE`)
    /// @param maxAge Oldest attestation a sync accepts, in seconds. Not zero.
    struct MirrorConfig {
        bytes32 programId;
        bytes32 registrySourceId;
        bytes32 providerLogSourceId;
        uint64 maxAge;
    }

    /// @notice The registry version a mirror starts at.
    /// @param version The version
    /// @param previousRoot The root of the version before it. Zero when that version has none, because
    ///        this is the first one that holds a node: the mirror then uses the anchor value.
    /// @param publishedAt When Solana published it, unix seconds
    /// @param minSignatures Its lowest `signaturesRequired`
    /// @param nodeKeys Its node table: 64 bytes `x || y` per slot from slot 0, zeros for an empty slot.
    ///        Slots past the end are empty.
    struct InitialRegistry {
        uint32 version;
        bytes32 previousRoot;
        uint64 publishedAt;
        uint8 minSignatures;
        bytes nodeKeys;
    }

    // ---- Deployment ----

    /// @dev A zero or repeated source id, or a zero `maxAge`.
    error InvalidConfig();
    /// @dev The node table is not whole keys, or has more than 64.
    error InvalidNodeTable();

    // ---- The attestation of a batch ----

    error EmptyBatch();
    /// @dev The attestation is not over the pinned source.
    error WrongSource();
    /// @dev The attestation's time is ahead of this chain's clock.
    error AttestationFromFuture();
    /// @dev The attestation is older than `maxAge`.
    error AttestationTooOld();
    /// @dev The attestation is not stamped with the batch's last version.
    error WrongVersion();
    /// @dev The batch does not end at the attested root.
    error RootMismatch();
    /// @dev No key of the Molpha signer signed.
    error MolphaSignatureMissing();
    /// @dev Fewer node signers than the floor for this mirror's live nodes, or too few live nodes.
    error BelowSyncFloor();
    /// @dev A node signer does not hold the same key before and after the batch.
    error SignerNotShared();
    /// @dev The ordinary checks of `verify` refused the attestation, with this `VerifyCodes` code.
    error AttestationRejected(uint8 code);

    // ---- Registry preimages ----

    /// @dev Missing or trailing bytes.
    error MalformedPreimage();
    /// @dev The version is not the current one + 1.
    error VersionNotNext();
    error PublishedAtDecreased();
    /// @dev `minSignatures` is below 3.
    error MinSignaturesTooLow();
    error SlotOutOfRange();
    /// @dev The slots are not strictly increasing.
    error WritesNotOrdered();
    error WriteWithoutChange();
    /// @dev No writes and the same `minSignatures`.
    error EmptyVersion();

    // ---- Provider log entries ----

    /// @dev Missing or trailing bytes, or an unknown operation.
    error MalformedEntry();
    /// @dev An added key's id is not the last one + 1.
    error KeyIdNotNext();
    error EmptyProviderKey();
    /// @dev A time is zero, which in a record means "not revoked".
    error EntryWithoutTime();
    /// @dev The key to revoke is unknown or already revoked.
    error KeyNotRevocable();
    /// @dev Key 1 is not the Molpha signer's, or a revocation leaves the Molpha signer without an
    ///      active key.
    error MolphaSignerMissing();

    /// @notice The mirror now holds `registryVersion`. Emitted once per version, also at deployment.
    event RegistryAdvanced(uint256 indexed registryVersion, bytes32 root, uint64 publishedAt);
    /// @notice The provider log now has `entries` entries. Emitted once per batch, and at deployment.
    event ProviderLogAdvanced(uint256 indexed entries, bytes32 root);
    event ProviderKeyAdded(uint32 indexed keyId, uint32 indexed memberId, uint64 activeFrom);
    event ProviderKeyRevoked(uint32 indexed keyId, uint32 indexed memberId, uint64 revokedAt);

    /// @notice Advance the node registry to the version `attestation` is stamped with.
    /// @param attestation A round over `registrySourceId` whose value is that version's root. The Molpha
    ///        signer and enough nodes must have signed it, all with keys this mirror already holds
    ///        and that the batch does not change.
    /// @param preimages One preimage per version, from this mirror's version + 1 on
    function syncNodes(IVerifier.Attestation calldata attestation, bytes[] calldata preimages) external;

    /// @notice Append entries to the provider log.
    /// @param attestation An ordinary round over `providerLogSourceId` whose value is the log root after
    ///        the last entry. The Molpha signer and enough nodes must have signed it, with keys this
    ///        mirror already holds.
    /// @param entries The entries after the last one this mirror has, in order
    function syncProviders(IVerifier.Attestation calldata attestation, bytes[] calldata entries) external;

    function programId() external view returns (bytes32);
    function registrySourceId() external view returns (bytes32);
    function providerLogSourceId() external view returns (bytes32);
    /// @notice Oldest attestation a sync accepts, in seconds. Independent of `verify`'s `maxAge`.
    function syncMaxAge() external view returns (uint64);

    /// @notice The provider log this mirror holds
    /// @return entries How many entries were applied
    /// @return root The log root after the last one
    function getProviderLog() external view returns (uint256 entries, bytes32 root);
}
