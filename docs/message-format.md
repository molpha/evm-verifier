# Message Format

This document defines the Molpha verifier payloads that are signed off chain and
checked by `Verifier.verify(...)` on chain.

The verifier accepts one data update and one aggregate Schnorr signature:

```solidity
struct AttestationPayload {
    bytes32 value;
    bytes32 sourceId;
    uint32 registryVersion;
    uint8 signaturesRequired;
    uint64 timestamp; // unix MILLISECONDS, assigned by the gateway
}

struct SchnorrSignature {
    bytes32 signature;
    address commitment;
    uint64 nodeBitmap;
    uint32 providerKeyId;
}
```

All hashes below use Solidity `abi.encodePacked` over the listed field types.
Numeric fields are encoded as their fixed-width Solidity integer types, not as
decimal strings or variable-length byte arrays.

## Data update fields

| Field | Type | Description |
| --- | --- | --- |
| `sourceId` | `bytes32` | Canonical identifier for the data source. |
| `registryVersion` | `uint32` | Registry version whose node keys the signature is checked with. |
| `signaturesRequired` | `uint8` | Number of signers the round needs, provider included. Not below the registry version's own minimum. |
| `value` | `bytes32` | Application-defined value committed by the oracle nodes. |
| `timestamp` | `uint64` | Gateway-assigned round time in unix **milliseconds**. Off-chain committee selection reads only its 1-second window, `timestamp / 1000`; `maxAge` and registry activation compare `timestamp / 1000` with `block.timestamp`, in seconds. |

`value` is intentionally opaque to the verifier. Consumers that need prices,
round ids, decimals, status flags, or multi-word payloads should define their own
canonical encoding and hash it into this `bytes32` value.

## Signers

`nodeBitmap` names the nodes whose keys are in the aggregate signature: bit `i` is node slot `i` of
`registryVersion`, for the slots 0 to 63. `providerKeyId` names the data provider's key that signed
too, or is 0 when none did.

- The provider counts toward `signaturesRequired` as one signer, like a node. A provider round
  carries `signaturesRequired - 1` nodes and the provider; the signed `signaturesRequired` is the
  same as for a round without one.
- At least one node must sign.
- A bit on an empty slot is `R_BAD_QUORUM`, even if the signature would otherwise verify. Any other
  set of enough live nodes is valid: the verifier does not check which nodes the round was assigned
  to.
- Provider key ids are global and never reused. They are not part of a registry version. A key signs
  for timestamps inside its own active time; an unknown or inactive one is `R_BAD_QUORUM`.
- `verify` does not know which provider a source names. A consumer that needs one checks it with
  `MolphaLib.verifyProvenance(verifier, att, maxAge, providerId)`, which returns `L_PROVIDER_ABSENT`
  (`0xF4`) when no provider signed or another one did.

Example:

```text
node index 0 -> bit 0 -> 0x...0001
node index 1 -> bit 1 -> 0x...0002
node index 7 -> bit 7 -> 0x...0080
```

For nodes `0`, `1`, and `7`, the bitmap is:

```text
0b10000011
0x83
```

A node keeps its slot for as long as it is registered: removing a node leaves a
hole and no other node moves, and a later node may take it. A slot is
still scoped to the registry version, because a hole can be reused by a different
node in a later version, so consumers and signers must not reuse a slot from one
registry version with another.

## Committee selection (off-chain only)

The verifier does **not** derive or check a committee. Which nodes a round is
assigned to is a load-balancing decision made off-chain by the gateway and the
nodes. They derive it from `keccak256(keccak256("MOLPHA_SELECTION_V1") ||
sourceId || registryVersion || timestamp / 1000)` and a group of
`min(signaturesRequired + redundancyBuffer, liveNodeCount)` nodes sampled without
replacement over the **live** nodes, each drawn rank mapped to that node's slot.
The Solana program uses the same derivation to slash unsolicited signers and to
count activity; the redundancy buffer lives there, not on this verifier.

## Signed message

The aggregate Schnorr signature signs this digest:

```text
message = keccak256(
  keccak256("MOLPHA_MESSAGE_V2") ||
  value ||                        // bytes32
  sourceId ||                     // bytes32
  registryVersion ||              // uint32
  signaturesRequired ||           // uint8
  timestamp ||                    // uint64, unix milliseconds
  nodeBitmap ||                   // uint64
  providerKeyId                   // uint32
)
```

The preimage is 121 bytes.

The signers are part of the message. Changing them after signing changes the digest
and invalidates the signature.

The Schnorr challenge inside `LibSchnorr` is:

```text
challenge = keccak256(
  aggregatePubkey.x ||
  uint8(aggregatePubkey.yParity) ||
  message ||
  commitment
) mod secp256k1_order
```

The aggregate public key is the plain elliptic-curve sum of the public keys for
the nodes in `nodeBitmap` and of the provider key, if one is named.

A plain sum is safe only because every key in it has proved possession: otherwise a key could be
chosen to cancel the others. Solana checks that proof when it registers a key, and a mirror takes
keys from Solana's registry only.

## Verification outcomes

`verify(...)` returns `true` only when the aggregate Schnorr signature is valid
for the selected signer coalition and the exact signed message.

All other outcomes return `false` and a code:

| Outcome | Code |
| --- | --- |
| `signaturesRequired == 0`, an empty `nodeBitmap`, or fewer signers than `signaturesRequired` | `R_MALFORMED` (3) |
| A zero commitment, or a signature scalar that is 0 or not below the group order | `R_MALFORMED` (3) |
| With `maxAge > 0`: a timestamp in the future | `R_MALFORMED` (3) |
| With `maxAge > 0`: a timestamp older than that | `R_STALE` (10) |
| A `registryVersion` this mirror does not hold | `R_BAD_REGISTRY_VERSION` (2) |
| A timestamp before the version was published | `R_NOT_YET_ACTIVE` (4) |
| A timestamp more than 600 seconds after its successor was published | `R_VERSION_EXPIRED` (5) |
| `signaturesRequired` below the version's minimum, a bit without a live node, or an unknown or inactive provider key | `R_BAD_QUORUM` (7) |
| Signers whose keys cancel out | `R_BAD_AGGREGATE` (8) |
| Anything else about the signature | `R_BAD_SIGNATURE` (9) |

Codes 1 and 6 are reserved.

## Consumer responsibilities

The message format authenticates that enough Molpha nodes signed the
specified fields. It does not define application semantics for those fields.

Consumers are responsible for:

- Interpreting `sourceId` and `value`
- Enforcing timestamp freshness and monotonicity
- Rejecting stale, replayed, or out-of-order updates
- Choosing acceptable `registryVersion` and `signaturesRequired` values
- Enforcing feed authorization for the consuming application
- Handling decimals, scale, status, and invalid-value sentinels in their own
  payload format

## Attestation container

`AttestationPayload` and `SchnorrSignature` are carried together:

```solidity
struct Attestation {
    AttestationPayload payload;
    SchnorrSignature   signature;
}

function verify(Attestation calldata attestation, uint64 maxAge)
    external view returns (bool success, uint8 code);
```

Both members are static structs,
so `Attestation` encodes inline in the calldata head — byte-identical to passing the two members as
separate parameters.
