#!/usr/bin/env bash
# Deploy the Verifier and register nodes on several EVM chains through one Alchemy key.
#
#   scripts/multichain.sh status                 read-only: chain ID, CREATE2 factory, verifier, owner, nodes
#   scripts/multichain.sh deploy                 script/Deploy.s.sol on every chain that has no verifier yet
#   scripts/multichain.sh add-nodes <nodes.json> script/AddNode.s.sol on every chain whose registry is empty
#
# Chains: --chains="eth-sepolia arb-sepolia", or CHAINS="...", or else scripts/chains.txt (one per
# line, # comments). Names are the keys of chain_info below; add a line there for a new chain.
#
# Environment (exported, or in .env at the repository root):
#   ALCHEMY_API_KEY    one key for every chain (anvil needs none)
#   PRIVATE_KEY        deploy: any funded key (the owner is the pinned PROTOCOL_ADMIN);
#                      add-nodes: the owner's key
#   VERIFY=1           also verify the source (deploy), with ETHERSCAN_API_KEY (Etherscan API v2: one key)
#   YES=1              skip the confirmation before deploy and add-nodes
#   DEPLOY_SALT        as Deploy.s.sol: a different salt, so a different address
#
# Every chain is checked before anything is sent: its RPC must report the expected chain ID and
# carry the CREATE2 factory. If one check fails, nothing is sent anywhere. Nodes are added only to
# an empty registry, in the file's order, so every chain ends at the same registry version with the
# same slots; a registry that already holds them all is skipped, and any other state is an error.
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
usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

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

lower() { echo "$1" | tr 'A-F' 'a-f'; }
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
NODES_FILE=""
for arg in "$@"; do
  case "$arg" in
    --chains=*) CHAINS="${arg#--chains=}" ;;
    -h | --help) usage ;;
    -*) die "unknown option $arg" ;;
    *) NODES_FILE="$arg" ;;
  esac
done
case "$CMD" in
  status | deploy) [[ -z "$NODES_FILE" ]] || die "$CMD takes no file" ;;
  add-nodes) [[ -n "$NODES_FILE" && -f "$NODES_FILE" ]] || die "add-nodes needs an existing nodes file" ;;
  *) usage ;;
esac

if [[ -z "${CHAINS:-}" ]]; then
  [[ -f scripts/chains.txt ]] || die "no CHAINS and no scripts/chains.txt"
  CHAINS="$(sed 's/#.*//' scripts/chains.txt | tr -s ' \t\n' ' ')"
fi
read -r -a CHAIN_LIST <<<"$CHAINS"
((${#CHAIN_LIST[@]} > 0)) || die "the chain list is empty"

for tool in forge cast jq python3; do command -v "$tool" >/dev/null || die "$tool not found"; done

# The nodes file, in registry order: NODE_KIND[j] is "key" (NODE_A = private key) or "proof"
# (NODE_A = compressed key, NODE_B = PoP signature, NODE_C = PoP commitment); NODE_X[j] is the
# key's x coordinate, which is how a chain's stored slots are compared with the file.
NODE_KIND=() NODE_A=() NODE_B=() NODE_C=() NODE_X=()
if [[ "$CMD" == add-nodes ]]; then
  while IFS=$'\t' read -r kind a b c; do
    j=${#NODE_KIND[@]}
    NODE_KIND[$j]=$kind NODE_A[$j]=$a NODE_B[$j]=$b NODE_C[$j]=$c
    if [[ "$kind" == key ]]; then
      SECRETS+=("$a" "${a#0x}")
      pub=$(cast wallet public-key --private-key "$a") || die "node $((j + 1)): not a private key"
      NODE_X[$j]=$(lower "${pub#0x}" | cut -c1-64)
    else
      [[ "$a" =~ ^0x0[23][0-9a-fA-F]{64}$ ]] || die "node $((j + 1)): compressedPubKey must be 33 bytes"
      NODE_X[$j]=$(lower "${a:4}")
    fi
  done < <(jq -r '
    def hex: tostring | if startswith("0x") then . else "0x" + . end;
    if has("privateKeys") then .privateKeys[] | ["key", hex, "-", "-"]
    elif has("nodes") then .nodes[] |
      if has("privateKey") then ["key", (.privateKey | hex), "-", "-"]
      elif (.evm.privateKey? // null) != null then ["key", (.evm.privateKey | hex), "-", "-"]
      else ["proof", .compressedPubKey, .popSignature, .popCommitment] end
    else empty end | @tsv' "$NODES_FILE")
  ((${#NODE_KIND[@]} > 0)) || die "$NODES_FILE has neither privateKeys nor nodes"
  dup=$(printf '%s\n' "${NODE_X[@]}" | sort | uniq -d | head -1)
  [[ -z "$dup" ]] || die "$NODES_FILE lists one key twice"
fi

# The x coordinates of a chain's current registry slots (0 for a hole), in slot order.
chain_xs() {
  local pointer
  pointer=$(call "$PREDICTED" 'getRegistryPointer()(address)' "$1")
  cast code "$pointer" --rpc-url "$1" | python3 -I -c '
import sys
h = sys.stdin.read().strip()[4:]          # 0x, then the SSTORE2 STOP byte
w = [h[i:i + 64] for i in range(0, len(h), 64)]
n = int(w[1], 16)                         # abi.encode(Point[]): offset, length, (x, y)...
print(" ".join(format(int(w[2 + 2 * k], 16), "064x") for k in range(n)))'
}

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

EXPECTED_NODES=${#NODE_KIND[@]}

# --- the address every chain gets ---------------------------------------------------------------
echo "Building..."
forge build --quiet
CONSTANTS=script/libs/DeployConstants.sol
ADMIN=$(grep -oE 'PROTOCOL_ADMIN = 0x[0-9a-fA-F]{40}' "$CONSTANTS" | grep -oE '0x[0-9a-fA-F]{40}')
SALT_TEXT=$(grep -oE 'VERIFIER_SALT = keccak256\("[^"]+"\)' "$CONSTANTS" | sed -E 's/.*"([^"]+)".*/\1/')
[[ -n "$ADMIN" && -n "$SALT_TEXT" ]] || die "could not read PROTOCOL_ADMIN or VERIFIER_SALT from $CONSTANTS"
SALT=${DEPLOY_SALT:-$(cast keccak "$SALT_TEXT")}
INIT_CODE="$(forge inspect Verifier bytecode)$(cast abi-encode 'constructor(address)' "$ADMIN" | sed 's/^0x//')"
INIT_CODE_HASH=$(cast keccak "$INIT_CODE")
PREDICTED=$(cast create2 --deployer "$FACTORY" --salt "$SALT" --init-code-hash "$INIT_CODE_HASH" | grep -oE '0x[0-9a-fA-F]{40}' | tail -1)
RECORDED_HASH=$(jq -r '.verifier.initCodeHash // empty' deployments.json 2>/dev/null || true)

echo "Owner (PROTOCOL_ADMIN):  $ADMIN"
echo "Salt:                    $SALT"
echo "Init code hash:          $INIT_CODE_HASH"
if [[ -n "$RECORDED_HASH" && "$RECORDED_HASH" != "$INIT_CODE_HASH" ]]; then
  echo "                         (deployments.json records $RECORDED_HASH: the build differs from the recorded one)"
fi
echo "Verifier address:        $PREDICTED"
if [[ -n "$SENDER" ]]; then echo "Sender:                  $SENDER"; fi
echo

# --- preflight: read every chain before sending anything ----------------------------------------
URL=() STATE=() OWNER=() NODES=() VERSION=()
FAILED=0
printf '%-20s %-9s %-8s %-9s %-8s %-6s %-8s %s\n' CHAIN CHAIN_ID FACTORY VERIFIER OWNER NODES VERSION BALANCE
for i in "${!CHAIN_LIST[@]}"; do
  c=${CHAIN_LIST[$i]}
  read -r net want_id <<<"$(chain_info "$c")"
  url=$(rpc_url "$net")
  URL[$i]=$url
  OWNER[$i]=- NODES[$i]=- VERSION[$i]=- STATE[$i]=ok
  got_id=$(cast chain-id --rpc-url "$url" 2>/dev/null || echo "?")
  if [[ "$got_id" != "$want_id" ]]; then
    printf '%-20s %-9s %s\n' "$c" "$got_id" "expected chain ID $want_id (or the RPC did not answer)"
    STATE[$i]=bad
    FAILED=1
    continue
  fi
  factory=yes verifier=no
  [[ "$(cast code "$FACTORY" --rpc-url "$url" 2>/dev/null)" != 0x ]] || factory=no
  if [[ "$(cast code "$PREDICTED" --rpc-url "$url" 2>/dev/null)" != 0x ]]; then
    verifier=yes
    OWNER[$i]=$(call "$PREDICTED" 'owner()(address)' "$url")
    NODES[$i]=$(call "$PREDICTED" 'getTotalNodes()(uint256)' "$url")
    VERSION[$i]=$(call "$PREDICTED" 'getRegistryVersion()(uint256)' "$url")
  fi
  balance=-
  if [[ -n "$SENDER" ]]; then balance=$(cast balance "$SENDER" --ether --rpc-url "$url" 2>/dev/null || echo "?"); fi
  owner_mark=${OWNER[$i]}
  if [[ "$owner_mark" != - ]]; then
    if [[ "$(lower "$owner_mark")" == "$(lower "$ADMIN")" ]]; then owner_mark=admin; else owner_mark=OTHER; fi
  fi
  printf '%-20s %-9s %-8s %-9s %-8s %-6s %-8s %s\n' "$c" "$got_id" "$factory" "$verifier" "$owner_mark" "${NODES[$i]}" "${VERSION[$i]}" "$balance"
  if [[ "$factory" == no && "$verifier" == no ]]; then
    echo "  no CREATE2 factory at $FACTORY here, so the verifier cannot get the same address"
    STATE[$i]=bad
    FAILED=1
  fi
done

[[ "$CMD" == status ]] && return "$FAILED"
((FAILED == 0)) || die "a chain failed its checks; nothing was sent"

# --- plan --------------------------------------------------------------------------------------
ACTION=() START=()
TODO=0
for i in "${!CHAIN_LIST[@]}"; do
  c=${CHAIN_LIST[$i]}
  if [[ "$CMD" == deploy ]]; then
    if [[ "${OWNER[$i]}" != - ]]; then ACTION[$i]=skip; else ACTION[$i]=deploy; TODO=1; fi
    continue
  fi
  [[ "${OWNER[$i]}" != - ]] || die "$c: no verifier at $PREDICTED; deploy first"
  [[ "$(lower "${OWNER[$i]}")" == "$(lower "$SENDER")" ]] || die "$c: owner is ${OWNER[$i]}, not the PRIVATE_KEY address $SENDER"
  # Without removals the registry is the file's first k keys at version k: add the rest in order.
  have=()
  read -r -a have <<<"$(chain_xs "${URL[$i]}")"
  k=${#have[@]}
  ok=1
  if [[ "${NODES[$i]}" != "$k" || "${VERSION[$i]}" != "$k" || $k -gt $EXPECTED_NODES ]]; then ok=0; fi
  for ((j = 0; ok && j < k; j++)); do [[ "${have[$j]}" == "${NODE_X[$j]}" ]] || ok=0; done
  ((ok)) || die "$c: the registry (${NODES[$i]} slots, version ${VERSION[$i]}) is not the first nodes of $NODES_FILE in order. Fix it by hand."
  START[$i]=$k
  if ((k == EXPECTED_NODES)); then ACTION[$i]=skip; else ACTION[$i]=add; TODO=1; fi
done

echo
for i in "${!CHAIN_LIST[@]}"; do
  case "${ACTION[$i]}" in
    deploy) echo "  ${CHAIN_LIST[$i]}: deploy the verifier" ;;
    add) echo "  ${CHAIN_LIST[$i]}: add nodes $((START[$i] + 1)) to $EXPECTED_NODES of $NODES_FILE" ;;
    skip) echo "  ${CHAIN_LIST[$i]}: nothing to do" ;;
  esac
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
# Deploy and addNode both create contracts (the verifier, then one SSTORE2 key blob per version).
GAS_FROM_CHAIN=(--skip-simulation)
RESULT=()
for i in "${!CHAIN_LIST[@]}"; do
  c=${CHAIN_LIST[$i]}
  url=${URL[$i]}
  RESULT[$i]=${ACTION[$i]}
  [[ "${ACTION[$i]}" != skip ]] || continue
  echo
  echo "=== $c"
  if [[ "${ACTION[$i]}" == deploy ]]; then
    args=(script script/Deploy.s.sol:Deploy --rpc-url "$url" --broadcast "${GAS_FROM_CHAIN[@]}")
    if [[ "${VERIFY:-0}" == 1 ]]; then args+=(--verify --etherscan-api-key "$ETHERSCAN_API_KEY"); fi
    set +e
    forge "${args[@]}"
    status=$?
    set -e
    if [[ "$(cast code "$PREDICTED" --rpc-url "$url" 2>/dev/null)" != 0x ]]; then
      RESULT[$i]="deployed"
      ((status == 0)) || RESULT[$i]="deployed (forge exited $status: source verification?)"
    else
      RESULT[$i]="FAILED (forge exited $status)"
    fi
  else
    # One AddNode run per node, its key in the environment: forge reads no file outside the repo.
    RESULT[$i]=""
    for ((j = START[$i]; j < EXPECTED_NODES; j++)); do
      echo "--- node $((j + 1)) of $EXPECTED_NODES"
      set +e
      if [[ "${NODE_KIND[$j]}" == key ]]; then
        VERIFIER="$PREDICTED" NODE_PRIVATE_KEY="${NODE_A[$j]}" \
          forge script script/AddNode.s.sol:AddNode --rpc-url "$url" --broadcast "${GAS_FROM_CHAIN[@]}"
      else
        VERIFIER="$PREDICTED" COMPRESSED_PUBKEY="${NODE_A[$j]}" POP_SIGNATURE="${NODE_B[$j]}" POP_COMMITMENT="${NODE_C[$j]}" \
          forge script script/AddNode.s.sol:AddNode --rpc-url "$url" --broadcast "${GAS_FROM_CHAIN[@]}"
      fi
      status=$?
      set -e
      if [[ "$(call "$PREDICTED" 'getTotalNodes()(uint256)' "$url")" != "$((j + 1))" ]]; then
        RESULT[$i]="FAILED at node $((j + 1)) (forge exited $status); rerun to continue from it"
        break
      fi
    done
    if [[ -z "${RESULT[$i]}" ]]; then
      version=$(call "$PREDICTED" 'getRegistryVersion()(uint256)' "$url")
      have=()
      read -r -a have <<<"$(chain_xs "$url")"
      match=1
      for ((j = 0; j < EXPECTED_NODES; j++)); do [[ "${have[$j]:-}" == "${NODE_X[$j]}" ]] || match=0; done
      if ((match)) && [[ ${#have[@]} == "$EXPECTED_NODES" && "$version" == "$EXPECTED_NODES" ]]; then
        RESULT[$i]="added: $EXPECTED_NODES nodes, registry version $version, slots match the file"
      else
        RESULT[$i]="FAILED: registry version $version, slots differ from the file"
      fi
    fi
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
