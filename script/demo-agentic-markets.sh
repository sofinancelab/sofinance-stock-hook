#!/usr/bin/env bash
# Two agents trade a same-stock pool through the MCP server on local Anvil.
# Chain id 31337 only. This does not broadcast to Base Sepolia or mainnet.
set -euo pipefail
cd "$(dirname "$0")/.."

port="${ANVIL_PORT:-18548}"
rpc="http://127.0.0.1:${port}"

# Saturday 20 Jun 2026 20:00 America/New_York. The session is closed.
anvil --port "$port" --chain-id 31337 --timestamp 1782000000 --silent &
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

forge script script/DeployAgentDemo.s.sol --rpc-url "$rpc" --broadcast --non-interactive -vv >/tmp/agent-demo-deploy.log
python3 - "$rpc" <<'PY'
import json, subprocess, sys
rpc = sys.argv[1]
doc = json.load(open("deployments/anvil-demo.json"))
book = doc["limitOrderBook"]
size = subprocess.check_output(["cast", "codesize", book, "--rpc-url", rpc], text=True).strip()
if size == "0":
    raise SystemExit(f"LimitOrderBook {book} has no code")
print("hook", doc["hook"])
print("pool", doc["poolId"])
print("book", book, "bytes", size)
PY

deployer=$(python3 -c 'import json; print(json.load(open("deployments/anvil-demo.json"))["deployer"])')
oracle=$(python3 -c 'import json; print(json.load(open("deployments/anvil-demo.json"))["volatilityOracle"])')
pool=$(python3 -c 'import json; print(json.load(open("deployments/anvil-demo.json"))["poolId"])')

python3 keeper/volatility_keeper.py \
  --prices keeper/examples/prices-calm.csv \
  --rpc-url "$rpc" \
  --oracle "$oracle" \
  --pool-id "$pool" \
  --unlocked-address "$deployer"

python3 mcp/demo_drive.py --rpc-url "$rpc" --deployment deployments/anvil-demo.json
