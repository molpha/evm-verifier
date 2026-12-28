#!/usr/bin/env bash
# Deploy the Verifier on several EVM chains through one Alchemy key.
#
#   scripts/multichain.sh status                 read-only: chain ID, CREATE2 factory, verifier, registry version
#   scripts/multichain.sh deploy                 script/Deploy.s.sol on every chain that has no verifier yet
#
# Chains: --chains="eth-sepolia arb-sepolia", or CHAINS="...", or else scripts/chains.txt (one per
# line, # comments). Names are the keys of chain_info below; add a line there for a new chain.
#
# Environment (exported, or in .env at the repository root):
#   ALCHEMY_API_KEY    one key for every chain (anvil needs none)
#   PRIVATE_KEY        deploy: any funded key (the verifier has no owner)
#   MIRROR_STATE       the state file from scripts/mirror-state.mjs (default mirror-state.json). It is
#                      part of the address: the same file gives the same address on every chain
#   VERIFY=1           also verify the source (deploy), with ETHERSCAN_API_KEY (Etherscan API v2: one key)
#   YES=1              skip the confirmation before deploy
#   DEPLOY_SALT        as Deploy.s.sol: a different salt, so a different address
#
# Every chain is checked before anything is sent: its RPC must report the expected chain ID and
# carry the CREATE2 factory. If one check fails, nothing is sent anywhere. A deployed verifier follows
# the registry through syncs, so its version may be ahead of the state file's.
# Keys and keyed RPC URLs are never printed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

FACTORY=0x4e59b44847b379578588920cA78FbF26c0B4956C

# name -> "<alchemy network> <chain id>". "local" means ANVIL_RPC_URL (default http://127.0.0.1:8545).
chain_info() {
  case "$1" in
    eth-sepolia) echo "eth-sepolia 11155111" ;;
    arb-sepolia) echo "arb-sepolia 421614" ;;
    base-sepolia) echo "base-sepolia 84532" ;;
    opt-sepolia) echo "opt-sepolia 11155420" ;;
    polygon-amoy) echo "polygon-amoy 80002" ;;
    avax-fuji) echo "avax-fuji 43113" ;;
    bnb-testnet) echo "bnb-testnet 97" ;;
    linea-sepolia) echo "linea-sepolia 59141" ;;
    unichain-sepolia) echo "unichain-sepolia 1301" ;;
    ink-sepolia) echo "ink-sepolia 763373" ;;
    worldchain-sepolia) echo "worldchain-sepolia 4801" ;;
    mantle-sepolia) echo "mantle-sepolia 5003" ;;
    gnosis-chiado) echo "gnosis-chiado 10200" ;;
    berachain-bepolia) echo "berachain-bepolia 80069" ;;
    monad-testnet) echo "monad-testnet 10143" ;;
    hyperliquid-testnet) echo "hyperliquid-testnet 998" ;;
    soneium-minato) echo "soneium-minato 1946" ;;
    eth-mainnet) echo "eth-mainnet 1" ;;
    arb-mainnet) echo "arb-mainnet 42161" ;;
    base-mainnet) echo "base-mainnet 8453" ;;
    opt-mainnet) echo "opt-mainnet 10" ;;
    polygon-mainnet) echo "polygon-mainnet 137" ;;
    avax-mainnet) echo "avax-mainnet 43114" ;;
    bnb-mainnet) echo "bnb-mainnet 56" ;;
    anvil) echo "local 31337" ;;
    *) return 1 ;;
  esac
}

die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# Replace every secret in the output with ***.
SECRETS=()
for v in ALCHEMY_API_KEY PRIVATE_KEY ETHERSCAN_API_KEY; do
  if [[ -n "${!v:-}" ]]; then SECRETS+=("${!v}"); fi
done
mask() {
  local expr="" s
  for s in "${SECRETS[@]+"${SECRETS[@]}"}"; do
    expr+="s/$(printf '%s' "$s" | sed 's/[][\/.^$*&]/\\&/g')/***/g;"
  done
  if [[ -n "$expr" ]]; then sed -u "$expr"; else cat; fi
}

call() { cast call "$1" "$2" --rpc-url "$3" 2>/dev/null | awk '{print $1}'; }

rpc_url() {
  local net=$1
  if [[ "$net" == local ]]; then
    echo "${ANVIL_RPC_URL:-http://127.0.0.1:8545}"
  else
    echo "https://${net}.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
  fi
}

# --- arguments ---------------------------------------------------------------------------------
CMD=${1:-}
[[ -n "$CMD" ]] || usage
shift
for arg in "$@"; do
  case "$arg" in
    --chains=*) CHAINS="${arg#--chains=}" ;;
    -h | --help) usage ;;
    -*) die "unknown option $arg" ;;
    *) usage ;;
  esac
done
case "$CMD" in
  status | deploy) ;;
  *) usage ;;
esac

if [[ -z "${CHAINS:-}" ]]; then
  [[ -f scripts/chains.txt ]] || die "no CHAINS and no scripts/chains.txt"
  CHAINS="$(sed 's/#.*//' scripts/chains.txt | tr -s ' \t\n' ' ')"
fi
read -r -a CHAIN_LIST <<<"$CHAINS"
((${#CHAIN_LIST[@]} > 0)) || die "the chain list is empty"

for tool in forge cast jq; do command -v "$tool" >/dev/null || die "$tool not found"; done

export MIRROR_STATE=${MIRROR_STATE:-mirror-state.json}
[[ -f "$MIRROR_STATE" ]] || die "no state file $MIRROR_STATE; write it with scripts/mirror-state.mjs"

main() {
NEED_ALCHEMY=0
for c in "${CHAIN_LIST[@]}"; do
  info=$(chain_info "$c") || die "unknown chain '$c' (add it to chain_info in $0)"
  [[ "${info%% *}" == local ]] || NEED_ALCHEMY=1
done
if ((NEED_ALCHEMY)) && [[ -z "${ALCHEMY_API_KEY:-}" ]]; then die "ALCHEMY_API_KEY is not set"; fi
if [[ "$CMD" != status && -z "${PRIVATE_KEY:-}" ]]; then die "PRIVATE_KEY is not set"; fi
if [[ "$CMD" == deploy && "${VERIFY:-0}" == 1 && -z "${ETHERSCAN_API_KEY:-}" ]]; then
  die "VERIFY=1 needs ETHERSCAN_API_KEY"
fi
SENDER=""
if [[ -n "${PRIVATE_KEY:-}" ]]; then SENDER=$(cast wallet address --private-key "$PRIVATE_KEY"); fi

# --- the address every chain gets ---------------------------------------------------------------
echo "Building..."
forge build --quiet
CONSTANTS=script/libs/DeployConstants.sol
SALT_TEXT=$(grep -oE 'VERIFIER_SALT = keccak256\("[^"]+"\)' "$CONSTANTS" | sed -E 's/.*"([^"]+)".*/\1/')
[[ -n "$SALT_TEXT" ]] || die "could not read VERIFIER_SALT from $CONSTANTS"
# The constructor: (MirrorConfig, InitialRegistry, bytes[]), as script/libs/MirrorState.sol encodes it.
ARGS=$(cast abi-encode 'constructor((bytes32,bytes32,bytes32,uint64),(uint32,bytes32,uint64,uint8,bytes),bytes[])' \
  "$(jq -r '.config | "(\(.programId),\(.registrySourceId),\(.providerLogSourceId),\(.maxAge))"' "$MIRROR_STATE")" \
  "$(jq -r '.registry | "(\(.version),\(.previousRoot),\(.publishedAt),\(.minSignatures),\(.nodeKeys))"' "$MIRROR_STATE")" \
  "$(jq -r '"[" + (.providerLog | join(",")) + "]"' "$MIRROR_STATE")")
SALT=${DEPLOY_SALT:-$(cast keccak "$SALT_TEXT")}
INIT_CODE="$(forge inspect Verifier bytecode)${ARGS#0x}"
INIT_CODE_HASH=$(cast keccak "$INIT_CODE")
PREDICTED=$(cast create2 --deployer "$FACTORY" --salt "$SALT" --init-code-hash "$INIT_CODE_HASH" | grep -oE '0x[0-9a-fA-F]{40}' | tail -1)
RECORDED_HASH=$(jq -r '.verifier.initCodeHash // empty' deployments.json 2>/dev/null || true)

echo "Mirror state:            $MIRROR_STATE (registry version $(jq .registry.version "$MIRROR_STATE"))"
echo "Salt:                    $SALT"
echo "Init code hash:          $INIT_CODE_HASH"
if [[ -n "$RECORDED_HASH" && ! "$RECORDED_HASH" =~ ^0x0+$ && "$RECORDED_HASH" != "$INIT_CODE_HASH" ]]; then
  echo "                         (deployments.json records $RECORDED_HASH: the build differs from the recorded one)"
fi
echo "Verifier address:        $PREDICTED"
if [[ -n "$SENDER" ]]; then echo "Sender:                  $SENDER"; fi
echo

# --- preflight: read every chain before sending anything ----------------------------------------
URL=() DEPLOYED=() NODES=() VERSION=()
FAILED=0
printf '%-20s %-9s %-8s %-9s %-6s %-8s %s\n' CHAIN CHAIN_ID FACTORY VERIFIER SLOTS VERSION BALANCE
for i in "${!CHAIN_LIST[@]}"; do
  c=${CHAIN_LIST[$i]}
  read -r net want_id <<<"$(chain_info "$c")"
  url=$(rpc_url "$net")
  URL[$i]=$url
  DEPLOYED[$i]=no NODES[$i]=- VERSION[$i]=-
  got_id=$(cast chain-id --rpc-url "$url" 2>/dev/null || echo "?")
  if [[ "$got_id" != "$want_id" ]]; then
    printf '%-20s %-9s %s\n' "$c" "$got_id" "expected chain ID $want_id (or the RPC did not answer)"
    FAILED=1
    continue
  fi
  factory=yes verifier=no
  [[ "$(cast code "$FACTORY" --rpc-url "$url" 2>/dev/null)" != 0x ]] || factory=no
  if [[ "$(cast code "$PREDICTED" --rpc-url "$url" 2>/dev/null)" != 0x ]]; then
    verifier=yes
    DEPLOYED[$i]=yes
    NODES[$i]=$(call "$PREDICTED" 'getTotalNodes()(uint256)' "$url")
    VERSION[$i]=$(call "$PREDICTED" 'getRegistryVersion()(uint256)' "$url")
  fi
  balance=-
  if [[ -n "$SENDER" ]]; then balance=$(cast balance "$SENDER" --ether --rpc-url "$url" 2>/dev/null || echo "?"); fi
  printf '%-20s %-9s %-8s %-9s %-6s %-8s %s\n' "$c" "$got_id" "$factory" "$verifier" "${NODES[$i]}" "${VERSION[$i]}" "$balance"
  if [[ "$factory" == no && "$verifier" == no ]]; then
    echo "  no CREATE2 factory at $FACTORY here, so the verifier cannot get the same address"
    FAILED=1
  fi
done

[[ "$CMD" == status ]] && return "$FAILED"
((FAILED == 0)) || die "a chain failed its checks; nothing was sent"

# --- plan --------------------------------------------------------------------------------------
TODO=0
echo
for i in "${!CHAIN_LIST[@]}"; do
  if [[ "${DEPLOYED[$i]}" == yes ]]; then
    echo "  ${CHAIN_LIST[$i]}: nothing to do"
  else
    echo "  ${CHAIN_LIST[$i]}: deploy the verifier"
    TODO=1
  fi
done
((TODO)) || { echo "Nothing to send."; return 0; }
if [[ "${YES:-0}" != 1 ]]; then
  answer=""
  { printf 'Send these transactions? [y/N] ' >/dev/tty && read -r answer </dev/tty; } 2>/dev/null ||
    die "no terminal to confirm on; set YES=1"
  [[ "$answer" == y || "$answer" == Y ]] || die "cancelled"
fi

# --- act ---------------------------------------------------------------------------------------
# Gas limits come from the chain's own eth_estimateGas (times forge's 130%), not from forge's local
# EVM. Chains price contract creation differently: Sepolia charged about 1,500 gas per code byte in
# November 2026 against 200 elsewhere, so a limit from the local EVM ran the deploy out of gas.
# The deployment also creates the SSTORE2 blobs of the node table and of each provider key.
GAS_FROM_CHAIN=(--skip-simulation)
RESULT=()
for i in "${!CHAIN_LIST[@]}"; do
  c=${CHAIN_LIST[$i]}
  url=${URL[$i]}
  RESULT[$i]="already deployed"
  [[ "${DEPLOYED[$i]}" == no ]] || continue
  echo
  echo "=== $c"
  args=(script script/Deploy.s.sol:Deploy --rpc-url "$url" --broadcast "${GAS_FROM_CHAIN[@]}")
  if [[ "${VERIFY:-0}" == 1 ]]; then args+=(--verify --etherscan-api-key "$ETHERSCAN_API_KEY"); fi
  set +e
  forge "${args[@]}"
  status=$?
  set -e
  if [[ "$(cast code "$PREDICTED" --rpc-url "$url" 2>/dev/null)" != 0x ]]; then
    RESULT[$i]="deployed, registry version $(call "$PREDICTED" 'getRegistryVersion()(uint256)' "$url")"
    ((status == 0)) || RESULT[$i]="deployed (forge exited $status: source verification?)"
  else
    RESULT[$i]="FAILED (forge exited $status)"
  fi
done

echo
echo "Verifier $PREDICTED"
FAILED=0
for i in "${!CHAIN_LIST[@]}"; do
  printf '  %-20s %s\n' "${CHAIN_LIST[$i]}" "${RESULT[$i]}"
  [[ "${RESULT[$i]}" != FAILED* ]] || FAILED=1
done
return "$FAILED"
}

set +e
main 2>&1 | mask
status=${PIPESTATUS[0]}
exit "$status"
