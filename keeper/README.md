# Volatility keeper

Reads a local price series, computes annualized realized volatility in basis points, and can submit that number to `VolatilityOracle.updateVolatility` on a local Anvil node.

`10_000` bps is 100% annualized. That unit is not the Uniswap fee unit. The hook turns the number into a trading fee. LPs collect that trading fee.

The script uses the Python standard library only. A dry-run does not need a network, a key, or Foundry. A submit uses `cast` from the Foundry toolchain already used by this repo. Nothing here broadcasts to a public network.

## The number

Points are `(unix timestamp, price)`, sorted by time. A step with a zero or negative time delta is skipped. Log returns are `ln(price_now / price_prev)`. The estimator is the sample standard deviation of those returns (divide by `n - 1`), annualized with a 365-day year:

```
sigma = stdev * sqrt(31_536_000 / median_step_seconds)
bps   = round(sigma * 10_000)
```

`31_536_000` is `365 * 24 * 60 * 60`. The median step is the spacing of the series, so the same function covers a daily file and a shorter window. `--window N` keeps the last N prices. A result above `100_000` bps (1000%) is clamped to that maximum so the oracle accepts the write. The line `clamped=true` says that happened.

`CsvPriceFeed` reads `timestamp,price`. `SeriesPriceFeed` holds an in-memory series. A different feed implements `fetch() -> list[tuple[int, float]]` and passes that list to `realized_vol_bps`.

## Dry-run

From the repo root:

```bash
python3 keeper/volatility_keeper.py --prices keeper/examples/prices.csv --dry-run
```

The fixture alternates 100 and 110 once per day. The dry-run prints `volatility_bps=21026`.

```bash
python3 keeper/test_volatility.py
```

## Local Anvil

The shell script starts Anvil, deploys `VolatilityOracle`, authorizes Anvil's unlocked dev account, submits the fixture, and checks `getVolatility`. It does not read or print a private key.

```bash
bash script/ci-anvil-volatility.sh
```

To run the submit yourself after that deploy, keep Anvil up and use the unlocked account. The address below is Anvil's first dev account, not a key:

```bash
python3 keeper/volatility_keeper.py \
  --prices keeper/examples/prices.csv \
  --rpc-url http://127.0.0.1:18546 \
  --oracle 0xORACLE \
  --pool-id 0x1111111111111111111111111111111111111111111111111111111111111111 \
  --unlocked-address 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
```

The pool id must be the id the hook will read. The shell script uses the id above.

## A node that does not unlock accounts

Set `KEEPER_PRIVATE_KEY` in the environment. The process passes it to `cast` and does not print it. Do not put the key on the command line, in this file, or in the CSV. If `cast` echoes it, the script replaces it with `[redacted]` before printing. `--unlocked-address` wins when both are set, and the key is not sent.

```bash
KEEPER_PRIVATE_KEY=... python3 keeper/volatility_keeper.py \
  --prices keeper/examples/prices.csv \
  --rpc-url http://127.0.0.1:18546 \
  --oracle 0xORACLE \
  --pool-id 0x1111111111111111111111111111111111111111111111111111111111111111
```

Run the keeper more often than the oracle's `maxStaleAge` (default one hour). A missed write ages out, and the hook then charges the stale trading fee.
