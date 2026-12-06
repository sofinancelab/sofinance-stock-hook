# Stock hours hook

A Uniswap v4 hook for tokenized-stock pools. Stock tokens (Coinbase "c" tokens on Base, xStocks, and the same shape of pool) trade all night and all weekend. The US stock they track is only priced during the NYSE regular session, 9:30–16:00 America/New_York. After the bell the oracle sits on the last print. Someone who knows the next open can trade against LPs at that stale price.

This hook makes that trade expensive. While the session is open and the feed is fresh, the pool charges its base trading fee. When the session is closed, it charges a higher trading fee. When the feed is stale or cannot be read, it charges the highest trading fee. LPs collect that trading fee for carrying the position. The hook does not move liquidity and it does not revert a swap because the oracle is down.

Built for [SoFinance](https://sofinancelab.xyz), a self-custodial same-stock LP tool. Intended for the ETHGlobal Agentic Markets Uniswap prize and the Base Stocks Maxxing hackathon. Public-network scripts run only on Base Sepolia, chain id 84532. A local Anvil script deploys to chain id 31337 for development. Nothing in this repo has been deployed.

## Submission history

The pre-hackathon base is commit `1762f354ba1ea108f8dda77ec95d4a9c22440f87` (2026-11-26 15:54 UTC), tag `pre-hackathon`. That tree is the NYSE-hours trading-fee hook, the New York clock, and the Base Sepolia deploy path.

ETHGlobal Agentic Markets Continuity ("Ship a Feature") starts at 2026-12-03 13:00 (UTC+8), which is 2026-12-03 05:00 UTC. Every commit after `1762f354` is after that kickoff. The first is `9e06323ff3b3763b20c619e7fb15f490688f0b57` (2026-12-03 05:19 UTC). Those commits add the realized-volatility oracle and keeper, market-hours limit orders, and the MCP server. The history is one line of small commits. It is not squashed.

The post-kickoff commits were written with Cursor's cloud agent (Grok). Git records the author as `Cursor Agent <cursoragent@cursor.com>` and a `Co-authored-by: sofinancelab <sofinancelab@gmail.com>` trailer. The initial commit `304f02c` is `Cursor <noreply@cursor.com>`. The pre-hackathon hook commits use the same Cursor Agent author. `forge test`, the keeper tests, the MCP tests, and the local Anvil demo were run on this tree.

## What an agent can do

Four pieces sit on the same hook:

1. **MCP market orders.** `mcp/server.py` is a stdio JSON-RPC server. An agent can read the pool, send a market swap, rest a limit order, cancel the remainder, or claim filled output. The server uses `cast`. It accepts an unlocked Anvil account or `MCP_PRIVATE_KEY`, and it refuses chain ids 1 and 8453.
2. **Market-hours limit orders.** A resting order fills only while the NYSE session is open and the price feed is fresh. A closed session or a stale oracle leaves the order untouched and the swap goes to the pool.
3. **Same-stock LP collecting trading fees.** Two tokenized issuers of one stock, `tTSLAx` and `tTSLA`, share a pool. A market swap fills any better resting order first. The rest trades in the pool, and LPs collect trading fees on that remainder.
4. **Dynamic fees and a keeper.** The trading fee is 0.30% while the session is open, 1% while it is closed, and 3% when the oracle is stale. A pool can also scale the open fee from realized volatility. `keeper/volatility_keeper.py` submits that number.

```bash
forge test
forge build --sizes
python3 keeper/test_volatility.py
python3 mcp/test_server.py
bash script/demo-agentic-markets.sh
```

`bash script/demo-agentic-markets.sh` boots local Anvil, deploys the hook, the volatility oracle, and the same-stock pool, runs the keeper, and drives two agents through the MCP server. It checks the closed 1% fee, the open priority fill, the higher volatility fee, and the stale 3% fee. It does not broadcast to a public network.

The server reads `MCP_RPC_URL` and `MCP_DEPLOYMENT`. That file is what `script/DeployAgentDemo.s.sol` or `DeployBaseSepolia` writes. Each tool call can name an unlocked account. `MCP_PRIVATE_KEY` is the fallback, and the server does not print it. Allowed chain ids are 31337 and 84532.

```bash
MCP_RPC_URL=http://127.0.0.1:18548 MCP_DEPLOYMENT=deployments/anvil-demo.json python3 mcp/server.py
```

## How a swap is priced

Fees are Uniswap units: hundredths of a bip. `3000` is 0.30%, `10000` is 1%, `100000` is 10%.

| Regime | When | Default fee |
| --- | --- | --- |
| Open | Regular session, feed newer than `staleAfter` | 0.30% (`3000`) |
| Closed | Session closed, feed newer than `closedStaleThreshold` | 1% (`10000`) |
| Stale | Session: feed older than that pool's `staleAfter`. Closed hours: feed older than `closedStaleThreshold`. Or the read failed | 3% (`30000`) |
| Ramping | Optional, and only after the close. A linear blend from the base fee up to the closed fee | off (`0` seconds) |

Staleness is split by session. During the regular session, a readable feed older than that pool's `staleAfter` charges the stale fee. While the session is closed, the pool charges the closed fee unless the feed is older than `closedStaleThreshold` (default four days, enough for a weekend plus a long holiday). Age equal to the threshold is still fresh. A failed read, an empty account, a non-positive price, a zero timestamp, a timestamp in the future, a Chainlink sequencer that is down or still inside its grace period, or a Pyth confidence interval that is too wide is always the stale fee, in either session.

Monday 09:30 is a regular session, so Friday's close (about 65 hours old) charges the stale fee at the open. Saturday and Sunday with that same print charge the closed fee, because 65 hours is inside four days.

An optional ramp (owner-set, default off, max 30 minutes) runs only after the close. It blends the base fee up toward the closed fee over that window. It does not run before the open. Before the open the oracle is still the prior close, and a lower fee would make that trade cheaper. It does not run on weekends or full holidays. The closed-hours staleness window applies during a ramp. A failed oracle read is still the stale fee during a ramp.

Every fee, both staleness thresholds, the ramp, and the oracle are set per pool by the hook owner. `staleAfter` is per pool so it can match that pool's feed. Bounds:

- `0 <= baseFee <= closedFee <= staleFee <= 100_000` (10%)
- `staleAfter` from 30 seconds to 14 days
- `closedStaleThreshold` from `staleAfter` through 14 days
- ramp from 0 to 30 minutes

The owner registers a pool with `configurePool` before `initialize`. `afterInitialize` reverts unless the caller is the hook owner and the pool was already registered, so a registered pool cannot be initialized at someone else's starting price. `setDefaults` only publishes a template. It is not copied onto a pool, and an unregistered id does not read `defaultOracle`. That id quotes the 10% ceiling and the stale regime, so a missing registration cannot quote a zero fee. Changing the template does not rewrite a pool that already has a config.

## Realized volatility

A pool with no volatility schedule keeps the table above. `configureVolatility` opts one registered pool in. The schedule is four numbers:

- `volatilityOracle`, an `IVolatilityOracle`. `address(0)` clears the schedule. The other three arguments must then be zero.
- `volFeeCap`, the open-session trading fee at or above `volHighBps`. It must satisfy `baseFee <= volFeeCap < staleFee`, so the scaled fee stays strictly below the stale trading fee.
- `volLowBps` and `volHighBps`, annualized realized volatility in basis points. `10_000` bps is 100%. This is not the Uniswap fee unit. `volHighBps` must be greater than `volLowBps`.

A suggested stock schedule is low `2_000` (20%), high `8_000` (80%), cap `10_000` (1.00%). On an open session with a fresh price and a fresh volatility read:

```
vol <= volLowBps   -> baseFee
vol >= volHighBps  -> volFeeCap
otherwise          -> baseFee + (volFeeCap - baseFee) * (vol - volLowBps) / (volHighBps - volLowBps)
```

While the session is closed, or during the post-close ramp, the trading fee is the greater of that scaled fee and the fee the clock would already charge. A calm print does not lower the closed trading fee. A hot print can raise it, up to `volFeeCap`.

If the volatility read is missing, reverts, returns a dirty word, or `isStale` is true, the pool charges its stale trading fee in every session, including the weekend. Age equal to the oracle's `maxStaleAge` is still fresh. The default window is one hour. A pool that has opted in and has not yet received a keeper write charges the stale trading fee. That is the same fail-closed rule as a price feed that cannot be read.

A stale price feed still wins. The hook does not call the volatility oracle on that path. LPs collect the trading fee through the normal Uniswap fee accounting. The hook does not take a fee of its own.

`VolatilityOracle` stores one keeper write per pool id: `volatilityBps` (`uint24`) and `updatedAt` (`uint40`). The owner authorizes keepers. A keeper may write one pool or a batch. A value above `100_000` bps (1000%) is rejected. Reads never revert. An unset pool returns `isStale = true`. Editing `configurePool` after a schedule is set keeps the schedule, and reverts if the new base or stale fee would leave `volFeeCap` outside `baseFee <= volFeeCap < staleFee`.

`keeper/` computes that bps figure from a price series and can submit it to a local Anvil node. See `keeper/README.md`. The keeper does not print a private key and does not broadcast to a public network.

## Market hours

`NyseTime` converts a unix timestamp to America/New_York without an external timezone oracle.

- Regular session: 9:30 inclusive through 16:00 exclusive.
- Early close: 13:00 exclusive, on days the owner marks as early.
- Weekends are closed. A weekend entry in the calendar is ignored.
- US daylight saving time, in force since 2007: the second Sunday in March at 02:00 local, through the first Sunday in November at 02:00 local. The offset is UTC−5 in standard time and UTC−4 in daylight time.
- Timestamps before 5 hours after the unix epoch, or after 9999-12-31, are treated as a closed Sunday. The swap does not revert.

The holiday seed covers 2026 and 2027 only. It stops at the end of 2027 (23 entries: full closes and the three early closes). There is no seed for 2028 or any later year. A date after 2027 is a normal trading day unless the owner sets it. Weekends are still closed. The owner can replace any date with `setHoliday` / `setHolidays`, and can restore the seed with `seedDefaultCalendar`. Day kinds are `0` normal, `1` closed, `2` early close. An early-close day ends at 13:00 exclusive.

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

`MockPriceOracle` is for tests and for a Base Sepolia deploy that does not have a live feed yet. It is not a price source. The deployer is its owner. `set`, `setRevert`, and `setBurnGas` revert for anyone else. A mock that starts empty makes every swap use the stale fee until the owner writes an observation.

The hook staticcalls the oracle with a 150,000 gas stipend and checks the return length. A revert, an out-of-gas feed, an empty account, a non-positive price, a zero timestamp, or a timestamp in the future all become the stale regime. The swap still clears.

## Architecture

```
swap
  -> PoolManager
       -> StockHoursHook.beforeSwap
            clock (NyseTime + holiday map)
            staticcall IPriceOracle
            fee = open | closed | ramp | stale
            if a volatility schedule is set and the price is fresh:
                staticcall IVolatilityOracle
                stale vol -> stale trading fee
                open -> scaled fee
                closed or ramp -> max(clock fee, scaled fee)
            updateDynamicLPFee when the fee changed
            if the regime is open and an opposite limit order is marketable:
                fill it through PoolManager custom accounting
            return fee | OVERRIDE_FEE_FLAG, and the fill delta when one happened
```

Callbacks, and only these two:

- `afterInitialize` reverts unless `sender` is the hook owner and the owner already registered that pool with `configurePool`, and it rejects a static-fee pool. It does not copy `defaultOracle`.
- `beforeSwap` returns the fee override for that swap. When the regime is open it can also return a delta that fills resting limit orders before the pool. The hook does not take a fee of its own. LPs collect trading fees on the amount that continues into the pool.

The address is mined so the lowest 14 bits are `AFTER_INITIALIZE | BEFORE_SWAP | BEFORE_SWAP_RETURNS_DELTA` (`0x1088`). `PoolKey.fee` must be `LPFeeLibrary.DYNAMIC_FEE_FLAG` (`0x800000`). The override flag is `0x400000`.

## Limit orders

`placeLimitOrder` pulls the input token into the hook and rests the order on one side of a registered pool. `cancelLimitOrder` returns the unfilled input to the owner. `claimLimitOrder` pays the filled output. A filled order stays until its owner claims.

A swap fills opposite orders only when the session is open and both the price feed and, if the pool uses one, the volatility feed are fresh. A closed session, a ramp, or a stale feed leaves every order resting and the swap goes to the pool at that regime's fee. During an open session the hook fills orders whose tick is better than or equal to the pool price, best tick first and first-in at a tick, up to eight orders. The swap pays the maker's tick, not the pool price. Whatever input is left continues into the pool, and LPs collect trading fees on that remainder. A limit fill itself does not charge the LP fee.

Zero amounts, an unregistered pool, a hook that is not this one, a native currency, and a cancel or claim from anyone but the owner all revert. The book holds at most 32 price levels and 32 orders on a level.

`bash script/ci-anvil-limit.sh` places an order from one contract and swaps from the deployer on a local Anvil node. It does not broadcast anywhere else.

`beforeSwap` also writes the fee into pool storage with `updateDynamicLPFee` when it changed, so `StateLibrary.getSlot0` matches the fee the next swap will charge. The value the swap actually charges is the override returned from the hook. The stored fee is for readers.

View functions, for a UI or an off-chain adapter:

- `isRegistered(poolId)` is true after `configurePool` has registered that id.
- `getPoolConfig(poolId)` returns the pool config. `staleAfter` is the per-feed open-session staleness threshold, set from that feed's heartbeat. `closedStaleThreshold` is the closed-hours age cap. `volEnabled` is false until `configureVolatility`. The volatility fields are zero when it is false.
- `configureVolatility(key, volatilityOracle, volFeeCap, volLowBps, volHighBps)` sets or clears that pool's schedule. The pool must already be registered.
- `quoteFee(poolId)` returns the regime and the fee at `block.timestamp`.
- `getStatus(poolId)` returns the regime, the fee, whether the session is open, whether the feed is stale, the New York date, and the oracle observation.
- `getStatusAt(poolId, timestamp)` uses `timestamp` for the clock and for the age of the feed. The oracle observation is the current one. A past timestamp does not replay a historical price. Age is `timestamp - updatedAt` when the observation is not after `timestamp`, and the maximum otherwise.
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
        bool volEnabled;
        address volatilityOracle;
        uint24 volFeeCap;
        uint24 volLowBps;
        uint24 volHighBps;
    }

    function isRegistered(bytes32 poolId) external view returns (bool);

    function getPoolConfig(bytes32 poolId) external view returns (PoolConfig memory config);

    function quoteFee(bytes32 poolId) external view returns (uint8 regime, uint24 fee);

    event PoolRegistered(bytes32 indexed poolId, address oracle);
    event FeeApplied(bytes32 indexed poolId, uint8 regime, bool feedStale);
    event RegimeChanged(bytes32 indexed poolId, uint8 previousRegime, uint8 newRegime, uint24 fee);
    event VolatilityConfigUpdated(
        bytes32 indexed poolId, address volatilityOracle, uint24 volFeeCap, uint24 volLowBps, uint24 volHighBps
    );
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

Events: `PoolRegistered`, `FeeApplied`, `RegimeChanged`, `VolatilityConfigUpdated`, `PoolInitialized`, `PoolConfigured`, `DefaultsUpdated`, `HolidaySet`, `OwnershipTransferStarted`, `OwnershipTransferred`.

`VolatilityConfigUpdated` is emitted when a pool's volatility schedule is set or cleared.

- `PoolRegistered` once per pool id, with the oracle registered for that pool.
- `FeeApplied` on every swap: pool, regime, and whether the feed is stale. The charged fee is the v4 `Swap` event's fee field. Whether the session is open is `describeClock`.
- `RegimeChanged` when the regime changes. The first observation reports previous regime `255`.
- `PoolInitialized`, `PoolConfigured`, `DefaultsUpdated`, `HolidaySet`, and the two ownership events.

Ownership is a two-step transfer. There is no renounce. Every owner setter emits an event. Fee timelock and per-change caps are listed in `DESIGN.md` and are not chosen here. The owner decides before mainnet.

## Gas

Two meters. They are not subtracted from each other.

**Same transaction.** `test_snapshot_swapGas_hookVsPlain` meters `PoolSwapTest.swap` with `vm.lastCallGas`. Setup is outside the metered region, in the same transaction, so the PoolManager, the hook, and the tokens are already warm. The repeat swap is warmer still. That is the optimistic number. Same liquidity, same 1:1 price, same exact-in size. Open regime, 0.30%, mock oracle, ramp off. The comparison pool is a static 0.30% pool with no hook. Protocol fee is zero. Pins are the optimized build. `forge coverage` turns the optimizer off, so those asserts are skipped and `snapshots/SwapTest.json` is not overwritten. `.gas-snapshot` is the metered total of that test, not one swap.

```bash
forge test --match-test test_snapshot_swapGas_hookVsPlain --gas-report
forge snapshot --match-test test_snapshot_swapGas_hookVsPlain --snap .gas-snapshot
```

Before is commit `04cf68cc`. After is this tree. The plain pool did not change. The hook path dropped the extra runtime slot, the wide `FeeApplied` event, the `oracle.code.length` check, and the March/November DST work on an ordinary session.

| | Before, same tx | After, same tx | Saved |
| --- | ---: | ---: | ---: |
| Hook, first swap (writes regime and fee) | 212,275 | 185,074 | 27,201 |
| Static fee, first swap | 143,207 | 143,207 | 0 |
| First-swap overhead | 69,068 | 41,867 | 27,201 |
| Hook, repeat swap | 164,173 | 154,067 | 10,106 |
| Static fee, repeat swap | 120,111 | 120,111 | 0 |
| Repeat overhead | 44,062 | 33,956 | 10,106 |

`updateDynamicLPFee` runs only when the quoted fee changed. That was already the case. It still runs on the first swap, on a regime change, on a post-close ramp step, on a step of the volatility scale, and on the first swap after the owner edits the fee of the current regime.

The no-oracle path checks one flag in the oracle's existing storage word and does not read the volatility schedule. While the regime is open it also checks whether the opposite limit book has an order. With an empty book that check is about 2,600 gas on both the first and the repeat swap. The plain pool is unchanged.

**Chainlink adapter, same transaction.** `test_snapshot_swapGas_chainlink` is the same meter with `ChainlinkOracleAdapter`: sequencer up, past the grace period, fresh equity print, open regime at 0.30%. The first swap writes the stored fee.

| | After, same tx |
| --- | ---: |
| Chainlink, first swap | 207,272 |
| Chainlink, repeat swap | 176,265 |
| Repeat overhead vs the mock hook | 22,198 |

**Volatility oracle, same transaction.** `test_snapshot_swapGas_volatility` is the same meter with a fresh `VolatilityOracle` and realized vol inside the linear span (fee 6,500). The comparison row is the same hook with no schedule, swapped in that test.

| | After, same tx |
| --- | ---: |
| Volatility, first swap | 196,726 |
| Volatility, repeat swap | 165,719 |
| Repeat overhead vs the no-oracle hook | 11,640 |

**Separate transactions.** Foundry 1.10's `vm.cool` marks a direct `SLOAD` cold and does not make the next external call cold, so it cannot measure this. `script/MeasureGas.s.sol` broadcasts each swap as its own Anvil transaction (chain id 31337 only). The router is the transaction target, so it starts warm. The PoolManager, hook, oracle, and tokens start cold. `gasUsed` is the receipt. Execution is `gasUsed` minus 21,000 and the calldata cost (4 per zero byte, 16 per non-zero byte).

`vm.warp` does not set the timestamp of a broadcast block. A node started at the wall clock mines those swaps in November 2026, months after the June `updatedAt`, and the receipts are regime Stale (3). Start Anvil before the open. The script then calls `evm_setNextBlockTimestamp` once, for Wed 17 Jun 2026 09:30 America/New_York. Foundry sends that RPC before the transactions. Anvil mines the first one at that open and may pack later ones into a block a few seconds later, still inside the session. Steady state is the second swap of each pool. `FeeApplied` on those receipts is regime Open (0) and the `Swap` fee is 3000.

```bash
anvil --timestamp 1781702000
forge script script/MeasureGas.s.sol --rpc-url anvil --broadcast
```

| | gasUsed | Execution |
| --- | ---: | ---: |
| Mock hook, first transaction | 182,560 | 158,548 |
| Mock hook, later transaction | 151,578 | 127,566 |
| Static fee, first transaction | 143,466 | 119,670 |
| Static fee, later transaction | 120,370 | 96,574 |
| Chainlink, first transaction | 204,746 | 180,734 |
| Chainlink, later transaction | 173,764 | 149,752 |

On that meter the later mock hook is 31,208 of `gasUsed` above the later static pool (30,992 of execution). The Chainlink later transaction is 173,764 `gasUsed`: 22,186 above the mock later transaction and 53,394 above the static later transaction.

Both forge figures include the test router. The separate-transaction table above is the previous Anvil meter and was not re-run. The same-transaction no-oracle path is about 2,600 gas higher because an open-session swap checks the limit book.

**Limit fill, same transaction.** `test_snapshot_swapGas_limitFill` is the same meter. One pool has a resting order at the pool price. The other pool's book is empty. Each swap spends 0.4 tokens. The order is large enough that both the first and the repeat swap fill against it. The empty-book rows match the no-oracle hook rows above.

| | After, same tx |
| --- | ---: |
| Limit fill, first swap | 220,457 |
| Empty book, first swap | 185,074 |
| First-swap overhead | 35,383 |
| Limit fill, repeat swap | 192,656 |
| Empty book, repeat swap | 154,067 |
| Repeat overhead | 38,589 |

The hook runtime is 20,341 bytes (`forge build --sizes` and `extcodesize` agree). The EIP-170 limit is 24,576 bytes, so 4,235 bytes remain. The matching code lives in `LimitOrderBook` (12,153 bytes) and the hook delegatecalls it.

## Tests

```bash
git submodule update --init --recursive
forge build
forge test
python3 keeper/test_volatility.py
python3 mcp/test_server.py
bash script/ci-anvil-volatility.sh
bash script/ci-anvil-limit.sh
bash script/demo-agentic-markets.sh
```

Foundry 1.0 or newer, Solidity 0.8.26, Cancun. `ffi` is off. The suite is fork-free: it deploys `PoolManager` in the test and swaps through it.

The tests cover regime transitions, both 2026 DST boundaries, the 2026 and 2027 holiday rules, a half-day early close, the closing ramp, a 2028 date that is still a trading day, staleness (including an oracle that reverts or burns the stipend, a Chainlink sequencer that is down or inside its grace period, and a Pyth confidence interval that is too wide), fee bounds, owner events, the two-step ownership transfer, `onlyPoolManager`, an oracle that tries to reenter, and a full swap. A higher fee returns strictly fewer tokens to the trader. Limit-order tests cover place, cancel, partial fill, full fill, and claim, including a closed session and a stale oracle that leave the order resting, and one account placing an order that another account's swap fills before the pool.

`forge script script/Demo.s.sol --tc Demo -vv` runs the same three regimes in memory and prints the fee and the amount out. It does not broadcast.

## Deploy

`DeployBaseSepolia`, `ConfigurePool`, and `InitializePool` revert unless the chain id is 84532. They use the official Uniswap v4 PoolManager on Base Sepolia, `0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408`, from the Base Sepolia row of the Uniswap v4 deployments page: <https://developers.uniswap.org/docs/protocols/v4/deployments>. The address is hardcoded. There is no environment override. No key in this repo is funded, and these commands are not meant to be run until one is. The tests do not broadcast to a public network.

`DeployBaseSepolia` opens the demo pool from the owner key. The broadcaster is the constructor owner. It calls `setDefaults`, deploys two test tokens, calls `configurePool`, deploys `VolatilityOracle`, authorizes the broadcaster as a keeper, calls `configureVolatility` (1% cap between 20% and 80% annualized) and stores a fresh 20% print, then calls `PoolManager.initialize` itself with `DYNAMIC_FEE_FLAG` (`0x800000`). `configurePool` has to come first: `afterInitialize` reverts `PoolNotRegistered` otherwise. A router or the PositionManager is `sender` inside `afterInitialize`, and that reverts `NotOwner`. No liquidity is added. When the script deploys the mock oracle, it pushes one test print after initialize. The hook has no other post-initialize setter. If `HOOK_OWNER` is a different address, `transferOwnership` is the last call. That address must `acceptOwnership` before it can change the pool. The pool already exists. Passing `HOOK_OWNER` as the constructor owner reverts `NotOwner` on `setDefaults`. The CREATE2 address is mined with the constructor owner, which is the broadcaster. The mined flags are `0x1088` (`afterInitialize`, `beforeSwap`, and `beforeSwapReturnDelta`). `LimitOrderBook` is linked into the hook, and its address is recorded in the deployment file.

There is no official tokenized-stock test token on Base Sepolia, and a 6-decimal test USD does not fit this 18-decimal 1:1 pool. The script deploys `SoFinance Test Stock` (`tSTOCK`) and `SoFinance Test USD` (`tUSDC`). Both names are test-only.

The script logs the hook, the PoolKey (`currency0`, `currency1`, `fee`, `tickSpacing`, `hooks`), and the PoolId. It writes `deployments/base-sepolia.json`. Forge does not hand the transaction hash back to the script, so after a broadcast run:

```bash
python3 script/fill_base_sepolia_deployment.py
```

That fills `initializeTx` from the `PoolManager.initialize` receipt and checks the log against the file. The file is local output. It is not a public deployment.

`ConfigurePool` and `InitializePool` are for a later pool. `InitializePool` also calls `PoolManager.initialize` from the owner key. Register that pool before initializing it.

Copy `.env.example` to `.env`.

| Variable | Used by |
| --- | --- |
| `PRIVATE_KEY` | Base Sepolia deploy, configure, initialize. A testnet key only. |
| `BASE_SEPOLIA_RPC_URL` | `forge script --rpc-url base_sepolia`. Default `https://sepolia.base.org`. |
| `HOOK_OWNER` | Optional. Defaults to the key's address, which stays the owner. A different address receives `transferOwnership` after the demo pool exists, and must call `acceptOwnership` before it can change the pool. |
| `ORACLE_ADDRESS` | Optional. An `IPriceOracle`. If unset, the Base Sepolia script deploys `MockPriceOracle` and pushes one test print after initialize. |
| `HOOK`, `CURRENCY0`, `CURRENCY1` | Configure and initialize. Currencies must already be sorted (`currency0 < currency1`). |
| `TICK_SPACING`, `SQRT_PRICE_X96` | Optional. Default spacing 60, price 1:1. |
| `BASE_FEE`, `CLOSED_FEE`, `STALE_FEE`, `STALE_AFTER`, `CLOSED_STALE_THRESHOLD`, `RAMP_SECONDS` | Optional. The defaults in the table above. `STALE_AFTER` should match the feed heartbeat (see above). `CLOSED_STALE_THRESHOLD` defaults to 345600 (4 days). |

Local Anvil (chain id 31337). The script uses Anvil's public default key and deploys a PoolManager, a mock oracle, and the mined hook:

```bash
anvil
forge script script/DeployAnvil.s.sol --rpc-url anvil --broadcast
```

Base Sepolia (chain id 84532) only, once a testnet key is funded:

```bash
forge script script/DeployBaseSepolia.s.sol --rpc-url base_sepolia --broadcast
python3 script/fill_base_sepolia_deployment.py
```

`ConfigurePool` and `InitializePool` are the same chain, for a pool other than the one `DeployBaseSepolia` just opened.

Local rehearsal of that demo pool, still not Base Sepolia. Anvil is started with chain id 84532 and the official PoolManager address is pointed at a local PoolManager. The signer is Anvil's public default account:

```bash
bash script/verify-base-sepolia-anvil.sh
```

`InitializePool` does not add liquidity. The hook is mined and deployed through the deterministic CREATE2 factory `0x4e59b44847b379578588920cA78FbF26c0B4956C`, which is what `forge script --broadcast` uses for a salted `new`. The broadcaster's address is not part of the hook address. The constructor arguments are the PoolManager and the owner. Mining against the broadcaster produces an address without the `0x1088` flags, and the constructor reverts `HookAddressNotValid`.

The tests do not broadcast to a public network. `test_factoryDeployHasHookFlags` deploys through that factory. `script/ci-anvil-deploy.sh` broadcasts `DeployAnvil` to a local Anvil node. `script/verify-base-sepolia-anvil.sh` rehearses the Base Sepolia demo pool on a local Anvil node. CI runs both. `script/MeasureGas.s.sol` is the separate-transaction gas measurement, also local Anvil only.

## Two-minute demo

1. State the problem in one sentence: the token trades tonight, the stock does not, and the oracle is still printing Friday's close.
2. Run `forge test --match-test test_swap_chargesRegimeFee -vv` or `forge script script/Demo.s.sol --tc Demo -vv`.
3. Point at the output. Each shot prints `pushed updatedAt` before the swap, so the open and closed shots are not left on an empty feed. Wednesday 17 June 2026 at 09:30, fresh feed: regime open, fee 3000. Thanksgiving, fresh print: regime closed, fee 10000. Saturday night, feed two hours old: still regime closed, fee 10000. The same Saturday with a five-day-old feed: regime stale, fee 30000. The same swap size, less out as the fee rises.
4. Show the last line: the oracle reverts and the swap still clears, at the stale fee.
5. Open `getStatus` and `RegimeChanged` in the source. The charged fee is also on the v4 `Swap` event. That is the read an agent or an MCP tool uses. No mainnet deploy in the demo.

## Decisions still open

- The 10% fee ceiling and the 0.30% / 1% / 3% defaults are starting points. The session window is one hour and the closed-hours window is four days.
- The ramp is off. Turn it on per pool only if a jump at the bell is a problem.
- Move `owner` to a multisig before a pool holds value. There is no renounce. Whether to add a fee timelock, a per-change cap, both, or neither is listed in `DESIGN.md`. The owner picks before mainnet.
- The price path does not look at how far the print moved. A halt, a split, or a bad print inside the staleness window still charges the base fee during the session, unless the pool has a volatility schedule. That schedule scales the trading fee from realized volatility. It does not read the price level. Pyth's confidence cap is the exception on that adapter: a too-wide interval is the stale fee.
- `MockPriceOracle` must be replaced with a Chainlink or Pyth adapter before anyone treats the fee as driven by a live print. On Base, the Chainlink adapter needs the L2 sequencer uptime feed and a grace period.
- The Base Sepolia PoolManager address is hardcoded from the Uniswap deployments page cited above. Check that page again before broadcasting, and change the constant if Uniswap has moved it.
- Public-network scripts stay on Base Sepolia. This tree has not been broadcast to a public network.

## Layout

```
src/StockHoursHook.sol            hook
src/libraries/LimitOrderBook.sol  resting limit orders
src/VolatilityOracle.sol          keeper-written realized volatility
keeper/                           off-chain realized-volatility keeper
mcp/                              stdio MCP server for agents
src/libraries/NyseTime.sol        New York clock and session
src/libraries/NyseHolidaySeed.sol 2026 and 2027 NYSE dates
src/oracles/                      Chainlink, Pyth, mock
script/                           Anvil, Base Sepolia, demo
test/                             clock, hook, volatility, oracles, swaps
```

Pinned dependencies, ABI-compatible with the v4 PoolManager deployed on Base Sepolia:

- `lib/v4-core` at `v4.0.0` (`e50237c43811bd9b526eff40f26772152a42daba`). Business Source License 1.1.
- `lib/v4-periphery` at `de15ed6da5400b3c877095ab05ff16bcda80385f`, for `BaseHook` and `HookMiner`. MIT.

The hook, the clock, the adapters, and the scripts are MIT. See `LICENSE`.

## License

MIT for the code in this repository. See `LICENSE`. Uniswap v4-core, which this project compiles against, is Business Source License 1.1.
