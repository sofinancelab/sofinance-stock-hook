#!/usr/bin/env bash
# Simulate script/DeployAnvil.s.sol against a local Anvil node and broadcast it.
# Forge sends the hook through the CREATE2 factory. Mining against the broadcaster
# reverts HookAddressNotValid here. This does not touch a public network.
set -euo pipefail
cd "$(dirname "$0")/.."

port="${ANVIL_PORT:-18545}"
rpc="http://127.0.0.1:${port}"

anvil --port "$port" --silent &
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

forge script script/DeployAnvil.s.sol --rpc-url "$rpc" --broadcast -vv
