# molpha-evm-verifier

[![CI](https://github.com/Molpha/molpha-evm-verifier/actions/workflows/ci.yml/badge.svg)](https://github.com/Molpha/molpha-evm-verifier/actions/workflows/ci.yml)

The EVM contract that verifies Molpha attestations: aggregate Schnorr signatures on secp256k1, checked against a mirror of Molpha's registry on Solana.

This repository contains the on-chain verification layer only. It does not aggregate signatures, publish feed values, store consumed updates, or decide whether a feed is authorized for a consuming application. Integrators call `Verifier.verify(...)` with an optional `maxAge` for on-chain freshness, and apply their own application-level checks around the returned result.

## Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Contracts](#contracts)
- [Verification model](#verification-model)
- [Public API](#public-api)
- [Development](#development)
- [Deployment](#deployment)
- [Keeping a mirror up to date](#keeping-a-mirror-up-to-date)
- [Integration checklist](#integration-checklist)
- [Security](#security)
- [License](#license)

## Overview

`Verifier` answers one question: "Did enough Molpha nodes sign this exact value under the stated registry version?" Everything after that is up to the caller.

- **Signers.** Up to 64 nodes, one bit each in `nodeBitmap`, and at most one data provider, named by `providerKeyId`. The provider counts toward `signaturesRequired` as one signer, like a node; at least one node must sign. The signature is checked against the plain sum of the signers' keys.
- **Any quorum.** Gateways and nodes pick which nodes run a round to spread load. The verifier does not check that choice: any `signaturesRequired` live nodes may sign, as long as `signaturesRequired` is not below the version's minimum.
- **A mirror, not a registry.** Solana holds the only registry. This contract keeps a copy that anybody can advance by sending the changes with an attestation of Solana's newest root. It has no owner, no admin function and no upgrade path.
- **History stays.** A round that verified once verifies forever. A registry version stops taking new rounds 600 seconds after its successor was published.
- **Providers.** `verify` counts any provider's key on any source, since it cannot see which provider a source names. `MolphaLib.verifyProvenance` / `requireProvenance` check that the expected provider signed, by its stable id.

## Architecture

### Node versions

Solana gives every node change a new registry version. For each version it holds, the mirror stores:

- a packed entry: publish time, minimum signatures, slot and live-node counts, whether it is the newest, and a pointer to the node table;
- the version's root, equal to Solana's.

The node table is an SSTORE2 blob of 64-byte keys, up to the last live slot. Slot `i` signs at bit `i`. A removed node leaves a hole, no other node moves, and a later node may take the hole. A version that changes no key points at the table before it.

A version accepts rounds dated from its publish time until `REGISTRY_GRACE_SECONDS` (600) after its successor's, both included. Times are Solana's, in seconds.

### Provider keys

Provider keys are not part of a registry version. Each has a record of its own, found by key id: the provider's stable member id, the time it is active from, the time it was revoked at, and the key. An attestation is accepted when its timestamp is inside that active time. Records are never deleted. Member 0 is the Molpha signer.

### Sync

The node versions and the provider keys each form a chain of hashes on Solana, and each chain has a source whose Molpha rounds report its newest hash. The mirror pins both source ids when it is deployed.

| Call | Carries | Attested value |
| --- | --- | --- |
| `syncNodes(attestation, preimages)` | every version after the mirror's own | the last version's root |
| `syncProviders(attestation, entries)` | every provider log entry after the mirror's last | the log root after them |

A batch is accepted when all of this holds, and changes nothing otherwise:

- The attestation is from the pinned source and at most `syncMaxAge` old.
- The Molpha signer signed, and at least `2f + 1` nodes, with `f = (n - 1) / 3` of the `n` live nodes, never fewer than 3 nor more than 18.
- The signature is valid **with keys the mirror held before the batch**. The aggregate key is a plain sum, so a key read from the batch could be chosen to cancel the honest ones out of it.
- The data follows from what the mirror has and leads to the attested hash.
- `syncNodes`: the batch changes no key of a node that signed for it.

The formats are [`docs/registry-sync.md`](https://github.com/molpha/molpha-verifier/blob/dev/docs/registry-sync.md) of molpha-verifier, whose Rust code is the reference. `RegistrySyncLib` and the Cairo verifier implement the same bytes and run the same vectors.

### Signature verification

Molpha uses Schnorr signatures over secp256k1. `LibSchnorr` verifies signatures through the EVM `ecrecover` precompile using the same verification identity used by Scribe-style Schnorr implementations.

For aggregate verification, the verifier:

1. Checks what the calldata alone shows: a well-formed signature and at least `signaturesRequired` signers.
2. Loads the entry of `registryVersion` and checks its window and its minimum.
3. Sums the keys of the provider, if one is named, and of every set bit. A bit without a live node is `R_BAD_QUORUM`.
4. Verifies the aggregate Schnorr signature over the message digest.

`verify` never reverts, for any calldata: every failure is `(false, code)` with one of the codes in `VerifyCodes`, which are shared with the Rust and Cairo verifiers.

### Gas

`FOUNDRY_PROFILE=gas forge test --match-path 'test/gas/*' -vv` (Foundry 1.7.1, Solidity `0.8.31`, Cancun, IR, one million optimizer runs). Every figure is a whole transaction: execution, calldata and the `21,000` base.

| `verify` | Gas |
| --- | ---: |
| 64 live nodes, 3 signers | 34,935 |
| 5 signers | 36,745 |
| 9 signers | 40,377 |
| 18 signers | 48,534 |
| 18 signers, one of them the provider | 50,846 |
| 64 signers | 90,224 |

| Sync | 8 nodes | 63 nodes |
| --- | ---: | ---: |
| `syncNodes`: a new node | 258,744 | 1,037,736 |
| `syncNodes`: a new minimum | 99,573 | 169,449 |
| `syncProviders`: a new key | 122,641 | 172,497 |
| `syncProviders`: a revocation | 57,432 | 107,288 |

A node change stores a new table, which is most of its cost.

## Contracts

| Path | Purpose |
| --- | --- |
| `src/Verifier.sol` | Attestation verification and the registry mirror |
| `src/interfaces/IVerifier.sol` | Attestation structs, `verify` and the views |
| `src/interfaces/IRegistryMirror.sol` | The syncs: their structs, events and errors |
| `src/libs/RegistrySyncLib.sol` | Registry-sync hashes and formats, and the node table |
| `src/libs/ProviderRecordLib.sol` | Packed provider key records |
| `src/libs/VerifierLib.sol` | The signed message, packed registry entries and the aggregate key |
| `src/libs/VerifyCodes.sol` | Shared `verify` result codes |
| `src/libs/LibSchnorr.sol` | secp256k1 Schnorr verification using `ecrecover` |
| `src/libs/LibSecp256k1.sol` | secp256k1 point arithmetic |
| `src/consumer/` | `MolphaLib`, the consumer SDK, and `MolphaAddresses` |
| `src/test-utils/` | `MockVerifier` and `MolphaTestSigner` for consumers' tests |
| `script/Deploy.s.sol` | CREATE2 deployment from a mirror state file |
| `scripts/mirror-state.mjs` | Reads the registry on Solana and writes that file |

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
    uint64 nodeBitmap;    // bit i = node slot i
    uint32 providerKeyId; // 0 = no provider
}
```

The signed message is:

```text
keccak256(
  keccak256("MOLPHA_MESSAGE_V2") ||
  value ||
  sourceId ||
  registryVersion ||
  signaturesRequired ||
  timestamp ||
  nodeBitmap ||
  providerKeyId
)
```

The preimage is `abi.encodePacked` with the field types above, 121 bytes. See [`docs/message-format.md`](docs/message-format.md).

## Public API

### Sync functions

| Function | Description |
| --- | --- |
| `syncNodes(Attestation attestation, bytes[] preimages)` | Moves the node registry forward to the attested version |
| `syncProviders(Attestation attestation, bytes[] entries)` | Appends to the provider keys up to the attested log root |

Anybody may call them. See [Sync](#sync).

### Verification function

| Function | Description |
| --- | --- |
| `verify(Attestation attestation, uint64 maxAge)` | Returns `(true, VerifyCodes.R_OK)` when the aggregate Schnorr signature is valid. Pass `maxAge > 0` to also require `timestamp / 1000` (the timestamp is unix milliseconds) within that many seconds of `block.timestamp`; `maxAge = 0` skips freshness. Other outcomes return `(false, code)` without reverting. |

`verify` is `view`. A successful call does not persist state and does not prevent replay by itself.

### Read functions

| Function | Description |
| --- | --- |
| `getRegistryVersion()` | Newest version the mirror holds |
| `getRegistryRoot()` / `getRegistryRoot(uint256)` | Root of the newest or of a given version, equal to Solana's |
| `getRegistryPointer()` / `getRegistryPointer(uint256)` | SSTORE2 pointer of that version's node table |
| `activatesAt(uint256 version)` | When Solana published the version, in unix seconds |
| `retiredAt(uint256 version)` | When its successor was published |
| `minSignatures(uint256 version)` | The lowest `signaturesRequired` the version accepts |
| `isLatestVersion(uint256 version)` | Whether it is the newest version here |
| `getTotalNodes()` | Node slots in the newest version, holes included |
| `isNode(address node)` | Whether the newest version has a node with this address |
| `providerOf(uint32 keyId)` | Whether the key is known, and its provider's member id |
| `getProviderKey(uint32 keyId)` | Member id, active from, revoked at, and the key |
| `getProviderLog()` | Provider log entries held and the log root after them |
| `programId()`, `registrySourceId()`, `providerLogSourceId()`, `syncMaxAge()` | What the mirror pinned when it was deployed |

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

### Test layout

| Path | Purpose |
| --- | --- |
| `test/unit/` | The verifier and the syncs, rule by rule, and the libraries |
| `test/integration/` | The Rust reference's vectors (`scripts/convert-vectors.mjs`), the message format, and the SDK's attestation fixture |
| `test/consumer/`, `test/examples/` | The consumer SDK and the example consumers |
| `test/deploy/` | Pinned addresses, and a mirror built from the real devnet registry |
| `test/gas/` | Gas probes |
| `test/shared/VerifierTestBase.sol` | Shared helpers |

CI runs formatting, build, normal tests, fuzz tests, and Forge lint.

## Deployment

`script/Deploy.s.sol` deploys `Verifier` with CREATE2. Foundry routes `new Verifier{salt: ...}` through Arachnid's deterministic deployment proxy at:

```text
0x4e59b44847b379578588920cA78FbF26c0B4956C
```

The predicted address depends on:

- CREATE2 factory: `0x4e59b44847b379578588920cA78FbF26c0B4956C`
- Salt: `VERIFIER_SALT` in `script/libs/DeployConstants.sol`
- Constructor args: the mirror state (below)
- Compiler, optimizer, EVM version, and init code

Override the salt with `DEPLOY_SALT` when you intentionally want a different address.

### Mirror state

A verifier starts as a copy of the registry on Solana. Write that copy first; this only reads Solana:

```bash
SOLANA_RPC_URL=<rpc-url> node scripts/mirror-state.mjs --program <program-id> \
  --registry-source <0x...> --provider-log-source <0x...> --max-age <seconds> \
  --out mirror-state.json
```

The two source ids and `--max-age` are fixed for the contract's life. The deploy builds the verifier locally first and stops if its roots are not the ones Solana stores.

Every chain deployed from the same file gets the same address. A file written after the registry changed gives another address, so keep the file you deployed with.

### Deploy

```bash
export PRIVATE_KEY=<deployer-private-key>
export MIRROR_STATE=mirror-state.json

forge script script/Deploy.s.sol:Deploy --rpc-url <rpc-url>              # dry run
forge script script/Deploy.s.sol:Deploy --rpc-url <rpc-url> --broadcast
```

The deployer gets no rights over the contract.

The deployment script is idempotent. If bytecode already exists at the predicted address, it skips deployment and writes the existing address to the output file.

Deployment outputs are written to:

```text
deployments/<network>/addresses.json
```

Those local deployment outputs are intentionally ignored by git.

The script maps common chain IDs to readable folder names, including `ethereum`, `sepolia`, `anvil`, `avalanche-fuji`, `avalanche`, `arbitrum-sepolia`, `arbitrum-one`, `bsc-testnet`, `bsc`, `xdc-apothem`, `base-sepolia`, `base`, `polygon`, and `polygon-amoy`. Unknown chains use `chain-<id>`.

### Several chains with one Alchemy key

`scripts/multichain.sh` runs the deploy on every chain in
`scripts/chains.txt` (or `--chains="eth-sepolia arb-sepolia"`), building each RPC URL from
`ALCHEMY_API_KEY`. To change the chains, edit the list; a chain that is not in the script's
`chain_info` table needs one line there (its Alchemy network name and chain ID).

```bash
export ALCHEMY_API_KEY=<key>
export PRIVATE_KEY=<deployer-key>
export MIRROR_STATE=mirror-state.json

scripts/multichain.sh status                      # read-only, every chain
scripts/multichain.sh deploy                      # VERIFY=1 with ETHERSCAN_API_KEY also verifies sources
```

- Before sending anything it checks every chain: the RPC reports the expected chain ID and the
  CREATE2 factory is there. One failed check stops the run before any transaction.
- `deploy` skips a chain that already has the verifier. `status` shows each chain's version and roots.
- It asks for confirmation before sending (`YES=1` skips it) and prints no key or keyed URL.
- `anvil` in the chain list uses `ANVIL_RPC_URL` (default `http://127.0.0.1:8545`) instead of Alchemy.

## Keeping a mirror up to date

A mirror moves only when somebody sends a batch. Until then it keeps verifying rounds of the versions it has, and answers `R_BAD_REGISTRY_VERSION` for newer ones and `R_BAD_QUORUM` for newer provider keys. The batches are public Solana data plus two ordinary Molpha attestations, so any relayer can do it; none is part of this repository.

Two limits to know:

- **Remove nodes in small steps.** A batch needs `2f + 1` signers whose keys it does not change. If one registry version removes or replaces so many nodes that fewer than that remain, the mirror can never take it and has to be deployed again.
- **Do not leave a mirror unsynced for long.** The nodes it knows must still be able to sign when the batch arrives.

Never commit `.env`, private keys, or RPC credentials.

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

See [`examples/`](examples) for three complete consumers for the common shapes. What the library does and does not decide for you:

- **`Policy.minSignatures` is mandatory and is your own floor.** `sourceId` commits the source
  configuration, *not* the threshold — `signaturesRequired` is chosen by whoever requested the
  attestation. The verifier only rejects a value below the registry version's own minimum, which is
  never less than 3; anything stricter is yours to set.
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
  `timestamp / 1000` must be at or after `activatesAt` (seconds), and a version expires
  `REGISTRY_GRACE_SECONDS` after its successor was published.
- A node keeps its slot for as long as it is registered; a removed node leaves a hole, and a later node may take it. Treat a slot as version-specific.
- Build node bitmaps with zero-based bit positions: bit `i` is node slot `i`. Any quorum of live slots verifies.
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
