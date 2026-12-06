// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {IVolatilityOracle} from "../src/interfaces/IVolatilityOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {Fixture} from "./Fixture.sol";

/// @notice Volatility oracle that reverts, burns the stipend, or returns a short or dirty word.
contract ScriptedVolOracle {
    enum Mode {
        Normal,
        RevertOnRead,
        Burn,
        Short,
        DirtyBps,
        DirtyStamp,
        DirtyFlag
    }

    Mode public mode;
    uint24 public bps;
    uint40 public stamp;
    bool public stale;

    function set(Mode mode_, uint24 bps_, uint40 stamp_, bool stale_) external {
        mode = mode_;
        bps = bps_;
        stamp = stamp_;
        stale = stale_;
    }

    function getVolatility(PoolId) external view returns (uint24, uint40, bool) {
        if (mode == Mode.Burn) {
            uint256 sink;
            unchecked {
                for (uint256 i; i < 5_000; ++i) {
                    sink += i + 1;
                }
            }
            if (sink == 0) revert("burn");
            revert("burn");
        }
        if (mode == Mode.RevertOnRead) revert("down");
        if (mode == Mode.Short) {
            assembly ("memory-safe") {
                mstore(0x00, 1)
                return(0x00, 32)
            }
        }
        if (mode == Mode.DirtyBps) {
            uint256 word = uint256(type(uint24).max) + 5;
            uint256 updatedAt = stamp;
            assembly ("memory-safe") {
                mstore(0x00, word)
                mstore(0x20, updatedAt)
                mstore(0x40, 0)
                return(0x00, 96)
            }
        }
        if (mode == Mode.DirtyStamp) {
            uint256 word = bps;
            uint256 updatedAt = uint256(type(uint40).max) + 1;
            assembly ("memory-safe") {
                mstore(0x00, word)
                mstore(0x20, updatedAt)
                mstore(0x40, 0)
                return(0x00, 96)
            }
        }
        if (mode == Mode.DirtyFlag) {
            uint256 word = bps;
            uint256 updatedAt = stamp;
            assembly ("memory-safe") {
                mstore(0x00, word)
                mstore(0x20, updatedAt)
                mstore(0x40, 2)
                return(0x00, 96)
            }
        }
        return (bps, stamp, stale);
    }
}

/// @notice Tries to reenter PoolManager from the volatility read.
contract ReenteringVolOracle {
    IPoolManager public immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function getVolatility(PoolId) external returns (uint24, uint40, bool) {
        manager.unlock("");
        return (1, uint40(block.timestamp), false);
    }
}

/// @notice Volatility-aware trading fee. Pools with no schedule keep the clock and price-feed rules.
contract VolatilityFeeTest is Fixture {
    using PoolIdLibrary for PoolKey;

    uint256 internal constant OPEN = 1_781_703_000;
    uint256 internal constant CLOSE = 1_781_726_400;
    uint256 internal constant SATURDAY = 1_781_971_200;
    bytes32 internal constant SWAP_EVENT =
        keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    VolatilityOracle internal vol;

    function setUp() public override {
        super.setUp();
        vol = new VolatilityOracle(address(this));
        vol.setKeeper(address(this), true);
    }

    function test_unconfiguredPoolIgnoresALiveVolatilityOracle() public {
        PoolKey memory key = _withSchedule(false);
        _fresh(OPEN);
        vol.updateVolatility(key.toId(), 50_000);

        vm.expectCall(address(vol), abi.encodeCall(IVolatilityOracle.getVolatility, (key.toId())), 0);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));
        assertEq(status.fee, 3_000);
        assertFalse(status.volEnabled);
        assertFalse(status.volStale);
        assertEq(status.volatilityBps, 0);

        _fresh(SATURDAY);
        assertEq(hook.getStatus(key.toId()).fee, 10_000);
    }

    function test_openFeeScalesLinearlyBetweenTheKnobs() public {
        PoolKey memory key = _withSchedule(true);
        _fresh(OPEN);

        vol.updateVolatility(key.toId(), 2_000);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(status.fee, 3_000, "at the low knob the open trading fee stays the base");
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));
        assertFalse(status.volStale);
        assertEq(status.volatilityBps, 2_000);

        vol.updateVolatility(key.toId(), 1_999);
        assertEq(hook.getStatus(key.toId()).fee, 3_000);

        vol.updateVolatility(key.toId(), 5_000);
        status = hook.getStatus(key.toId());
        // 3000 + (10000 - 3000) * (5000 - 2000) / (8000 - 2000) = 6500
        assertEq(status.fee, 6_500);
        assertTrue(status.volEnabled);

        vol.updateVolatility(key.toId(), 2_001);
        assertEq(hook.getStatus(key.toId()).fee, 3_001);

        vol.updateVolatility(key.toId(), 7_999);
        assertEq(hook.getStatus(key.toId()).fee, 9_998);

        vol.updateVolatility(key.toId(), 8_000);
        status = hook.getStatus(key.toId());
        assertEq(status.fee, 10_000);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));

        vol.updateVolatility(key.toId(), 100_000);
        assertEq(hook.getStatus(key.toId()).fee, 10_000, "above the high knob the fee stays at the cap");
    }

    function test_closedFeeIsNeverWeakened() public {
        PoolKey memory key = _withCap(20_000);
        _fresh(SATURDAY);

        vol.updateVolatility(key.toId(), 0);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000, "a calm print does not lower the closed trading fee");

        vol.updateVolatility(key.toId(), 8_000);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 20_000, "a hot print can raise the closed trading fee up to the cap");
        assertLt(status.fee, 30_000);
    }

    function test_staleVolatilityFailsClosedInBothSessions() public {
        // The price window stays at one hour. The volatility window is shorter, so it can expire first.
        vol.setMaxStaleAge(30);
        PoolKey memory key = _withSchedule(true);
        _fresh(OPEN);
        vol.updateVolatility(key.toId(), 2_000);
        assertEq(hook.getStatus(key.toId()).fee, 3_000);

        vm.warp(OPEN + 30);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertFalse(status.feedStale);
        assertFalse(status.volStale, "age equal to the volatility window is fresh");
        assertEq(status.fee, 3_000);

        vm.warp(OPEN + 31);
        status = hook.getStatus(key.toId());
        assertFalse(status.feedStale, "the price print is still inside its window");
        assertTrue(status.volStale);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        _fresh(SATURDAY);
        vol.updateVolatility(key.toId(), 2_000);
        assertEq(hook.getStatus(key.toId()).fee, 10_000);
        vm.warp(SATURDAY + 31);
        status = hook.getStatus(key.toId());
        assertFalse(status.feedStale);
        assertTrue(status.volStale);
        assertEq(status.fee, 30_000, "a stale volatility read is not the closed trading fee");
    }

    function test_missingVolatilityWriteFailsClosedUntilTheKeeperPosts() public {
        PoolKey memory key = _withSchedule(true);
        _fresh(OPEN);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.volStale);
        assertEq(status.fee, 30_000);

        vol.updateVolatility(key.toId(), 5_000);
        status = hook.getStatus(key.toId());
        assertFalse(status.volStale);
        assertEq(status.fee, 6_500);
    }

    function test_priceStaleSkipsVolatilityAndStillFailsClosed() public {
        PoolKey memory key = _withSchedule(true);
        vm.warp(OPEN);
        oracle.set(100e8, OPEN - 2 hours);
        vol.updateVolatility(key.toId(), 2_000);

        vm.expectCall(address(vol), abi.encodeCall(IVolatilityOracle.getVolatility, (key.toId())), 0);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.feedStale);
        assertTrue(status.volEnabled);
        assertFalse(status.volStale);
        assertEq(status.fee, 30_000);
    }

    function test_unreadableVolatilityFailsClosedAndTheSwapClears() public {
        ScriptedVolOracle scripted = new ScriptedVolOracle();
        PoolKey memory key = _initHookPool();
        hook.configureVolatility(key, address(scripted), 10_000, 2_000, 8_000);
        _fresh(OPEN);
        scripted.set(ScriptedVolOracle.Mode.Normal, 5_000, uint40(OPEN), false);
        assertEq(hook.getStatus(key.toId()).fee, 6_500);

        scripted.set(ScriptedVolOracle.Mode.RevertOnRead, 5_000, uint40(OPEN), false);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);
        BalanceDelta delta = _swap(key, SWAP_AMOUNT);
        assertGt(delta.amount1(), 0, "a reverting volatility oracle does not revert the swap");

        scripted.set(ScriptedVolOracle.Mode.Burn, 5_000, uint40(OPEN), false);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);
        delta = _swap(key, SWAP_AMOUNT);
        assertGt(delta.amount1(), 0, "a volatility oracle that burns the stipend does not revert the swap");

        scripted.set(ScriptedVolOracle.Mode.Short, 5_000, uint40(OPEN), false);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);

        scripted.set(ScriptedVolOracle.Mode.DirtyBps, 5_000, uint40(OPEN), false);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.volStale);
        assertEq(status.volatilityBps, 0);
        assertEq(status.fee, 30_000);

        scripted.set(ScriptedVolOracle.Mode.DirtyStamp, 5_000, uint40(OPEN), false);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);

        scripted.set(ScriptedVolOracle.Mode.DirtyFlag, 1_000, uint40(OPEN), false);
        status = hook.getStatus(key.toId());
        assertTrue(status.volStale);
        assertEq(status.volatilityBps, 1_000, "a dirty flag still exposes the stored bps");
        assertEq(status.fee, 30_000);

        scripted.set(ScriptedVolOracle.Mode.Normal, 1_000, uint40(OPEN), true);
        status = hook.getStatus(key.toId());
        assertTrue(status.volStale);
        assertEq(status.fee, 30_000, "isStale from the oracle fails closed even when bps is calm");
    }

    function test_volatilityReentrancyCannotChangeState() public {
        ReenteringVolOracle evil = new ReenteringVolOracle(manager);
        PoolKey memory key = _initHookPool();
        hook.configureVolatility(key, address(evil), 10_000, 2_000, 8_000);
        _fresh(OPEN);

        vm.expectCall(address(manager), abi.encodeWithSelector(IPoolManager.unlock.selector, ""));
        BalanceDelta delta = _swap(key, SWAP_AMOUNT);
        assertGt(delta.amount1(), 0);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);
    }

    function test_rampKeepsTheHigherOfClockAndVolatility() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 600, address(oracle));
        hook.configureVolatility(key, address(vol), 8_000, 2_000, 8_000);
        _fresh(CLOSE + 300);

        vol.updateVolatility(key.toId(), 0);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.inRamp);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Ramping));
        assertEq(status.fee, 6_500, "a calm print leaves the ramp fee in place");

        vol.updateVolatility(key.toId(), 8_000);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Ramping));
        assertEq(status.fee, 8_000, "a hot print lifts the ramp fee up to the cap");

        vm.warp(CLOSE + 300 + 1 hours + 1);
        oracle.set(100e8, block.timestamp);
        status = hook.getStatus(key.toId());
        assertTrue(status.volStale);
        assertEq(status.fee, 30_000);
    }

    function test_clearingTheScheduleRestoresTheClockFee() public {
        PoolKey memory key = _withSchedule(true);
        _fresh(OPEN);
        vol.updateVolatility(key.toId(), 8_000);
        assertEq(hook.getStatus(key.toId()).fee, 10_000);

        vm.expectRevert(StockHoursHook.VolScheduleInvalid.selector);
        hook.configureVolatility(key, address(0), 1, 0, 0);

        vm.expectEmit(true, false, false, true);
        emit StockHoursHook.VolatilityConfigUpdated(key.toId(), address(0), 0, 0, 0);
        hook.configureVolatility(key, address(0), 0, 0, 0);

        StockHoursHook.PoolConfig memory cfg = hook.getPoolConfig(key.toId());
        assertFalse(cfg.volEnabled);
        assertEq(cfg.volatilityOracle, address(0));
        assertEq(cfg.volFeeCap, 0);
        assertEq(hook.getStatus(key.toId()).fee, 3_000);

        vm.expectCall(address(vol), abi.encodeCall(IVolatilityOracle.getVolatility, (key.toId())), 0);
        assertEq(hook.getStatus(key.toId()).fee, 3_000);
    }

    function test_scheduleValidationAndFeeEdits() public {
        PoolKey memory bare = _hookKey(60);
        vm.expectRevert(StockHoursHook.PoolNotRegistered.selector);
        hook.configureVolatility(bare, address(vol), 10_000, 2_000, 8_000);

        PoolKey memory key = _withSchedule(false);
        IHooks savedHooks = key.hooks;
        key.hooks = IHooks(address(0));
        vm.expectRevert(StockHoursHook.HookMismatch.selector);
        hook.configureVolatility(key, address(vol), 10_000, 2_000, 8_000);
        key.hooks = savedHooks;

        vm.expectRevert(StockHoursHook.VolFeeOutOfBounds.selector);
        hook.configureVolatility(key, address(vol), 2_999, 2_000, 8_000);
        vm.expectRevert(StockHoursHook.VolFeeOutOfBounds.selector);
        hook.configureVolatility(key, address(vol), 30_000, 2_000, 8_000);
        vm.expectRevert(StockHoursHook.VolScheduleInvalid.selector);
        hook.configureVolatility(key, address(vol), 10_000, 8_000, 8_000);
        vm.expectRevert(StockHoursHook.VolScheduleInvalid.selector);
        hook.configureVolatility(key, address(vol), 10_000, 8_000, 2_000);

        vm.prank(address(0xBEEF));
        vm.expectRevert(StockHoursHook.NotOwner.selector);
        hook.configureVolatility(key, address(vol), 10_000, 2_000, 8_000);

        hook.configureVolatility(key, address(vol), 10_000, 2_000, 8_000);
        StockHoursHook.PoolConfig memory cfg = hook.getPoolConfig(key.toId());
        assertTrue(cfg.volEnabled);
        assertEq(cfg.volatilityOracle, address(vol));
        assertEq(cfg.volFeeCap, 10_000);
        assertEq(cfg.volLowBps, 2_000);
        assertEq(cfg.volHighBps, 8_000);

        vm.expectRevert(StockHoursHook.VolFeeOutOfBounds.selector);
        hook.configurePool(key, 3_000, 10_000, 10_000, 1 hours, 4 days, 0, address(oracle));
        vm.expectRevert(StockHoursHook.VolFeeOutOfBounds.selector);
        hook.configurePool(key, 12_000, 15_000, 30_000, 1 hours, 4 days, 0, address(oracle));

        hook.configurePool(key, 3_000, 10_000, 30_000, 2 hours, 5 days, 0, address(oracle));
        cfg = hook.getPoolConfig(key.toId());
        assertEq(cfg.staleAfter, 2 hours);
        assertEq(cfg.closedStaleThreshold, 5 days);
        assertTrue(cfg.volEnabled);
        assertEq(cfg.volFeeCap, 10_000);
        assertEq(cfg.baseFee, 3_000);
    }

    function test_capEqualToTheBaseFeeOnlyAddsTheStaleCheck() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        hook.configureVolatility(key, address(vol), 3_000, 0, 10_000);
        _fresh(OPEN);
        vol.updateVolatility(key.toId(), 100_000);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(status.fee, 3_000);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));

        vm.warp(OPEN + 2 hours);
        oracle.set(100e8, block.timestamp);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);
    }

    function test_onePoolScheduleDoesNotLeak() public {
        PoolKey memory scheduled = _withSchedule(true);
        PoolKey memory plain = _withSchedule(false);
        _fresh(OPEN);
        vol.updateVolatility(scheduled.toId(), 8_000);
        vol.updateVolatility(plain.toId(), 8_000);
        assertEq(hook.getStatus(scheduled.toId()).fee, 10_000);
        assertEq(hook.getStatus(plain.toId()).fee, 3_000);
    }

    function test_swap_chargesTheScaledFeeAndPaysLessWhenVolatilityIsHigher() public {
        PoolKey memory calmKey = _initHookPool();
        PoolKey memory hotKey = _initHookPool();
        hook.configureVolatility(calmKey, address(vol), 10_000, 2_000, 8_000);
        hook.configureVolatility(hotKey, address(vol), 10_000, 2_000, 8_000);
        _fresh(OPEN);
        vol.updateVolatility(calmKey.toId(), 2_000);
        vol.updateVolatility(hotKey.toId(), 8_000);

        vm.recordLogs();
        BalanceDelta calm = _swap(calmKey, SWAP_AMOUNT);
        uint24 calmFee = _swapFee(vm.getRecordedLogs());
        vm.recordLogs();
        BalanceDelta hot = _swap(hotKey, SWAP_AMOUNT);
        uint24 hotFee = _swapFee(vm.getRecordedLogs());

        assertEq(calmFee, 3_000);
        assertEq(hotFee, 10_000);
        assertGt(int256(calm.amount1()), int256(hot.amount1()));
        (,,, uint24 stored) = StateLibrary.getSlot0(manager, hotKey.toId());
        assertEq(stored, 10_000);
    }

    function test_swap_volatilityMovesTheFeeInsideTheOpenRegime() public {
        bytes32 regimeTopic = keccak256("RegimeChanged(bytes32,uint8,uint8,uint24)");
        PoolKey memory key = _initHookPool();
        hook.configureVolatility(key, address(vol), 10_000, 2_000, 8_000);
        _fresh(OPEN);
        vol.updateVolatility(key.toId(), 2_000);

        vm.recordLogs();
        _swap(key, SWAP_AMOUNT);
        assertEq(_count(vm.getRecordedLogs(), regimeTopic), 1);

        vol.updateVolatility(key.toId(), 8_000);
        vm.recordLogs();
        _swap(key, SWAP_AMOUNT);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, regimeTopic), 0, "a higher open fee is still the open regime");
        assertEq(_swapFee(logs), 10_000);
        (,,, uint24 stored) = StateLibrary.getSlot0(manager, key.toId());
        assertEq(stored, 10_000);
    }

    function testFuzz_openFeeIsMonotoneAndInsideTheCap(uint24 lo, uint24 hi) public {
        lo = uint24(bound(lo, 0, vol.MAX_VOLATILITY_BPS()));
        hi = uint24(bound(hi, 0, vol.MAX_VOLATILITY_BPS()));
        if (lo > hi) (lo, hi) = (hi, lo);

        PoolKey memory key = _withSchedule(true);
        _fresh(OPEN);
        vol.updateVolatility(key.toId(), lo);
        uint24 feeLo = hook.getStatus(key.toId()).fee;
        vol.updateVolatility(key.toId(), hi);
        uint24 feeHi = hook.getStatus(key.toId()).fee;

        assertGe(feeLo, 3_000);
        assertLe(feeHi, 10_000);
        assertGe(feeHi, feeLo);
        if (hi <= 2_000) assertEq(feeHi, 3_000);
        if (lo >= 8_000) assertEq(feeLo, 10_000);
    }

    function testFuzz_closedFeeNeverDropsBelowTheClosedFee(uint24 volBps) public {
        volBps = uint24(bound(volBps, 0, vol.MAX_VOLATILITY_BPS()));
        PoolKey memory key = _withCap(20_000);
        _fresh(SATURDAY);
        vol.updateVolatility(key.toId(), volBps);

        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertGe(status.fee, 10_000);
        assertLt(status.fee, 30_000);
        assertFalse(status.volStale);
        if (volBps <= 2_000) assertEq(status.fee, 10_000);
        if (volBps >= 8_000) assertEq(status.fee, 20_000);
    }

    function testFuzz_scheduleRejectsAnUnorderedOrTooWideCap(uint24 cap, uint24 low, uint24 high) public {
        cap = uint24(bound(cap, 0, hook.MAX_FEE()));
        low = uint24(bound(low, 0, 100_000));
        high = uint24(bound(high, 0, 100_000));
        PoolKey memory key = _withSchedule(false);

        if (cap < 3_000 || cap >= 30_000) {
            vm.expectRevert(StockHoursHook.VolFeeOutOfBounds.selector);
            hook.configureVolatility(key, address(vol), cap, low, high);
        } else if (high <= low) {
            vm.expectRevert(StockHoursHook.VolScheduleInvalid.selector);
            hook.configureVolatility(key, address(vol), cap, low, high);
        } else {
            hook.configureVolatility(key, address(vol), cap, low, high);
            StockHoursHook.PoolConfig memory cfg = hook.getPoolConfig(key.toId());
            assertEq(cfg.volFeeCap, cap);
            assertEq(cfg.volLowBps, low);
            assertEq(cfg.volHighBps, high);
        }
    }

    function testFuzz_strangerCannotConfigureVolatility(address stranger) public {
        vm.assume(stranger != address(this));
        PoolKey memory key = _withSchedule(false);
        vm.prank(stranger);
        vm.expectRevert(StockHoursHook.NotOwner.selector);
        hook.configureVolatility(key, address(vol), 10_000, 2_000, 8_000);
    }

    function _withSchedule(bool enabled) internal returns (PoolKey memory key) {
        key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        if (enabled) hook.configureVolatility(key, address(vol), 10_000, 2_000, 8_000);
    }

    function _withCap(uint24 cap) internal returns (PoolKey memory key) {
        key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        hook.configureVolatility(key, address(vol), cap, 2_000, 8_000);
    }

    function _swapFee(Vm.Log[] memory logs) internal pure returns (uint24 fee) {
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics.length > 0 && logs[i - 1].topics[0] == SWAP_EVENT) {
                (,,,,, fee) = abi.decode(logs[i - 1].data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("swap event missing");
    }

    function _count(Vm.Log[] memory logs, bytes32 topic0) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic0) ++n;
        }
    }
}
