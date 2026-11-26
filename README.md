# Stock hours hook

A Uniswap v4 hook for tokenized-stock pools. Stock tokens (Coinbase "c" tokens on Base, xStocks, and the same shape of pool) trade all night and all weekend. The US stock they track is only priced during the NYSE regular session, 9:30–16:00 America/New_York. After the bell the oracle sits on the last print. Someone who knows the next open can trade against LPs at that stale price.

This hook makes that trade expensive. While the session is open and the feed is fresh, the pool charges its base trading fee. When the session is closed, it charges a higher trading fee. When the feed is stale or cannot be read, it charges the highest trading fee. LPs collect that trading fee for carrying the position. The hook does not move liquidity and it does not revert a swap because the oracle is down.

Built for [SoFinance](https://sofinancelab.xyz), a self-custodial same-stock LP tool. Intended for the ETHGlobal Agentic Markets Uniswap prize and the Base Stocks Maxxing hackathon. Public-network scripts run only on Base Sepolia, chain id 84532. A local Anvil script deploys to chain id 31337 for development. Nothing in this repo has been deployed.

Keep this repository private until the owner decides otherwise.

## How a swap is priced

Fees are Uniswap units: hundredths of a bip. `3000` is 0.30%, `10000` is 1%, `100000` is 10%.

| Regime | When | Default fee |
| --- | --- | --- |
| Open | Regular session, feed newer than `staleAfter` | 0.30% (`3000`) |
| Closed | Session closed, feed newer than `closedStaleThreshold` | 1% (`10000`) |
| Stale | Session: feed older than that pool's `staleAfter`. Closed hours: feed older than `closedStaleThreshold`. Or the read failed | 3% (`30000`) |
| Ramping | Optional. A linear blend between the closed fee and the base fee in a window around the bell | off (`0` seconds) |

Staleness is split by session. During the regular session, a readable feed older than that pool's `staleAfter` charges the stale fee. While the session is closed, the pool charges the closed fee unless the feed is older than `closedStaleThreshold` (default four days, enough for a weekend plus a long holiday). Age equal to the threshold is still fresh. A failed read, an empty account, a non-positive price, a zero timestamp, a timestamp in the future, a Chainlink sequencer that is down or still inside its grace period, or a Pyth confidence interval that is too wide is always the stale fee, in either session.

Monday 09:30 is a regular session, so Friday's close (about 65 hours old) charges the stale fee at the open. Saturday and Sunday with that same print charge the closed fee, because 65 hours is inside four days.

An optional ramp (owner-set, default off, max 30 minutes) blends the fee across the open and the close. It does not run on weekends or full holidays. The closed-hours staleness window applies during a ramp. A failed oracle read is still the stale fee during a ramp.

Every fee, both staleness thresholds, the ramp, and the oracle are set per pool by the hook owner. `staleAfter` is per pool so it can match that pool's feed. Bounds:

- `0 <= baseFee <= closedFee <= staleFee <= 100_000` (10%)
- `staleAfter` from 30 seconds to 14 days
- `closedStaleThreshold` from `staleAfter` through 14 days
- ramp from 0 to 30 minutes

The owner registers a pool with `configurePool` before `initialize`. `afterInitialize` reverts for any pool that was not registered. `setDefaults` only publishes a template. It is not copied onto a pool, and an unregistered id does not read `defaultOracle`. That id quotes the 10% ceiling and the stale regime, so a missing registration cannot quote a zero fee. Changing the template does not rewrite a pool that already has a config.

## Market hours

`NyseTime` converts a unix timestamp to America/New_York without an external timezone oracle.

- Regular session: 9:30 inclusive through 16:00 exclusive.
- Early close: 13:00 exclusive, on days the owner marks as early.
- Weekends are closed. A weekend entry in the calendar is ignored.
- US daylight saving time, in force since 2007: the second Sunday in March at 02:00 local, through the first Sunday in November at 02:00 local. The offset is UTC−5 in standard time and UTC−4 in daylight time.
- Timestamps before 5 hours after the unix epoch, or after 9999-12-31, are treated as a closed Sunday. The swap does not revert.

The constructor seeds the NYSE holiday calendar for 2026 and 2027 only (23 entries: full closes and the three early closes). A later date is a normal trading day unless the owner sets it. Weekends are still closed. The owner can replace any date with `setHoliday` / `setHolidays`, and can restore the seed with `seedDefaultCalendar`. Day kinds are `0` normal, `1` closed, `2` early close. An early-close day ends at 13:00 exclusive.

`staleAfter` is only the regular-session window, and it is chosen per feed. Raising it above about 65 hours would charge the base fee at Monday's open against Friday's close. `closedStaleThreshold` does not affect that open. It only decides when a closed session stops charging the closed fee and starts charging the stale fee.

### Picking `staleAfter` from the feed heartbeat

Set `staleAfter` from the feed you register on that pool, not from a single global hour.

- Read the feed's heartbeat. `ChainlinkOracleAdapter.heartbeat` stores the value you passed for that feed. A Pyth feed is push-based: use the update cadence you will actually publish.
- Many Chainlink equity feeds heartbeat at 24 hours, and also update when the price moves by 0.5%. A feed can sit silent for the whole session when the move stays inside that band. An open-session window of one hour then charges the stale fee on a healthy feed.
- Set `staleAfter` to the heartbeat plus a short buffer (for example 15 minutes) so a print that lands on the heartbeat is still fresh. Keep it at or above 30 seconds and at or below 14 days.
- Set `closedStaleThreshold` at least as large as `staleAfter`. The four-day default still covers a weekend when `staleAfter` is 24 hours.
- The threshold is an age cap. It does not check the 0.5% deviation. A print inside the window is treated as fresh even if the stock has halted.

## Oracle

The hook reads `IPriceOracle.latestObservation()`, which returns a price and a timestamp. It does not use the price level, only that the price is positive and that the timestamp is recent. Two adapters implement it:

- `ChainlinkOracleAdapter` wraps AggregatorV3 `latestRoundData` and the L2 sequencer uptime feed. A non-positive answer, a zero timestamp, an incomplete round, or a reverting feed becomes `(0, 0)`. Sequencer answer `0` is up and `1` is down. Down, or a restart still inside the adapter's grace period (the second where elapsed time equals the grace period is still inside it), also becomes `(0, 0)`. The adapter stores that feed's heartbeat so the pool's `staleAfter` can be set from it.
- `PythOracleAdapter` wraps `getPriceUnsafe` for one price id, so an old publish time is returned instead of reverting. The hook applies the age threshold. The price returned to the hook is `price * 10^expo`, rounded toward zero. A negative exponent is applied by division. A confidence interval wider than the adapter's `maxConfBps` (basis points of `conf / price`; equality is still accepted) becomes `(0, 0)`.

`MockPriceOracle` is for tests and for a Base Sepolia deploy that does not have a live feed yet. It is not a price source. A mock that starts empty makes every swap use the stale fee until someone writes an observation.

The hook staticcalls the oracle with a 150,000 gas stipend and checks the return length. A revert, an out-of-gas feed, an empty account, a non-positive price, a zero timestamp, or a timestamp in the future all become the stale regime. The swap still clears.

## Architecture

```
swap
  -> PoolManager
       -> StockHoursHook.beforeSwap
            clock (NyseTime + holiday map)
            staticcall IPriceOracle
            fee = open | closed | ramp | stale
            updateDynamicLPFee when the fee changed
            return fee | OVERRIDE_FEE_FLAG
```

Callbacks, and only these two:

- `afterInitialize` reverts unless the owner already registered that pool with `configurePool`, and rejects a static-fee pool. It does not copy `defaultOracle`.
- `beforeSwap` returns the fee override for that swap. The delta is zero. The hook does not take a fee of its own. The trading fee is the pool's LP fee, so LPs collect it through the normal Uniswap fee accounting.

The address is mined so the lowest 14 bits are `AFTER_INITIALIZE | BEFORE_SWAP` (`0x1080`). `beforeSwap` does not return a delta, so that flag is not set. `PoolKey.fee` must be `LPFeeLibrary.DYNAMIC_FEE_FLAG` (`0x800000`). The override flag is `0x400000`.

`beforeSwap` also writes the fee into pool storage with `updateDynamicLPFee` when it changed, so `StateLibrary.getSlot0` matches the fee the next swap will charge. The value the swap actually charges is the override returned from the hook. The stored fee is for readers.

View functions, for a UI or an off-chain adapter:

- `isRegistered(poolId)` is true after `configurePool` has registered that id.
- `getPoolConfig(poolId)` returns the pool config. `staleAfter` is the per-feed open-session staleness threshold, set from that feed's heartbeat. `closedStaleThreshold` is the closed-hours age cap.
- `quoteFee(poolId)` returns the regime and the fee at `block.timestamp`.
- `getStatus(poolId)` and `getStatusAt(poolId, asOf)` return the regime, the fee, whether the session is open, whether the feed is stale, the New York date, and the oracle observation.
- `describeClock(timestamp)` returns the exchange clock with no ramp applied.

`PoolRegistered` is emitted once, when the owner registers a pool id. Later edits emit `PoolConfigured` and do not emit `PoolRegistered` again.

```solidity
/// @dev PoolId is bytes32 on the ABI. Regime is uint8: Open 0, Ramping 1, Closed 2, Stale 3.
interface IStockHoursHook {
    struct PoolConfig {
        uint24 baseFee;
        uint24 closedFee;
        uint24 staleFee;
        uint16 rampSeconds;
        uint32 staleAfter; // per-feed open-session staleness threshold, set from that feed's heartbeat
        uint32 closedStaleThreshold;
        bool exists;
        address oracle;
    }

    function isRegistered(bytes32 poolId) external view returns (bool);

    function getPoolConfig(bytes32 poolId) external view returns (PoolConfig memory config);

    function quoteFee(bytes32 poolId) external view returns (uint8 regime, uint24 fee);

    event PoolRegistered(bytes32 indexed poolId, address oracle);
    event PoolConfigured(
        bytes32 indexed poolId,
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 rampSeconds,
        address oracle
    );
}
```

Events:

- `PoolRegistered` once per pool id, with the oracle registered for that pool.
- `FeeApplied` on every swap: pool, regime, fee, whether the market is open, whether the feed is stale, oracle timestamp.
- `RegimeChanged` when the regime changes. The first observation reports previous regime `255`.
- `PoolInitialized`, `PoolConfigured`, `DefaultsUpdated`, `HolidaySet`, and the two ownership events.

Ownership is a two-step transfer. There is no renounce. Every owner setter emits an event. Fee timelock and per-change caps are listed in `DESIGN.md` and are not chosen here. The owner decides before mainnet.

## Gas

`test_snapshot_swapGas_hookVsPlain` meters one swap through `PoolSwapTest.swap` (`PoolManager.unlock` → `PoolManager.swap`). Setup is outside the metered region. Same liquidity, same 1:1 price, same exact-in size. The hook pool is in the open regime at 0.30%. The comparison pool is a static 0.30% pool with no hook. Protocol fee is zero. The oracle is the mock, and the ramp is off. The per-swap figures are locked in the test and written to `snapshots/SwapTest.json`. `.gas-snapshot` is the metered total of that test (all four swaps), not a single swap.

```bash
forge test --match-test test_snapshot_swapGas_hookVsPlain --gas-report
forge snapshot --match-test test_snapshot_swapGas_hookVsPlain --snap .gas-snapshot
```

| | Gas |
| --- | ---: |
| Hook, warm swap | 164,173 |
| Static fee, warm swap | 120,111 |
| Warm overhead | 44,062 |
| Hook, first swap (writes regime and fee) | 212,275 |
| Static fee, first swap | 143,207 |
| Cold overhead | 69,068 |

Both sides include the test router. A live Chainlink or Pyth staticcall costs more than the mock and was not measured on a fork. The hook runtime is 15,240 bytes, under the 24 KB limit.

## Tests

```bash
git submodule update --init --recursive
forge build
forge test
```

Foundry 1.0 or newer, Solidity 0.8.26, Cancun. `ffi` is off. The suite is fork-free: it deploys `PoolManager` in the test and swaps through it.

The tests cover regime transitions, both 2026 DST boundaries, the 2026 and 2027 holiday rules, a half-day early close, the closing ramp, a 2028 date that is still a trading day, staleness (including an oracle that reverts or burns the stipend, a Chainlink sequencer that is down or inside its grace period, and a Pyth confidence interval that is too wide), fee bounds, owner events, the two-step ownership transfer, `onlyPoolManager`, an oracle that tries to reenter, and a full swap. A higher fee returns strictly fewer tokens to the trader.

`forge script script/Demo.s.sol --tc Demo -vv` runs the same three regimes in memory and prints the fee and the amount out. It does not broadcast.

## Deploy

`DeployBaseSepolia`, `ConfigurePool`, and `InitializePool` revert unless the chain id is 84532. They use the official Uniswap v4 PoolManager on Base Sepolia, `0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408`, from the Base Sepolia row of the Uniswap v4 deployments page: <https://developers.uniswap.org/docs/protocols/v4/deployments>. The address is hardcoded. There is no environment override. No key in this repo is funded, and these commands are not meant to be run until one is. Nothing here is broadcast by the tests.

Register the pool with `ConfigurePool` before `InitializePool`. Initialize reverts with `PoolNotRegistered` otherwise.

Copy `.env.example` to `.env`.

| Variable | Used by |
| --- | --- |
| `PRIVATE_KEY` | Base Sepolia deploy, configure, initialize. A testnet key only. |
| `BASE_SEPOLIA_RPC_URL` | `forge script --rpc-url base_sepolia`. Default `https://sepolia.base.org`. |
| `HOOK_OWNER` | Optional. Defaults to the key's address. |
| `ORACLE_ADDRESS` | Optional. An `IPriceOracle`. If unset, the Base Sepolia script deploys `MockPriceOracle`. The mock starts empty, so a registered pool uses the stale fee until the script or the owner pushes an update. |
| `HOOK`, `CURRENCY0`, `CURRENCY1` | Configure and initialize. Currencies must already be sorted (`currency0 < currency1`). |
| `TICK_SPACING`, `SQRT_PRICE_X96` | Optional. Default spacing 60, price 1:1. |
| `BASE_FEE`, `CLOSED_FEE`, `STALE_FEE`, `STALE_AFTER`, `CLOSED_STALE_THRESHOLD`, `RAMP_SECONDS` | Optional. The defaults in the table above. `STALE_AFTER` should match the feed heartbeat (see above). `CLOSED_STALE_THRESHOLD` defaults to 345600 (4 days). |

Local Anvil (chain id 31337). The script uses Anvil's public default key and deploys a PoolManager, a mock oracle, and the mined hook:

```bash
anvil
forge script script/DeployAnvil.s.sol --rpc-url anvil --broadcast
```

Base Sepolia (chain id 84532) only:

```bash
forge script script/DeployBaseSepolia.s.sol --rpc-url base_sepolia --broadcast
forge script script/ConfigurePool.s.sol --rpc-url base_sepolia --broadcast
forge script script/InitializePool.s.sol --rpc-url base_sepolia --broadcast
```

`InitializePool` does not add liquidity. The hook address depends on the deployer, the PoolManager, and the owner, because those are constructor arguments to the CREATE2 salt. Mine and deploy from the same key.

## Two-minute demo

1. State the problem in one sentence: the token trades tonight, the stock does not, and the oracle is still printing Friday's close.
2. Run `forge test --match-test test_swap_chargesRegimeFee -vv` or `forge script script/Demo.s.sol --tc Demo -vv`.
3. Point at the output. Each shot prints `pushed updatedAt` before the swap, so the open and closed shots are not left on an empty feed. Wednesday 17 June 2026 at 09:30, fresh feed: regime open, fee 3000. Thanksgiving, fresh print: regime closed, fee 10000. Saturday night, feed two hours old: still regime closed, fee 10000. The same Saturday with a five-day-old feed: regime stale, fee 30000. The same swap size, less out as the fee rises.
4. Show the last line: the oracle reverts and the swap still clears, at the stale fee.
5. Open `getStatus` and `FeeApplied` in the source. That is the read an agent or an MCP tool uses. No mainnet deploy in the demo.

## Decisions still open

- The 10% fee ceiling and the 0.30% / 1% / 3% defaults are starting points. The session window is one hour and the closed-hours window is four days.
- The ramp is off. Turn it on per pool only if a jump at the bell is a problem.
- Move `owner` to a multisig before a pool holds value. There is no renounce. Whether to add a fee timelock, a per-change cap, both, or neither is listed in `DESIGN.md`. The owner picks before mainnet.
- The hook does not look at how far the print moved. A halt, a split, or a bad print inside the staleness window still charges the base fee during the session. Pyth's confidence cap is the exception on that adapter: a too-wide interval is the stale fee.
- `MockPriceOracle` must be replaced with a Chainlink or Pyth adapter before anyone treats the fee as driven by a live print. On Base, the Chainlink adapter needs the L2 sequencer uptime feed and a grace period.
- The Base Sepolia PoolManager address is hardcoded from the Uniswap deployments page cited above. Check that page again before broadcasting, and change the constant if Uniswap has moved it.
- This repository stays private until the owner changes that.

## Layout

```
src/StockHoursHook.sol            hook
src/libraries/NyseTime.sol        New York clock and session
src/libraries/NyseHolidaySeed.sol 2026 and 2027 NYSE dates
src/oracles/                      Chainlink, Pyth, mock
script/                           Anvil, Base Sepolia, demo
test/                             clock, hook, oracles, swaps
```

Pinned dependencies, ABI-compatible with the v4 PoolManager deployed on Base Sepolia:

- `lib/v4-core` at `v4.0.0` (`e50237c43811bd9b526eff40f26772152a42daba`). Business Source License 1.1.
- `lib/v4-periphery` at `de15ed6da5400b3c877095ab05ff16bcda80385f`, for `BaseHook` and `HookMiner`. MIT.

The hook, the clock, the adapters, and the scripts are MIT. See `LICENSE`.

## License

MIT for the code in this repository. See `LICENSE`. Uniswap v4-core, which this project compiles against, is Business Source License 1.1.
