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
    uint256 signersBitmap;
}
```

All hashes below use Solidity `abi.encodePacked` over the listed field types.
Numeric fields are encoded as their fixed-width Solidity integer types, not as
decimal strings or variable-length byte arrays.

## Data update fields

| Field | Type | Description |
| --- | --- | --- |
| `sourceId` | `bytes32` | Canonical identifier for the data source. |
| `registryVersion` | `uint32` | Immutable registry snapshot used for public-key lookup. |
| `signaturesRequired` | `uint8` | Minimum number of signers required for this update. |
| `value` | `bytes32` | Application-defined value committed by the oracle nodes. |
| `timestamp` | `uint64` | Gateway-assigned round time in unix **milliseconds**. Off-chain committee selection reads only its 1-second window, `timestamp / 1000`; `maxAge` and registry activation compare `timestamp / 1000` with `block.timestamp`, in seconds. |

`value` is intentionally opaque to the verifier. Consumers that need prices,
round ids, decimals, status flags, or multi-word payloads should define their own
canonical encoding and hash it into this `bytes32` value.

## Signer bitmap

`signersBitmap` identifies the signers whose keys were included in the aggregate
signature.

- Key slots are zero-based.
- Bitmap positions are zero-based.
- Key slot `i` maps to bit `i`.
- At most 256 slots can exist in a registry snapshot, so the bitmap fits
  in one `uint256`.
- Bits `0..63` are node slots. Bits `64..255` are provider slots: provider slot
  `p` is bit `64 + p`. Provider slot 0 (bit 64) is reserved for the Molpha
  signer, so registered providers take slots `1..191`.
- Every set bit counts toward `signaturesRequired`, a provider bit as one signer
  like a node bit. A provider round therefore carries `signaturesRequired - 1`
  nodes and the provider; the signed `signaturesRequired` is the same as for a
  committee round.
- At most one provider bit may be set (`R_BAD_QUORUM`). This is checked before
  the threshold: a bitmap with two provider bits is `R_BAD_QUORUM` whatever
  `signaturesRequired` is.
- A bit on a hole (a removed key's empty slot) or past the last slot is invalid
  (`R_BAD_QUORUM`), even if the aggregate signature would otherwise verify. Any
  other set of at least `signaturesRequired` live slots is valid: the verifier
  does not check which nodes the round was assigned to, nor which provider a
  source names. A consumer that needs one provider checks it with
  `MolphaLib.verifyProvenance(verifier, att, maxAge, providerId)`, which returns
  `L_PROVIDER_ABSENT` (`0xF4`) when the provider bit is missing or names a key
  registered under another id at the attestation's registry version.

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
hole and no other node moves, and a later node takes the lowest hole. A slot is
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
  keccak256("MOLPHA_MESSAGE_V1") ||
  value ||                        // bytes32
  sourceId ||                     // bytes32
  registryVersion ||              // uint32
  signaturesRequired ||           // uint8
  timestamp ||           // uint64, unix milliseconds
  signersBitmap                   // uint256
)
```

The preimage is 141 bytes.

The `signersBitmap` is part of the signed message. Changing the signer coalition
after signing changes the digest and must invalidate the signature.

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
the signer indices present in `signersBitmap`, provider bits included, processed
in ascending slot order.

## Registration proof of possession

Node registration uses the same Schnorr proof shape without a bitmap:

```solidity
struct SchnorrProof {
    bytes32 signature;
    address commitment;
}
```

The proof signs:

```text
popMessage = keccak256(
  keccak256("MOLPHA_VERIFIER_V1") ||
  verifierAddress ||
  compressedPubKey
)
```

`compressedPubKey` is the compressed secp256k1 public key submitted to
`addNode(...)`. Binding the proof to `verifierAddress` prevents replaying a proof
of possession from one verifier deployment into another.

Provider registration (`addProvider(slot, compressedPubKey, pop, id)`) signs the
same construction over its own domain, so a node's proof never registers a
provider and a provider's never registers a node:

```text
providerPopMessage = keccak256(
  keccak256("MOLPHA_PROVIDER_POP_V1") ||
  verifierAddress ||
  compressedPubKey
)
```

## Verification outcomes

`verify(...)` returns `true` only when the aggregate Schnorr signature is valid
for the selected signer coalition and the exact signed message.

All other outcomes return `false`, including:

- Unknown `registryVersion`
- Empty registry snapshot
- `signaturesRequired == 0`
- Empty `signersBitmap`
- More than one set bit in `64..255` (two provider bits)
- Fewer set bits than `signaturesRequired`
- A set bit on a hole or past the last slot
- Zero signature or zero commitment
- Signature scalar outside the secp256k1 scalar field
- Aggregate public key at infinity
- Incorrect Schnorr signature for the signed message

## Consumer responsibilities

The message format authenticates that enough selected Molpha nodes signed the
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

The rename and the wrapper are container-level only. Field order, the message preimage, the
and the proof-of-possession digest are all unchanged, so signatures produced by the
Cairo, Rust, and node signers keep verifying without modification. Both members are static structs,
so `Attestation` encodes inline in the calldata head — byte-identical to passing the two members as
separate parameters.
