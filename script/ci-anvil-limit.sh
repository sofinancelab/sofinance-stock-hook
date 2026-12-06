#!/usr/bin/env bash
# Match a resting limit order on a local Anvil node. Does not touch a public network.
set -euo pipefail
cd "$(dirname "$0")/.."

port="${ANVIL_PORT:-18547}"
rpc="http://127.0.0.1:${port}"

# Wednesday 17 Jun 2026 09:30 America/New_York. The node has to open inside the session.
anvil --port "$port" --timestamp 1781703000 --silent &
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

log=$(forge script script/LimitFillAnvil.s.sol --tc LimitFillAnvil --rpc-url "$rpc" --broadcast -vv)
printf '%s\n' "$log"
printf '%s\n' "$log" | grep -q "claimable 400000000000000"
printf '%s\n' "$log" | grep -q "runtime bytes 20341"
echo "anvil limit fill ok"
