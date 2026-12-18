# molpha-evm-verifier

[![CI](https://github.com/Molpha/molpha-evm-verifier/actions/workflows/ci.yml/badge.svg)](https://github.com/Molpha/molpha-evm-verifier/actions/workflows/ci.yml)

EVM contracts for Molpha's oracle-node registry and aggregate Schnorr signature verification on secp256k1.

This repository contains the on-chain verification layer only. It does not aggregate signatures, publish feed values, store consumed updates, or decide whether a feed is authorized for a consuming application. Integrators call `Verifier.verify(...)` with an optional `maxAge` for on-chain freshness, and apply their own application-level checks around the returned result.

## Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Contracts](#contracts)
- [Verification model](#verification-model)
- [Public API](#public-api)
- [Development](#development)
- [Deployment](#deployment)
- [Node registration](#node-registration)
- [Integration checklist](#integration-checklist)
- [Security](#security)
- [License](#license)

## Overview

`Verifier` combines a versioned oracle-node registry with aggregate Schnorr verification over any quorum of registered nodes:

- One 256-bit signer bitmap: up to 64 oracle nodes (bits 0..63) and up to 191 provider signers (bit `64 + p` is provider slot `p`, slots 1..191; slot 0 is reserved for the Molpha signer).
- A provider signer is a data provider's own key co-signing the same aggregate. Its bit counts toward `signaturesRequired` like a node bit, so a provider round is `signaturesRequired - 1` nodes plus the provider, and an attestation may carry at most one provider bit. `MolphaLib.verifyProvenance` / `requireProvenance` check that the bit belongs to the provider a consumer expects, by its stable id.
- Node registration requires a Schnorr proof-of-possession over the node's compressed secp256k1 public key; provider registration (`addProvider(slot, key, pop, id)`) uses the same proof over its own domain, `MOLPHA_PROVIDER_POP_V1`.
- Every node change creates an immutable SSTORE2-backed snapshot of the node keys. Provider keys are kept apart, one record per provider slot naming the versions its key signs for, so a provider change does not copy the node keys and a node change does not copy the provider keys.
- Historical registry versions remain verifiable after later node additions or removals.
- A node keeps its key slot (its signer bit) for as long as it is registered: removing a node leaves a hole instead of moving another node into it.
- Committee selection is not part of verification. Gateways and nodes pick which nodes run a round (load balancing); any `signaturesRequired` registered nodes may sign.
- Aggregate Schnorr signatures are verified against the plain-sum public key of the submitted signer coalition.

The contract is intentionally narrow. It answers one question: "Did enough registered Molpha nodes sign this exact data update under the stated registry version?" Everything after that is up to the caller.

## Architecture

### Registry snapshots

The registry stores public keys as ABI-encoded `LibSecp256k1.Point[]` blobs written with Solady's `SSTORE2`.

- Registry version `0` is created in the constructor and contains no active nodes.
- Node keys use zero-based key slots: slot `i` maps to signer bitmap bit `i`. A removed node leaves a hole (the zero point `(0, 0)`, which is no key); trailing holes are trimmed, so the last slot is always a live node.
- Each published version carries an `activatesAt` timestamp and a chained `registryRoot`.
- Retired versions remain verifiable for `PREVIOUS_GRACE` (60 seconds) after the successor version activates.
- `addNode` puts the key in the lowest hole, or appends it when there is none, writes a new blob, publishes a new registry version, and chains a new `registryRoot`. `LogNodeAdded` reports the slot.
- `removeNode` zeroes the key's slot, trims trailing holes, writes a new blob, publishes a new registry version, and chains a new `registryRoot`.
- No node moves when another is removed. A slot is only reused by a node added later, and a version is immutable, so a bit means the same node for as long as a version verifies.
- The slot count (`getTotalNodes()`) includes holes and covers nodes only; the 64-slot cap is on slots, so a full table accepts a node only if it has a hole.

### Provider records

Provider keys are not in the node blob. Each provider slot `p` (bit `64 + p`) has a record:

- `providerHeads[p]` is one packed word: the SSTORE2 pointer to the key's `x ‖ y` (bits 0..159), the provider id (160..191), the version it was added at (`fromVersion`, 192..223) and the version it was removed at (`toVersion`, 224..255, 0 while it is live). A record covers version `v` when `fromVersion ≤ v` and (`toVersion == 0` or `v < toVersion`).
- `providerHistory[p]` holds the slot's earlier records, oldest first. `addProvider` on a slot whose key was removed pushes the closed head there.
- `addProvider(slot, key, pop, id)` takes an empty slot, writes the key once, and publishes a version that reuses the previous version's node blob and node count. `removeProvider(slot)` closes the head at the new version; the key and its id stay readable for the versions it covered.
- `verify` reads the provider bit's record covering the attestation's version: the head, else the history walked back newest first. A provider bit that no record covers is `R_BAD_QUORUM`. Node bits are read from the version's blob as before.

A provider transition chains the registry root over its own preimage:
`keccak256("MOLPHA_PROVIDER_TRANSITION_V1" ‖ prevRoot ‖ u32 version ‖ u8 op ‖ u8 slot ‖ u32 id ‖ x ‖ y ‖ u40 activatesAt)`
(`op` 1 = add, 2 = remove). Node transitions keep the registry-v2 preimage
(`"MOLPHA_REGISTRY_TRANSITION_V2"`, prevRoot, version, blob commitment, u16 node count, u40 activatesAt). The provider
preimage is provisional until the registry-sync spec defines the provider term.

### Committee selection

Verification does not look at the committee. Off-chain, the gateway and nodes still derive a committee per round (`MOLPHA_SELECTION_V1`, `docs/message-format.md`) to spread load, and the Solana program uses it for slashing and activity tracking. This contract has no slashing or activity tracking, so it carries none of that code.

### Signature verification

Molpha uses Schnorr signatures over secp256k1. `LibSchnorr` verifies signatures through the EVM `ecrecover` precompile using the same verification identity used by Scribe-style Schnorr implementations.

For aggregate verification, the verifier:

1. Loads the registry snapshot requested by `attestation.payload.registryVersion`.
2. Checks that the submitted bitmap contains at least `signaturesRequired` signers.
3. Sums the public keys of every set bit in the submitted signer bitmap. A set bit past the last slot or on a hole reads as the zero point and is rejected with `R_BAD_QUORUM`; this is the bitmap's only bound check.
4. Verifies the aggregate Schnorr signature against the signed message digest.

`verify` is non-reverting: predicate failures and invalid signatures return `(false, code)` using the shared result codes in `VerifyCodes`. See `docs/registry-v2.md` for the full registry-v2 semantics.

### `verify` gas metrics

Measured with `FOUNDRY_PROFILE=gas forge test -vv --match-contract VerifierGasTest` (Foundry 1.7.1) using the repository Foundry
settings: Solidity `0.8.31`, Cancun EVM, IR compilation, optimizer enabled with one million runs.

The table below isolates the number of submitted aggregate signers. `Total` includes the
measured execution gas, calldata gas, and the `21,000` base transaction gas.

| Active nodes | Signers | Execution | Calldata | Total |
| ---: | ---: | ---: | ---: | ---: |
| 8 | 5 | 13,478 | 2,344 | 36,822 |
| 64 | 1 | 8,407 | 2,344 | 31,751 |
| 64 | 5 | 14,260 | 2,344 | 37,604 |
| 64 | 9 | 18,277 | 2,344 | 41,621 |
| 64 | 18 | 26,830 | 2,368 | 50,198 |
| 64 | 32 | 39,923 | 2,380 | 63,303 |
| 64 | 64 | 69,340 | 2,428 | 92,768 |

These are warm-state figures: the benchmark calls `verify` twice and reports the second call. A first-in-block
transaction additionally pays a cold-access surcharge of roughly `2,000`–`3,100` gas — one cold `SLOAD` for the
registry entry and one cold account access for the key blob. Calldata varies by a few dozen gas with the zero
bytes of each random signature.

Node-only rounds pay about 144 gas for the provider check. A provider round reads the slot's record and its key
pointer on top of the node keys (`test/gas/Verifier.Provider.gas.t.sol`, 12 nodes, provider id 7, execution gas):

| Round | Cold | Warm |
| --- | ---: | ---: |
| 5 nodes (reference) | 14,367 | 12,382 |
| 4 nodes + provider | 16,860 | 12,876 |
| 4 nodes + provider, a version 1 history entry back | 23,823 | — |
| 4 nodes + provider, a version 2 history entries back | 26,222 | — |
| `providerIdAt` | 5,696 | 1,712 |
| `verifyProvenance` via a consumer | 21,026 | 17,043 |

A round at the version of an older key in a reused slot walks the slot's history back, one cold slot read and
one cold key read per entry. Registry changes no longer depend on the provider's slot:

| Operation | No provider | Provider slot 1 | Provider slot 191 |
| --- | ---: | ---: | ---: |
| `addProvider` | — | 185,852 | 185,931 |
| `removeProvider` | — | 74,685 | 74,685 |
| `addNode` (12th node) | 296,247 | 296,247 | 296,247 |
| `removeNode` (slot 4) | 268,848 | 268,848 | 268,848 |

## Contracts

| Path | Purpose |
| --- | --- |
| `src/Verifier.sol` | Node registry, registry snapshots, and aggregate signature verification |
| `src/interfaces/IVerifier.sol` | Public structs, events, errors, and verifier API |
| `src/libs/LibSchnorr.sol` | secp256k1 Schnorr verification using `ecrecover` |
| `src/libs/LibSecp256k1.sol` | secp256k1 point arithmetic, compression, decompression, and key utilities |
| `src/libs/NodeGroupBitmapLib.sol` | Deterministic unbiased signer-group bitmap derivation |
| `src/libs/PubkeyBlobLib.sol` | Helpers for SSTORE2-encoded public-key registry blobs |
| `src/libs/VerifierLib.sol` | Packed registry entries and aggregate key math |
| `src/libs/VerifyCodes.sol` | Shared `verify` result codes |
| `src/libs/KeysCommitmentLib.sol` | Canonical ordered-coordinate commitment used in registry roots |
| `script/Deploy.s.sol` | Deterministic CREATE2 deployment script |
| `script/AddNode.s.sol` | Single-node and batch node-registration script |
| `script/libs/DeployConstants.sol` | Shared deployment salt and protocol admin |
| `script/libs/PopSignLib.sol` | Admin-script helper for registration proof-of-possession signatures |

## Verification model

Consumers pass the data update and the aggregate Schnorr signature:

```solidity
struct AttestationPayload {
    bytes32 value;
    bytes32 sourceId;
    uint32 registryVersion;
    uint8 signaturesRequired;
    uint64 timestamp; // unix milliseconds
}

struct SchnorrSignature {
    bytes32 signature;
    address commitment;
    uint256 signersBitmap;
}
```

The signed message is:

```text
keccak256(
  keccak256("MOLPHA_MESSAGE_V1") ||
  value ||
  sourceId ||
  registryVersion ||
  signaturesRequired ||
  timestamp ||
  signersBitmap
)
```

Node proof-of-possession uses:

```solidity
struct SchnorrProof {
    bytes32 signature;
    address commitment;
}
```

The proof signs:

```text
keccak256(
  keccak256("MOLPHA_VERIFIER_V1") ||
  verifierAddress ||
  compressedPubKey
)
```

All concatenations above use Solidity `abi.encodePacked` with the field types shown in `IVerifier`.

## Public API

### Admin functions

| Function | Description |
| --- | --- |
| `addNode(bytes compressedPubKey, SchnorrProof pop)` | Registers a node after validating its compressed public key and proof-of-possession |
| `removeNode(address node, uint256 index)` | Removes the node in slot `index` after checking the `(node, index)` witness, leaves the slot a hole, and writes a new registry snapshot |

Admin functions revert unless `msg.sender == owner()`.

### Verification function

| Function | Description |
| --- | --- |
| `verify(Attestation attestation, uint64 maxAge)` | Returns `(true, VerifyCodes.R_OK)` when the aggregate Schnorr signature is valid. Pass `maxAge > 0` to also require `timestamp / 1000` (the timestamp is unix milliseconds) within that many seconds of `block.timestamp`; `maxAge = 0` skips freshness. Other outcomes return `(false, code)` without reverting. |

`verify` is `view`. A successful call does not persist state and does not prevent replay by itself.

### Read functions

| Function | Description |
| --- | --- |
| `getRegistryVersion()` | Latest registry version |
| `getRegistryPointer()` | SSTORE2 pointer for the latest registry snapshot |
| `getRegistryPointer(uint256 registryVersion)` | SSTORE2 pointer for a historical registry snapshot |
| `getRegistryRoot()` / `getRegistryRoot(uint256)` | Chained registry root for the current or historical version |
| `activatesAt(uint256 registryVersion)` | Unix timestamp when a version became live |
| `retiredAt(uint256 registryVersion)` | Unix timestamp when a version was superseded |
| `isLatestVersion(uint256 registryVersion)` | Whether a version is the current registry head |
| `isNode(address node)` | Whether a node is currently active (not retired) |
| `getTotalNodes()` | Number of key slots in the latest registry, holes included |
| `nodeStatus(address)` | Eligibility status: `0` never, `1` active, `2` retired |

Solidity also exposes public getters for `owner` and `nodeStatus`. Registry snapshots are stored in
a private mapping and read through `getRegistryPointer`.

## Development

### Requirements

- [Foundry](https://getfoundry.sh/)
- Git with submodule support

### Setup

```bash
git clone --recurse-submodules https://github.com/Molpha/molpha-evm-verifier.git
cd molpha-evm-verifier

forge build
forge test
```

If the repository was cloned without submodules:

```bash
git submodule update --init --recursive
```

The project uses Solidity `0.8.31`, the Cancun EVM target, IR compilation, and one million optimizer runs.

### Common commands

```bash
forge fmt
forge fmt --check
forge build --sizes
forge test -vvv
forge test --fuzz-runs 10000
FOUNDRY_PROFILE=coverage forge coverage --ir-minimum --report summary
forge lint
```

Gas probes live under `test/gas/` and are excluded from the default profile:

```bash
FOUNDRY_PROFILE=gas forge test -vv
```

The coverage profile excludes two full-table boundary tests (64 nodes, one with a provider in slot 191) that remain covered by
the normal test suite but exceed Foundry's instrumentation gas ceiling under
`forge coverage`.

### Test layout

| Path | Purpose |
| --- | --- |
| `test/unit/` | Registry, admin, verification, bitmap, pubkey-blob, and Schnorr unit tests |
| `test/integration/` | External fixture compatibility tests |
| `test/gas/` | Gas probes for the verifier and registry |
| `test/shared/VerifierTestBase.sol` | Shared signing and registry helpers |
| `test/libs/LibSchnorrTestSign.sol` | Test-only Schnorr signing helper |
| `test/fixtures/fixture.json` | Fixture data used by integration tests |

CI runs formatting, build, normal tests, fuzz tests, and Forge lint.

## Deployment

`script/Deploy.s.sol` deploys `Verifier` with CREATE2. Foundry routes `new Verifier{salt: ...}` through Arachnid's deterministic deployment proxy at:

```text
0x4e59b44847b379578588920cA78FbF26c0B4956C
```

The predicted address depends on:

- CREATE2 factory: `0x4e59b44847b379578588920cA78FbF26c0B4956C`
- Salt: `keccak256("MOLPHA_VERIFIER_CHIVCHYN")`
- Constructor args: `initialProtocolAdmin` (the pinned `PROTOCOL_ADMIN`)
- Compiler, optimizer, EVM version, and init code

Override the salt with `DEPLOY_SALT` when you intentionally want a different address.

### Dry run

```bash
export PRIVATE_KEY=<protocol-admin-private-key>

forge script script/Deploy.s.sol:Deploy \
  --rpc-url <rpc-url>
```

### Broadcast

```bash
export PRIVATE_KEY=<protocol-admin-private-key>

forge script script/Deploy.s.sol:Deploy \
  --rpc-url <rpc-url> \
  --broadcast
```

The deployment script is idempotent. If bytecode already exists at the predicted address, it skips deployment and writes the existing address to the output file.

Deployment outputs are written to:

```text
deployments/<network>/addresses.json
```

Those local deployment outputs are intentionally ignored by git.

The script maps common chain IDs to readable folder names, including `ethereum`, `sepolia`, `anvil`, `avalanche-fuji`, `avalanche`, `arbitrum-sepolia`, `arbitrum-one`, `bsc-testnet`, `bsc`, `xdc-apothem`, `base-sepolia`, `base`, `polygon`, and `polygon-amoy`. Unknown chains use `chain-<id>`.

### Several chains with one Alchemy key

`scripts/multichain.sh` runs the deploy and the node registration on every chain in
`scripts/chains.txt` (or `--chains="eth-sepolia arb-sepolia"`), building each RPC URL from
`ALCHEMY_API_KEY`. To change the chains, edit the list; a chain that is not in the script's
`chain_info` table needs one line there (its Alchemy network name and chain ID).

```bash
export ALCHEMY_API_KEY=<key>
export PRIVATE_KEY=<deployer-or-owner-key>

scripts/multichain.sh status                      # read-only, every chain
scripts/multichain.sh deploy                      # VERIFY=1 with ETHERSCAN_API_KEY also verifies sources
scripts/multichain.sh add-nodes /path/to/nodes.json
```

- Before sending anything it checks every chain: the RPC reports the expected chain ID and the
  CREATE2 factory is there. One failed check stops the run before any transaction.
- `deploy` skips a chain that already has the verifier. `add-nodes` needs the owner's key and adds
  the file's nodes, in order, only to an empty registry, so every chain ends at the same registry
  version with the same slots. A registry that already holds them all is skipped; any other state
  stops the run. Keep the nodes file outside the repository.
- It asks for confirmation before sending (`YES=1` skips it) and prints no key or keyed URL.
- `anvil` in the chain list uses `ANVIL_RPC_URL` (default `http://127.0.0.1:8545`) instead of Alchemy.

## Node registration

Only the current `owner()` can add or remove nodes.

### Single node from a private key

`script/AddNode.s.sol` can derive the compressed public key and proof-of-possession from a node private key:

```bash
export PRIVATE_KEY=<protocol-admin-private-key>
export VERIFIER=<verifier-address>
export NODE_PRIVATE_KEY=<node-private-key>

forge script script/AddNode.s.sol:AddNode \
  --rpc-url <rpc-url> \
  --broadcast
```

Example:

```bash
forge script script/AddNode.s.sol:AddNode \
  --rpc-url https://avax-fuji.g.alchemy.com/v2/YOUR_API_KEY \
  --broadcast
```

### Single node from precomputed proof data

For production operations, prefer generating the node proof off-host and passing only public registration data to the admin script:

```bash
export PRIVATE_KEY=<protocol-admin-private-key>
export VERIFIER=<verifier-address>
export COMPRESSED_PUBKEY=0x02...
export POP_SIGNATURE=0x...
export POP_COMMITMENT=0x...

forge script script/AddNode.s.sol:AddNode \
  --rpc-url <rpc-url> \
  --broadcast
```

### Batch registration

Batch files support either a top-level `privateKeys` array:

```json
{
  "privateKeys": [
    "0x...",
    "0x..."
  ]
}
```

or a `nodes` array that can mix private-key entries with precomputed proof entries:

```json
{
  "nodes": [
    {
      "privateKey": "0x..."
    },
    {
      "compressedPubKey": "0x02...",
      "popSignature": "0x...",
      "popCommitment": "0x..."
    }
  ]
}
```

Run:

```bash
export PRIVATE_KEY=<protocol-admin-private-key>
export VERIFIER=<verifier-address>
export NODES_FILE=path/to/nodes.json

forge script script/AddNode.s.sol:AddNode \
  --rpc-url <rpc-url> \
  --broadcast
```

Example JSON files live under `script/examples/`.

Never commit `.env`, local node lists, private keys, or RPC credentials.

## Integration checklist

**Use the SDK.** `src/consumer/MolphaLib.sol` is this checklist as code. Import it, set a `Policy`,
choose a replay guard:

```solidity
using MolphaLib for IVerifier;
using MolphaLib for MolphaLib.Latest;

IVerifier immutable VERIFIER = IVerifier(MolphaAddresses.VERIFIER);
MolphaLib.Policy internal policy;   // sourceId, minSignatures, maxAge — set in the constructor
MolphaLib.Latest internal latest;

function settle(IVerifier.Attestation calldata att) external {
    VERIFIER.requireValid(att, policy);   // source, threshold floor, freshness, signature
    latest.acceptNewer(att.payload);      // replay
    _apply(MolphaLib.asInt256(att.payload.value));
}
```

See [`examples/`](examples) for three complete consumers and [`docs/consumer-sdk.md`](docs/consumer-sdk.md)
for the full guide. What the library does and does not decide for you:

- **`Policy.minSignatures` is mandatory and is your own floor.** `sourceId` commits the source
  configuration, *not* the threshold — `signaturesRequired` is chosen by whoever requested the
  attestation. Today there is no protocol minimum in the verifier beyond rejecting zero, so your
  floor is the only floor.
- **`verify` is `view`, so attestations replay forever.** Any state-mutating consumer needs
  `MolphaLib.Latest` (monotonic, one SSTORE — the default) or `MolphaLib.Consumed` (exact-once,
  unbounded growth, for out-of-order acceptance).
- **`maxAge = 0` is not a neutral default.** It disables the only absolute-freshness check;
  `acceptNewer` enforces monotonicity, not recency, so your first accepted update may be
  arbitrarily old.
- **`value` is an opaque `bytes32`.** Kind A is one ABI word — decode with `asUint256`/`asInt256`/
  `asBool`/`asAddress`, which reject non-canonical encodings. Kind B is `keccak256(encodedFields)`
  and you pass the unsigned preimage alongside; `MolphaLib` binds the hash, you own the tuple.

Integrating against the raw `IVerifier` instead? Then all of the above is yours to write, plus:

- Pass the registry version used during off-chain signing, and respect version lifetimes:
  `timestamp / 1000` must be at or after `activatesAt` (seconds), and non-latest versions expire
  `PREVIOUS_GRACE` seconds after the successor activates.
- A node keeps its slot for as long as it is registered; a removed node leaves a hole, and a later node may take it. Treat a slot as version-specific.
- Build signer bitmaps with zero-based bit positions: bit `i` is key slot `i`. Any quorum of live slots verifies.
- Handle `false` returns and inspect `code` (`VerifyCodes`) rather than treating all failures alike.
- Pin deployments, registry versions, and expected chain IDs in production configuration.

## Installing

| Channel | Install | Import root |
| --- | --- | --- |
| Foundry | `forge install molpha/evm-verifier` plus the remapping `@molpha/evm-verifier/=lib/evm-verifier/src/` | `@molpha/evm-verifier/…` |
| npm | `npm i @molpha/evm-verifier` (published with `src/` contents at the package root) | `@molpha/evm-verifier/…` |

Both channels resolve the same string:

```solidity
import {IVerifier} from "@molpha/evm-verifier/interfaces/IVerifier.sol";
import {MolphaLib} from "@molpha/evm-verifier/consumer/MolphaLib.sol";
```

Everything on the consumer surface — `interfaces/IVerifier.sol`, `consumer/MolphaLib.sol`,
`consumer/MolphaAddresses.sol`, `libs/VerifyCodes.sol`, `test-utils/MockVerifier.sol` — compiles on
`>=0.8.4 <0.9.0` with zero external dependencies, and CI proves it by building that closure with
solc 0.8.4. `test-utils/MolphaTestSigner.sol` is the exception: it deploys the real `Verifier`, so it
is pinned to `^0.8.31` and depends on solady. It is intended for Foundry.

> Pin `MolphaAddresses.VERIFIER` or read `deployments.json` for per-chain overrides (e.g. chains
> without Arachnid's CREATE2 proxy).

## Security

Please read [SECURITY.md](SECURITY.md) before reporting a vulnerability. Do not disclose security issues in public GitHub issues.

This repository is a smart-contract verification component. Public release does not imply that every deployment, feed, signer, or consumer integration is safe. Integrators should review the contracts, deployment configuration, node operations, and consumer-side replay/freshness logic before using the verifier in production.

## License

The core contracts and interfaces are licensed under the [Apache License 2.0](LICENSE). Individual files, including deployment scripts and libraries, may declare different terms in their SPDX headers.
