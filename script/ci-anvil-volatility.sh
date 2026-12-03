#!/usr/bin/env bash
# Deploy VolatilityOracle on a local Anvil node and submit one realized-volatility write.
# The keeper uses Anvil's unlocked dev account. This script does not read or print a private key.
# Chain id 31337 only. It does not touch a public network.
set -euo pipefail
cd "$(dirname "$0")/.."

port="${ANVIL_PORT:-18546}"
rpc="http://127.0.0.1:${port}"
pool_id="0x1111111111111111111111111111111111111111111111111111111111111111"
unlocked="0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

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

log=$(forge script script/DeployVolOracleAnvil.s.sol --rpc-url "$rpc" --broadcast -vv)
oracle=$(printf '%s\n' "$log" | grep -oE 'VolatilityOracle:?[[:space:]]+0x[0-9a-fA-F]{40}' | head -n 1 | grep -oE '0x[0-9a-fA-F]{40}')
if [[ -z "${oracle}" ]]; then
  echo "could not read the VolatilityOracle address" >&2
  printf '%s\n' "$log" >&2
  exit 1
fi

dry=$(python3 keeper/volatility_keeper.py --prices keeper/examples/prices.csv --dry-run --pool-id "$pool_id")
printf '%s\n' "$dry"
bps=$(printf '%s\n' "$dry" | sed -n 's/^volatility_bps=//p')
if [[ -z "${bps}" ]]; then
  echo "dry-run did not print volatility_bps" >&2
  exit 1
fi

python3 keeper/volatility_keeper.py \
  --prices keeper/examples/prices.csv \
  --rpc-url "$rpc" \
  --oracle "$oracle" \
  --pool-id "$pool_id" \
  --unlocked-address "$unlocked"

onchain=$(cast call "$oracle" "getVolatility(bytes32)(uint24,uint40,bool)" "$pool_id" --rpc-url "$rpc")
printf '%s\n' "$onchain"
got=$(printf '%s\n' "$onchain" | head -n 1 | awk '{print $1}')
if [[ "${got}" != "${bps}" ]]; then
  echo "on-chain volatility ${got} != dry-run ${bps}" >&2
  exit 1
fi
if ! printf '%s\n' "$onchain" | grep -qi 'false'; then
  echo "volatility read is stale" >&2
  exit 1
fi
echo "anvil volatility keeper ok: ${bps}"
