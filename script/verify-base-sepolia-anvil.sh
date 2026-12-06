#!/usr/bin/env bash
# Rehearse script/DeployBaseSepolia.s.sol on a local Anvil node.
# Anvil's chain id is 84532 so the script's Base Sepolia guard passes. The RPC is
# 127.0.0.1. The PoolManager bytecode is copied onto the official address so
# initialize's noDelegateCall check sees that address. Nothing here contacts
# Base Sepolia, and the signer is Anvil's public default account.
set -euo pipefail
cd "$(dirname "$0")/.."

port="${ANVIL_PORT:-18549}"
rpc="http://127.0.0.1:${port}"
key="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
deployer="0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
manager="0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408"

anvil --port "$port" --chain-id 84532 --silent &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT

ready=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if cast chain-id --rpc-url "$rpc" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.25
done
if [[ "$ready" != 1 ]]; then
  echo "anvil did not start on ${rpc}" >&2
  exit 1
fi

chain="$(cast chain-id --rpc-url "$rpc")"
if [[ "$chain" != "84532" ]]; then
  echo "expected chain id 84532, got ${chain}" >&2
  exit 1
fi

factory="0x4e59b44847b379578588920cA78FbF26c0B4956C"
factory_size="$(cast codesize "$factory" --rpc-url "$rpc")"
if [[ "$factory_size" == "0" ]]; then
  echo "CREATE2 factory is missing on this Anvil" >&2
  exit 1
fi

# Deploy a PoolManager, then retarget its noDelegateCall immutable onto the official address.
created="$(
  forge create lib/v4-core/src/PoolManager.sol:PoolManager \
    --broadcast \
    --rpc-url "$rpc" \
    --private-key "$key" \
    --constructor-args "$deployer"
)"
deployed="$(printf '%s\n' "$created" | awk '/Deployed to:/ { print $3 }')"
if [[ -z "$deployed" ]]; then
  printf '%s\n' "$created" >&2
  echo "forge create did not report a PoolManager address" >&2
  exit 1
fi
python3 - "$rpc" "$deployed" "$manager" <<'PY'
import json, subprocess, sys

rpc, deployed, manager = sys.argv[1:]
code = subprocess.check_output(["cast", "code", deployed, "--rpc-url", rpc], text=True).strip().lower()
src = deployed.lower().removeprefix("0x")
dst = manager.lower().removeprefix("0x")
hits = code.count(src)
if hits == 0:
    raise SystemExit("deployed PoolManager address is not in its runtime code")
patched = "0x" + code.removeprefix("0x").replace(src, dst)
subprocess.check_call(["cast", "rpc", "anvil_setCode", manager, patched, "--rpc-url", rpc], stdout=subprocess.DEVNULL)
print(f"etched PoolManager at {manager} ({hits} immutable copies)")
PY

size="$(cast codesize "$manager" --rpc-url "$rpc")"
if [[ "$size" == "0" ]]; then
  echo "official PoolManager address has no code after etch" >&2
  exit 1
fi

# Shell env wins over .env. Keep the rehearsal on the Anvil key and the mock oracle.
export PRIVATE_KEY="$key"
export HOOK_OWNER="$deployer"
export ORACLE_ADDRESS="0x0000000000000000000000000000000000000000"

forge script script/DeployBaseSepolia.s.sol --rpc-url "$rpc" --broadcast --non-interactive -vv
python3 script/fill_base_sepolia_deployment.py

python3 - "$rpc" <<'PY'
import json, subprocess, sys

rpc = sys.argv[1]
doc = json.load(open("deployments/base-sepolia.json"))
tx = doc["initializeTx"]
if not (isinstance(tx, str) and tx.startswith("0x") and len(tx) == 66):
    raise SystemExit(f"initializeTx was not filled: {tx}")

def call(address, sig, *args):
    cmd = ["cast", "call", address, sig, *args, "--rpc-url", rpc]
    return subprocess.check_output(cmd, text=True).strip()

hook = doc["hook"]
if int(hook, 16) & 0x3FFF != 0x1088:
    raise SystemExit(f"hook {hook} is missing the 0x1088 flags")
pool_id = doc["poolId"]
registered = call(hook, "isRegistered(bytes32)(bool)", pool_id)
if registered not in ("true", "0x1", "1"):
    raise SystemExit(f"pool is not registered: {registered}")
owner = call(hook, "owner()(address)").lower()
if owner != doc["owner"].lower():
    raise SystemExit(f"owner {owner} != {doc['owner']}")
stock = call(doc["testStock"], "name()(string)").strip('"')
usd = call(doc["testUsd"], "name()(string)").strip('"')
if stock != "SoFinance Test Stock" or usd != "SoFinance Test USD":
    raise SystemExit(f"unexpected token names: {stock!r} {usd!r}")
symbols = (
    call(doc["testStock"], "symbol()(string)").strip('"'),
    call(doc["testUsd"], "symbol()(string)").strip('"'),
)
if symbols != ("tSTOCK", "tUSDC"):
    raise SystemExit(f"unexpected symbols: {symbols}")
price = int(call(doc["oracle"], "price()(int256)").split()[0])
updated = int(call(doc["oracle"], "updatedAt()(uint256)").split()[0])
if price != 10_000_000_000 or updated == 0:
    raise SystemExit(f"mock print was not pushed: price {price} updatedAt {updated}")
vol = doc["volatilityOracle"]
book = doc["limitOrderBook"]
if int(call(vol, "owner()(address)"), 16) != int(doc["owner"], 16):
    raise SystemExit("volatility oracle owner is not the hook owner")
vol_text = call(vol, "getVolatility(bytes32)(uint24,uint40,bool)", pool_id).replace("(", " ").replace(")", " ").replace(",", " ")
vol_read = [token for token in vol_text.split() if not token.startswith("[")]
if vol_read[0] != "2000" or vol_read[-1].lower() != "false":
    raise SystemExit(f"seeded volatility was not stored: {vol_read}")
for label, addr in (("volatilityOracle", vol), ("limitOrderBook", book)):
    size = subprocess.check_output(["cast", "codesize", addr, "--rpc-url", rpc], text=True).strip()
    if size == "0":
        raise SystemExit(f"{label} {addr} has no code")
c0 = int(doc["poolKey"]["currency0"], 16)
c1 = int(doc["poolKey"]["currency1"], 16)
if not (c0 < c1 and doc["poolKey"]["fee"] == "0x800000" and doc["poolKey"]["hooks"].lower() == hook.lower()):
    raise SystemExit(f"pool key is not a sorted dynamic-fee hook pool: {doc['poolKey']}")
print("anvil rehearsal ok")
print("initializeTx", tx)
PY
