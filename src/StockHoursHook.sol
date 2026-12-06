// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {IVolatilityOracle} from "./interfaces/IVolatilityOracle.sol";
import {LimitOrderBook} from "./libraries/LimitOrderBook.sol";
import {NyseHolidaySeed} from "./libraries/NyseHolidaySeed.sol";
import {NyseTime} from "./libraries/NyseTime.sol";

/// @title StockHoursHook
/// @notice Uniswap v4 dynamic-fee hook for tokenized-stock pools.
/// @dev While the NYSE regular session is open and the price feed is newer than `staleAfter`, the pool charges its
///      base trading fee. While the session is closed, it charges the closed trading fee unless the feed is older
///      than `closedStaleThreshold`. A feed that cannot be read is always the stale trading fee. A swap is never reverted
///      because the oracle is down.
///
///      A pool with no volatility oracle keeps those rules. When the owner sets one, a fresh realized-volatility
///      reading scales the open-session trading fee from the base fee up to `volFeeCap` (strictly below the stale
///      trading fee). While the session is closed or in the post-close ramp, the trading fee is the greater of that
///      scaled fee and the fee the clock would already charge, so the closed-session trading fee is never lowered.
///      A volatility read that is missing or stale charges the stale trading fee. LPs collect that trading fee.
///
///      A registered pool also accepts resting limit orders. While the regime is open, `beforeSwap` fills opposite
///      orders whose tick is better than or equal to the pool price, at the maker's tick, and the rest of the swap
///      continues into the pool. LPs collect trading fees on that remainder. A closed session, the post-close ramp,
///      or a stale price or volatility read does not fill resting orders.
///
///      Callbacks: `afterInitialize` (reject a pool the owner has not pre-registered) and `beforeSwap` (override the
///      LP fee, and optionally a custom-accounting delta for a limit fill). The fee override is
///      `fee | LPFeeLibrary.OVERRIDE_FEE_FLAG`, which PoolManager applies only on dynamic-fee pools. `staleAfter` is
///      stored per pool so it can match that pool's feed heartbeat.
contract StockHoursHook is BaseHook {
    using LimitOrderBook for LimitOrderBook.State;
    using LPFeeLibrary for uint24;
    using PoolIdLibrary for PoolKey;

    /// @notice Hundredths of a bip. 3_000 = 0.30%, 10_000 = 1%, 1_000_000 = 100%. Uniswap's own cap is 100%.
    uint24 public constant MAX_FEE = 100_000; // 10%
    uint32 public constant MIN_STALE_AFTER = 30;
    uint32 public constant MAX_STALE_AFTER = 14 days;
    uint16 public constant MAX_RAMP_SECONDS = 30 minutes;

    /// @dev Gas forwarded to the price oracle. A feed that runs away is treated as stale instead of failing the swap.
    uint256 public constant ORACLE_GAS_LIMIT = 150_000;

    /// @dev Gas forwarded to the volatility oracle. Unused gas is returned. A runaway call is the stale trading fee.
    uint256 public constant VOL_ORACLE_GAS_LIMIT = 50_000;

    /// @dev `RegimeChanged.previousRegime` uses this when the pool has not reported a regime yet.
    uint8 public constant NO_REGIME = 255;

    enum Regime {
        Open,
        Ramping,
        Closed,
        Stale
    }

    struct PoolConfig {
        uint24 baseFee;
        uint24 closedFee;
        uint24 staleFee;
        uint16 rampSeconds;
        /// @notice Per-feed open-session staleness threshold, in seconds. Set it from that feed's heartbeat.
        uint32 staleAfter;
        /// @notice Closed-hours age cap, in seconds. A readable feed older than this is stale while the session is closed.
        uint32 closedStaleThreshold;
        bool exists;
        address oracle;
        /// @notice True when this pool scales its trading fee from realized volatility.
        bool volEnabled;
        address volatilityOracle;
        /// @notice Open-session trading fee at or above `volHighBps`. Strictly below `staleFee`.
        uint24 volFeeCap;
        /// @notice Annualized volatility, in basis points, at or below which the open fee stays `baseFee`.
        uint24 volLowBps;
        /// @notice Annualized volatility, in basis points, at or above which the open fee is `volFeeCap`.
        uint24 volHighBps;
    }

    /// @dev Slot 0 holds the fee template plus the last quoted fee and regime. Those two used to sit in
    ///      their own mapping. `regimePlusOne` is 0 until the first swap, then `regime + 1`.
    ///      `getPoolConfig` does not return `lastFee` or `regimePlusOne`.
    ///      `volEnabled` shares the oracle's slot. The schedule itself lives in `_volConfigs`, so a pool
    ///      that has not opted in does not pay an extra storage read on the swap path.
    struct PoolStorage {
        uint24 baseFee;
        uint24 closedFee;
        uint24 staleFee;
        uint16 rampSeconds;
        uint32 staleAfter;
        uint32 closedStaleThreshold;
        bool exists;
        uint24 lastFee;
        uint8 regimePlusOne;
        address oracle;
        bool volEnabled;
    }

    /// @dev One slot: the oracle address plus the fee schedule. Loaded only when `volEnabled` is set.
    struct VolConfig {
        address oracle;
        uint24 volFeeCap;
        uint24 volLowBps;
        uint24 volHighBps;
    }

    /// @notice Clock plus the fee a swap at `asOf` would be charged. Built for indexers and a later MCP tool.
    struct Status {
        Regime regime;
        uint24 fee;
        bool marketOpen;
        bool inRamp;
        bool feedStale;
        bool tradingDay;
        bool earlyClose;
        bool oracleOk;
        uint8 dayKind;
        uint8 weekday;
        bool isDst;
        uint32 nyDate;
        uint32 secondsSinceMidnight;
        uint32 sessionOpen;
        uint32 sessionClose;
        int256 oraclePrice;
        uint256 oracleUpdatedAt;
        uint256 oracleAge;
        uint32 closedStaleThreshold;
        /// @notice True when the pool has a volatility schedule. The oracle is not read when `feedStale` is already set.
        bool volEnabled;
        /// @notice True when the price feed was usable and the volatility read was missing or stale.
        bool volStale;
        /// @notice Annualized volatility in basis points from the last read. 0 when the pool has no schedule or the read failed.
        uint24 volatilityBps;
    }

    /// @notice Published open-session fee template. Not applied to a pool. 0.30%.
    uint24 public defaultBaseFee = 3_000;
    /// @notice Published closed-session fee template. Not applied to a pool. 1%.
    uint24 public defaultClosedFee = 10_000;
    /// @notice Published stale-feed fee template. Not applied to a pool. 3%.
    uint24 public defaultStaleFee = 30_000;
    /// @notice Published open-session age template. Not applied to a pool. One hour.
    uint32 public defaultStaleAfter = 1 hours;
    /// @notice Published closed-hours age template. Not applied to a pool. Four days.
    uint32 public defaultClosedStaleThreshold = 4 days;
    /// @notice Published ramp template in seconds. Not applied to a pool.
    uint16 public defaultRampSeconds;
    /// @notice Published oracle template. Not read for an unregistered pool and not copied on initialize.
    address public defaultOracle;

    address public owner;
    address public pendingOwner;

    mapping(PoolId id => PoolStorage config) internal _configs;
    mapping(PoolId id => VolConfig config) internal _volConfigs;
    mapping(uint32 yyyymmdd => uint8 kind) public dayKindOf;
    /// @dev Appended so the fee word and the oracle word stay where they are.
    LimitOrderBook.State internal _book;

    event PoolInitialized(PoolId indexed poolId);
    /// @notice Emitted when a pool id is registered for the first time. `oracle` is the feed for that pool.
    event PoolRegistered(PoolId indexed poolId, address oracle);
    event PoolConfigured(
        PoolId indexed poolId,
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 rampSeconds,
        address oracle
    );
    event DefaultsUpdated(
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 rampSeconds,
        address oracle
    );
    event HolidaySet(uint32 indexed yyyymmdd, uint8 kind);
    /// @notice Emitted on every swap. The charged fee is the v4 `Swap` event's fee field.
    ///         `marketOpen` is omitted: it is false for Closed and Ramping, and the clock is `describeClock`.
    event FeeApplied(PoolId indexed poolId, uint8 regime, bool feedStale);
    /// @notice Emitted when the charged regime changes. `previousRegime == NO_REGIME` on the first observation.
    event RegimeChanged(PoolId indexed poolId, uint8 previousRegime, uint8 newRegime, uint24 fee);
    /// @notice Volatility schedule for one pool. A zero oracle clears it and the pool keeps the clock-only trading fee.
    event VolatilityConfigUpdated(
        PoolId indexed poolId, address volatilityOracle, uint24 volFeeCap, uint24 volLowBps, uint24 volHighBps
    );
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error ZeroAddress();
    error FeeOutOfBounds();
    error FeeOrderInvalid();
    error StaleAfterOutOfBounds();
    error RampTooLong();
    error InvalidDayKind();
    error InvalidDate();
    error ArrayLengthMismatch();
    error HookMismatch();
    error NotDynamicFeePool();
    /// @notice `initialize` was called for a pool the owner has not passed to `configurePool`.
    error PoolNotRegistered();
    /// @notice `volFeeCap` is below the base trading fee or is not strictly below the stale trading fee.
    error VolFeeOutOfBounds();
    /// @notice The volatility schedule has no span, or a clear was sent with a non-zero schedule.
    error VolScheduleInvalid();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(IPoolManager manager_, address owner_) BaseHook(manager_) {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        _seedCalendar();
        emit OwnershipTransferred(address(0), owner_);
    }

    /// @inheritdoc BaseHook
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ----------------------------------------------- Admin -----------------------------------------------

    function transferOwnership(address nextOwner) external onlyOwner {
        if (nextOwner == address(0)) revert ZeroAddress();
        pendingOwner = nextOwner;
        emit OwnershipTransferStarted(owner, nextOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Publish the fee template. Does not register a pool, and is not copied on `initialize`.
    function setDefaults(
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 rampSeconds,
        address oracle
    ) external onlyOwner {
        _validateFees(baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, rampSeconds);
        defaultBaseFee = baseFee;
        defaultClosedFee = closedFee;
        defaultStaleFee = staleFee;
        defaultStaleAfter = staleAfter;
        defaultClosedStaleThreshold = closedStaleThreshold;
        defaultRampSeconds = rampSeconds;
        defaultOracle = oracle;
        emit DefaultsUpdated(baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, rampSeconds, oracle);
    }

    /// @notice Set one pool's fees, staleness threshold, ramp, and oracle. Callable before or after initialization.
    function configurePool(
        PoolKey calldata key,
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 rampSeconds,
        address oracle
    ) external onlyOwner {
        if (address(key.hooks) != address(this)) revert HookMismatch();
        _validateFees(baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, rampSeconds);
        _writeConfig(key.toId(), baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, rampSeconds, oracle);
    }

    /// @notice Set or clear one pool's realized-volatility trading fee.
    /// @dev `volatilityOracle == address(0)` clears the schedule. The other arguments must then be zero.
    ///      Otherwise `baseFee <= volFeeCap < staleFee` and `volHighBps > volLowBps`. Volatility is annualized
    ///      basis points (10_000 bps is 100%), not the Uniswap fee unit. The pool must already be registered.
    ///      Clearing or replacing the schedule does not change the price oracle or the clock fees.
    function configureVolatility(
        PoolKey calldata key,
        address volatilityOracle,
        uint24 volFeeCap,
        uint24 volLowBps,
        uint24 volHighBps
    ) external onlyOwner {
        if (address(key.hooks) != address(this)) revert HookMismatch();
        PoolId id = key.toId();
        PoolStorage storage cfg = _configs[id];
        if (!cfg.exists) revert PoolNotRegistered();

        if (volatilityOracle == address(0)) {
            if (volFeeCap != 0 || volLowBps != 0 || volHighBps != 0) revert VolScheduleInvalid();
            cfg.volEnabled = false;
            delete _volConfigs[id];
            emit VolatilityConfigUpdated(id, address(0), 0, 0, 0);
            return;
        }

        if (volFeeCap < cfg.baseFee || volFeeCap >= cfg.staleFee) revert VolFeeOutOfBounds();
        if (volHighBps <= volLowBps) revert VolScheduleInvalid();

        cfg.volEnabled = true;
        _volConfigs[id] =
            VolConfig({oracle: volatilityOracle, volFeeCap: volFeeCap, volLowBps: volLowBps, volHighBps: volHighBps});
        emit VolatilityConfigUpdated(id, volatilityOracle, volFeeCap, volLowBps, volHighBps);
    }

    /// @notice `kind` is 0 (normal session), 1 (closed all day), or 2 (early close at 13:00 America/New_York).
    function setHoliday(uint32 yyyymmdd, uint8 kind) external onlyOwner {
        _setHoliday(yyyymmdd, kind);
    }

    function setHolidays(uint32[] calldata dates, uint8[] calldata kinds) external onlyOwner {
        if (dates.length != kinds.length) revert ArrayLengthMismatch();
        uint256 length = dates.length;
        for (uint256 i; i < length; ++i) {
            _setHoliday(dates[i], kinds[i]);
        }
    }

    /// @notice Rewrite the 2026 and 2027 NYSE dates. Entries the owner added for other dates are left in place.
    function seedDefaultCalendar() external onlyOwner {
        _seedCalendar();
    }

    // ----------------------------------------------- Views -----------------------------------------------

    /// @notice Registration and fee config for `id`.
    /// @return config `staleAfter` is the per-feed open-session staleness threshold (set from that feed's heartbeat).
    ///         `closedStaleThreshold` is the closed-hours age cap. `exists` is false until `configurePool`.
    function getPoolConfig(PoolId id) external view returns (PoolConfig memory config) {
        PoolStorage storage stored = _configs[id];
        config.baseFee = stored.baseFee;
        config.closedFee = stored.closedFee;
        config.staleFee = stored.staleFee;
        config.rampSeconds = stored.rampSeconds;
        config.staleAfter = stored.staleAfter;
        config.closedStaleThreshold = stored.closedStaleThreshold;
        config.exists = stored.exists;
        config.oracle = stored.oracle;
        config.volEnabled = stored.volEnabled;
        if (!stored.volEnabled) return config;
        VolConfig storage vol = _volConfigs[id];
        config.volatilityOracle = vol.oracle;
        config.volFeeCap = vol.volFeeCap;
        config.volLowBps = vol.volLowBps;
        config.volHighBps = vol.volHighBps;
    }

    /// @notice True once the owner has registered `id` with `configurePool`.
    function isRegistered(PoolId id) external view returns (bool) {
        return _configs[id].exists;
    }

    /// @notice Regime and trading fee a swap in this block would be charged.
    function quoteFee(PoolId id) external view returns (Regime regime, uint24 fee) {
        Status memory status = _quote(id, block.timestamp);
        return (status.regime, status.fee);
    }

    function getStatus(PoolId id) external view returns (Status memory) {
        return _quote(id, block.timestamp);
    }

    /// @notice Same clock and fee rules as `getStatus`, evaluated at `timestamp`.
    /// @dev The oracle observation is the current one. A past `timestamp` does not replay a historical price.
    ///      Age is `timestamp - updatedAt` when `updatedAt` is at or before `timestamp`, and the maximum otherwise.
    function getStatusAt(PoolId id, uint256 timestamp) external view returns (Status memory) {
        return _quote(id, timestamp);
    }

    /// @notice NYSE clock at `timestamp`, independent of any pool. Ramp is a per-pool setting and is not applied here.
    function describeClock(uint256 timestamp)
        external
        view
        returns (
            uint32 nyDate,
            uint8 weekday,
            uint32 secondsSinceMidnight,
            bool isDst,
            uint8 dayKind,
            bool tradingDay,
            bool marketOpen,
            bool earlyClose,
            uint32 sessionOpen,
            uint32 sessionClose
        )
    {
        NyseTime.NyStamp memory ny = NyseTime.toNewYork(timestamp);
        uint8 kind = _dayKind(ny);
        NyseTime.Session memory session = NyseTime.assess(ny, kind, 0);
        return (
            ny.yyyymmdd,
            ny.weekday,
            ny.secondsSinceMidnight,
            ny.isDst,
            kind,
            session.tradingDay,
            session.marketOpen,
            session.earlyClose,
            session.openAt,
            session.closeAt
        );
    }

    // ----------------------------------------------- Hooks -----------------------------------------------

    /// @dev Reverts unless `sender` is the owner and `configurePool` already registered this pool.
    ///      The published defaults, including `defaultOracle`, are not copied onto an unregistered pool.
    ///      Anyone else initializing a registered pool could pick the starting price.
    function _afterInitialize(address sender, PoolKey calldata key, uint160, int24) internal override returns (bytes4) {
        if (sender != owner) revert NotOwner();
        if (!key.fee.isDynamicFee()) revert NotDynamicFeePool();
        PoolId id = key.toId();
        if (!_configs[id].exists) revert PoolNotRegistered();
        emit PoolInitialized(id);
        return BaseHook.afterInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        Status memory status = _quote(id, block.timestamp);
        _recordRuntime(id, key, status);
        emit FeeApplied(id, uint8(status.regime), status.feedStale);
        BeforeSwapDelta delta;
        // Open is the only regime with a fresh price during the session. Closed, ramp, and stale fall through.
        if (status.regime == Regime.Open && _book.hasResting(id, !params.zeroForOne)) {
            delta = _book.fillResting(poolManager, key, params);
        }
        return (BaseHook.beforeSwap.selector, delta, status.fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    // -------------------------------------------- Limit orders -------------------------------------------

    /// @notice Rest a limit order. `zeroForOne` sells token0 for token1. The tick is the maker's price.
    ///         The input tokens move to the hook. Filled output is paid by `claimLimitOrder`.
    function placeLimitOrder(PoolKey calldata key, bool zeroForOne, int24 tick, uint128 amount)
        external
        returns (uint256 orderId)
    {
        if (address(key.hooks) != address(this)) revert HookMismatch();
        if (!_configs[key.toId()].exists) revert PoolNotRegistered();
        orderId = _book.place(key, msg.sender, zeroForOne, tick, amount);
    }

    /// @notice Return the unfilled input to the maker. Claimable output is left in place.
    function cancelLimitOrder(PoolKey calldata key, uint256 orderId) external returns (uint128 inputReturned) {
        if (address(key.hooks) != address(this)) revert HookMismatch();
        inputReturned = _book.cancel(key, orderId, msg.sender);
    }

    /// @notice Pay the maker the output filled so far.
    function claimLimitOrder(PoolKey calldata key, uint256 orderId) external returns (uint128 outputAmount) {
        if (address(key.hooks) != address(this)) revert HookMismatch();
        outputAmount = _book.claim(key, orderId, msg.sender);
    }

    function getLimitOrder(uint256 orderId)
        external
        view
        returns (
            address maker,
            PoolId poolId,
            int24 tick,
            bool zeroForOne,
            bool live,
            uint128 inputRemaining,
            uint128 outputClaimable
        )
    {
        return _book.getOrder(orderId);
    }

    function bestLimitTick(PoolId id, bool zeroForOne) external view returns (bool active, int24 tick) {
        return _book.bestTick(id, zeroForOne);
    }

    // ---------------------------------------------- Internal ---------------------------------------------

    function _quote(PoolId id, uint256 asOf) internal view returns (Status memory status) {
        PoolStorage memory cfg = _configs[id];
        _fillClock(status, asOf, cfg.exists ? cfg.rampSeconds : 0);

        // An unregistered id does not fall back to `defaultOracle`.
        (int256 price, uint256 updatedAt, bool ok) = _readOracle(cfg.exists ? cfg.oracle : address(0));
        status.oracleOk = ok;
        status.oraclePrice = ok ? price : int256(0);
        status.oracleUpdatedAt = ok ? updatedAt : 0;
        status.oracleAge = ok && updatedAt <= asOf ? asOf - updatedAt : type(uint256).max;
        status.closedStaleThreshold = cfg.exists ? cfg.closedStaleThreshold : 0;
        (status.regime, status.fee, status.feedStale) = _selectFee(cfg, status, !ok || updatedAt > asOf);
        // Price-feed failure already charges the stale trading fee. Skip the second oracle.
        status.volEnabled = cfg.volEnabled;
        if (cfg.volEnabled && !status.feedStale) _applyVolatility(id, cfg, status);
    }

    function _fillClock(Status memory status, uint256 asOf, uint16 ramp) internal view {
        NyseTime.NyStamp memory ny = NyseTime.toNewYork(asOf);
        uint8 kind = _dayKind(ny);
        NyseTime.Session memory session = NyseTime.assess(ny, kind, ramp);
        status.dayKind = kind;
        status.weekday = ny.weekday;
        status.isDst = ny.isDst;
        status.nyDate = ny.yyyymmdd;
        status.secondsSinceMidnight = ny.secondsSinceMidnight;
        status.sessionOpen = session.openAt;
        status.sessionClose = session.closeAt;
        status.tradingDay = session.tradingDay;
        status.earlyClose = session.earlyClose;
        status.marketOpen = session.marketOpen;
        status.inRamp = session.inPostCloseRamp;
    }

    /// @dev A failed read is stale in every session. A readable feed uses `staleAfter` while the market is
    ///      open and `closedStaleThreshold` otherwise. Age equal to the threshold is still fresh.
    function _selectFee(PoolStorage memory cfg, Status memory status, bool invalid)
        internal
        pure
        returns (Regime regime, uint24 fee, bool feedStale)
    {
        uint32 limit = status.marketOpen ? cfg.staleAfter : cfg.closedStaleThreshold;
        bool agedOut = cfg.exists && status.oracleAge > limit;
        if (!cfg.exists) return (Regime.Stale, MAX_FEE, true);
        if (invalid || agedOut) return (Regime.Stale, cfg.staleFee, true);

        if (status.marketOpen) return (Regime.Open, cfg.baseFee, false);
        // The ramp runs only after the close. Before the open the print is still the prior close.
        if (status.inRamp) {
            uint256 elapsed = uint256(status.secondsSinceMidnight) - uint256(status.sessionClose);
            return (Regime.Ramping, _lerp(cfg.baseFee, cfg.closedFee, elapsed, cfg.rampSeconds), false);
        }
        return (Regime.Closed, cfg.closedFee, false);
    }

    /// @dev The override is what this swap charges. `updateDynamicLPFee` runs only when that fee changed:
    ///      a regime change, a step of the post-close ramp, or the first swap after the owner edits the
    ///      fee of the current regime. An unchanged fee does not call the manager.
    function _recordRuntime(PoolId id, PoolKey calldata key, Status memory status) internal {
        PoolStorage storage stored = _configs[id];
        uint8 current = uint8(status.regime);
        uint8 previous = stored.regimePlusOne == 0 ? NO_REGIME : stored.regimePlusOne - 1;
        bool regimeChanged = previous != current;
        bool feeChanged = stored.lastFee != status.fee;

        if (feeChanged) poolManager.updateDynamicLPFee(key, status.fee);
        if (feeChanged) stored.lastFee = status.fee;
        if (regimeChanged) {
            stored.regimePlusOne = current + 1;
            emit RegimeChanged(id, previous, current, status.fee);
        }
    }

    /// @dev A static call with a gas stipend. Short or failed return data is a stale feed.
    ///      `try/catch` is not used: a successful call that returns too few bytes reverts during ABI
    ///      decoding, and that revert is not catchable.
    function _readOracle(address oracle) internal view returns (int256 price, uint256 updatedAt, bool ok) {
        (bool success, bytes memory data) =
            oracle.staticcall{gas: ORACLE_GAS_LIMIT}(abi.encodeCall(IPriceOracle.latestObservation, ()));
        if (!success || data.length < 64) return (0, 0, false);
        assembly ("memory-safe") {
            price := mload(add(data, 32))
            updatedAt := mload(add(data, 64))
        }
        if (price <= 0 || updatedAt == 0) return (0, 0, false);
        ok = true;
    }

    /// @dev A missing or stale volatility read charges `staleFee`. A fresh read scales the open trading fee from
    ///      `baseFee` to `volFeeCap`. Closed hours and the post-close ramp keep the higher of that and the clock fee.
    function _applyVolatility(PoolId id, PoolStorage memory cfg, Status memory status) internal view {
        VolConfig memory vol = _volConfigs[id];
        (uint24 volBps, bool volStale) = _readVolatility(vol.oracle, id);
        status.volatilityBps = volBps;
        if (volStale) {
            status.volStale = true;
            status.regime = Regime.Stale;
            status.fee = cfg.staleFee;
            return;
        }
        uint24 scaled = _scaleVolFee(cfg.baseFee, vol.volFeeCap, vol.volLowBps, vol.volHighBps, volBps);
        if (status.marketOpen) {
            status.fee = scaled;
            return;
        }
        if (scaled > status.fee) status.fee = scaled;
    }

    /// @dev A static call with a gas stipend. Short or failed return data, a dirty word, a zero timestamp,
    ///      a future timestamp, or `isStale` all count as stale. The stored bps is returned when it fits.
    function _readVolatility(address oracle, PoolId id) internal view returns (uint24 volatilityBps, bool isStale) {
        if (oracle == address(0)) return (0, true);
        (bool success, bytes memory data) =
            oracle.staticcall{gas: VOL_ORACLE_GAS_LIMIT}(abi.encodeCall(IVolatilityOracle.getVolatility, (id)));
        if (!success || data.length < 96) return (0, true);
        uint256 rawBps;
        uint256 updatedAt;
        uint256 staleWord;
        assembly ("memory-safe") {
            rawBps := mload(add(data, 32))
            updatedAt := mload(add(data, 64))
            staleWord := mload(add(data, 96))
        }
        if (rawBps > type(uint24).max || updatedAt > type(uint40).max) return (0, true);
        volatilityBps = uint24(rawBps);
        if (updatedAt == 0 || updatedAt > block.timestamp || staleWord != 0) return (volatilityBps, true);
    }

    /// @dev Linear from `baseFee` at `low` to `cap` at `high`. Broken schedules return `baseFee` and do not revert.
    function _scaleVolFee(uint24 baseFee, uint24 cap, uint24 low, uint24 high, uint24 vol)
        internal
        pure
        returns (uint24)
    {
        if (high <= low || cap <= baseFee || vol <= low) return baseFee;
        if (vol >= high) return cap;
        uint256 span = uint256(high) - uint256(low);
        uint256 rise = uint256(cap) - uint256(baseFee);
        return uint24(uint256(baseFee) + (rise * (uint256(vol) - uint256(low))) / span);
    }

    function _dayKind(NyseTime.NyStamp memory ny) internal view returns (uint8) {
        if (ny.weekday == 0 || ny.weekday == 6) return NyseTime.DAY_NORMAL;
        return dayKindOf[ny.yyyymmdd];
    }

    function _writeConfig(
        PoolId id,
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 rampSeconds,
        address oracle
    ) internal {
        PoolStorage storage cfg = _configs[id];
        if (!cfg.exists) emit PoolRegistered(id, oracle);
        cfg.baseFee = baseFee;
        cfg.closedFee = closedFee;
        cfg.staleFee = staleFee;
        cfg.rampSeconds = rampSeconds;
        cfg.staleAfter = staleAfter;
        cfg.closedStaleThreshold = closedStaleThreshold;
        cfg.oracle = oracle;
        cfg.exists = true;
        if (cfg.volEnabled) {
            uint24 cap = _volConfigs[id].volFeeCap;
            if (cap < baseFee || cap >= staleFee) revert VolFeeOutOfBounds();
        }
        emit PoolConfigured(id, baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, rampSeconds, oracle);
    }

    function _seedCalendar() internal {
        uint256 n = NyseHolidaySeed.count();
        for (uint256 i; i < n; ++i) {
            (uint32 yyyymmdd, uint8 kind) = NyseHolidaySeed.entry(i);
            dayKindOf[yyyymmdd] = kind;
            emit HolidaySet(yyyymmdd, kind);
        }
    }

    function _setHoliday(uint32 yyyymmdd, uint8 kind) internal {
        if (kind > NyseTime.DAY_EARLY) revert InvalidDayKind();
        uint256 year = yyyymmdd / 10_000;
        uint256 month = (yyyymmdd / 100) % 100;
        uint256 day = yyyymmdd % 100;
        if (year < 2020 || year > 2100 || month == 0 || month > 12 || day == 0 || day > 31) revert InvalidDate();
        dayKindOf[yyyymmdd] = kind;
        emit HolidaySet(yyyymmdd, kind);
    }

    function _validateFees(
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 rampSeconds
    ) internal pure {
        if (baseFee > MAX_FEE || closedFee > MAX_FEE || staleFee > MAX_FEE) revert FeeOutOfBounds();
        if (baseFee > closedFee || closedFee > staleFee) revert FeeOrderInvalid();
        if (staleAfter < MIN_STALE_AFTER || staleAfter > MAX_STALE_AFTER) revert StaleAfterOutOfBounds();
        if (closedStaleThreshold < staleAfter || closedStaleThreshold > MAX_STALE_AFTER) {
            revert StaleAfterOutOfBounds();
        }
        if (rampSeconds > MAX_RAMP_SECONDS) revert RampTooLong();
    }

    /// @dev Linear interpolation from `fromFee` toward `toFee`. `elapsed >= window` returns `toFee`.
    function _lerp(uint24 fromFee, uint24 toFee, uint256 elapsed, uint256 window) internal pure returns (uint24) {
        if (window == 0 || elapsed >= window) return toFee;
        if (toFee >= fromFee) {
            return uint24(uint256(fromFee) + (uint256(toFee) - uint256(fromFee)) * elapsed / window);
        }
        return uint24(uint256(fromFee) - (uint256(fromFee) - uint256(toFee)) * elapsed / window);
    }
}
