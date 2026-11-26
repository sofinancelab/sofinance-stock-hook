// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {NyseHolidaySeed} from "../src/libraries/NyseHolidaySeed.sol";
import {NyseTime} from "../src/libraries/NyseTime.sol";
import {ChainlinkOracleAdapter} from "../src/oracles/ChainlinkOracleAdapter.sol";
import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {Fixture} from "./Fixture.sol";
import {MockAggregator} from "./mocks/FeedMocks.sol";

contract StockHoursHookTest is Fixture {
    using PoolIdLibrary for PoolKey;

    // Wednesday 17 June 2026, a normal session. 09:30 and 16:00 America/New_York.
    uint256 internal constant OPEN = 1_781_703_000;
    uint256 internal constant JUST_BEFORE_OPEN = 1_781_702_999;
    uint256 internal constant JUST_BEFORE_CLOSE = 1_781_726_399;
    uint256 internal constant CLOSE = 1_781_726_400;
    uint256 internal constant SATURDAY = 1_781_971_200;

    // Thanksgiving 2026 and the early close the next day.
    uint256 internal constant THANKSGIVING = 1_795_705_200; // 10:00
    uint256 internal constant BLACK_FRIDAY_OPEN = 1_795_802_340; // 12:59
    uint256 internal constant BLACK_FRIDAY_CLOSE = 1_795_802_400; // 13:00

    function test_seededCalendar_matchesNyse2026And2027() public view {
        assertEq(NyseHolidaySeed.count(), 23);
        for (uint256 i; i < 23; ++i) {
            (uint32 date, uint8 kind) = NyseHolidaySeed.entry(i);
            assertEq(hook.dayKindOf(date), kind);
        }
        assertEq(hook.dayKindOf(20261126), NyseTime.DAY_CLOSED);
        assertEq(hook.dayKindOf(20261127), NyseTime.DAY_EARLY);
        assertEq(hook.dayKindOf(20261224), NyseTime.DAY_EARLY);
        assertEq(hook.dayKindOf(20270705), NyseTime.DAY_CLOSED);
        assertEq(hook.dayKindOf(20271224), NyseTime.DAY_CLOSED);
        assertEq(hook.dayKindOf(20271126), NyseTime.DAY_EARLY);
        // 2 July 2027 and 31 December 2027 are ordinary sessions.
        assertEq(hook.dayKindOf(20270702), NyseTime.DAY_NORMAL);
        assertEq(hook.dayKindOf(20271231), NyseTime.DAY_NORMAL);
    }

    function test_regimes_openClosedHolidayEarlyAndWeekend() public {
        PoolKey memory key = _withDefaults();
        _fresh(OPEN);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));
        assertEq(status.fee, 3_000);
        assertTrue(status.marketOpen);
        assertFalse(status.feedStale);

        _fresh(JUST_BEFORE_OPEN);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);
        assertFalse(status.marketOpen);

        _fresh(JUST_BEFORE_CLOSE);
        status = hook.getStatus(key.toId());
        assertTrue(status.marketOpen);
        assertEq(status.fee, 3_000);

        _fresh(CLOSE);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);

        _fresh(SATURDAY);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertFalse(status.tradingDay);

        _fresh(THANKSGIVING);
        status = hook.getStatus(key.toId());
        assertEq(status.nyDate, 20261126);
        assertEq(status.dayKind, NyseTime.DAY_CLOSED);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);
        assertFalse(status.marketOpen);

        _fresh(BLACK_FRIDAY_OPEN);
        status = hook.getStatus(key.toId());
        assertTrue(status.earlyClose);
        assertTrue(status.marketOpen);
        assertEq(status.sessionClose, 46_800);
        assertEq(status.fee, 3_000);

        _fresh(BLACK_FRIDAY_CLOSE);
        status = hook.getStatus(key.toId());
        assertFalse(status.marketOpen);
        assertEq(status.fee, 10_000);
    }

    function test_dstMondays_useTheRightOffset() public {
        PoolKey memory key = _withDefaults();
        // Monday 9 March 2026 09:30 EDT, the session after the spring transition.
        _fresh(1_773_063_000);
        assertTrue(hook.getStatus(key.toId()).marketOpen);
        assertTrue(hook.getStatus(key.toId()).isDst);
        // Monday 2 November 2026 09:30 EST, the session after the fall transition.
        _fresh(1_793_629_800);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.marketOpen);
        assertFalse(status.isDst);
        assertEq(status.fee, 3_000);
        // Same Monday at 16:00 EST is already closed.
        _fresh(1_793_653_200);
        assertFalse(hook.getStatus(key.toId()).marketOpen);
    }

    function test_observationRules_2027() public {
        PoolKey memory key = _withDefaults();
        _fresh(1_814_536_800); // Friday 2 July 2027 10:00, ordinary session
        assertTrue(hook.getStatus(key.toId()).marketOpen);
        assertEq(hook.getStatus(key.toId()).fee, 3_000);

        _fresh(1_814_796_000); // Monday 5 July 2027, Independence Day observed
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(status.nyDate, 20270705);
        assertFalse(status.marketOpen);
        assertEq(status.fee, 10_000);

        _fresh(1_813_327_200); // Friday 18 June 2027, Juneteenth observed
        assertEq(hook.getStatus(key.toId()).nyDate, 20270618);
        assertFalse(hook.getStatus(key.toId()).marketOpen);

        _fresh(1_806_069_600); // Good Friday 2027
        assertFalse(hook.getStatus(key.toId()).marketOpen);

        _fresh(1_829_660_400); // Friday 24 December 2027, Christmas observed, full close
        status = hook.getStatus(key.toId());
        assertEq(status.dayKind, NyseTime.DAY_CLOSED);
        assertFalse(status.marketOpen);

        _fresh(1_830_283_200); // Friday 31 December 2027, ordinary session
        assertTrue(hook.getStatus(key.toId()).marketOpen);

        _fresh(1_827_250_200); // Friday 26 November 2027 12:30, early close
        assertTrue(hook.getStatus(key.toId()).marketOpen);
        _fresh(1_827_252_000); // 13:00
        assertFalse(hook.getStatus(key.toId()).marketOpen);
    }

    function test_staleFeed_outranksTheSession() public {
        PoolKey memory key = _withDefaults();
        vm.warp(OPEN);
        oracle.set(100e8, OPEN - hook.defaultStaleAfter() - 1);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.marketOpen);
        assertTrue(status.feedStale);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        // Age equal to the threshold is still fresh.
        oracle.set(100e8, OPEN - hook.defaultStaleAfter());
        status = hook.getStatus(key.toId());
        assertFalse(status.feedStale);
        assertEq(status.fee, 3_000);

        // A closed session with a fresh print uses the closed fee, not the stale fee.
        _fresh(SATURDAY);
        assertEq(hook.getStatus(key.toId()).fee, 10_000);

        // Two hours is inside the closed-hours window, so Saturday stays on the closed fee.
        oracle.set(100e8, SATURDAY - 2 hours);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);
        assertFalse(status.feedStale);
        assertFalse(status.marketOpen);

        // Past closedStaleThreshold, the closed session escalates.
        oracle.set(100e8, SATURDAY - 4 days - 1);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);
        assertEq(status.closedStaleThreshold, 4 days);
    }

    function test_oracleFailureModes_doNotLookFresh() public {
        PoolKey memory key = _withDefaults();
        vm.warp(OPEN);

        oracle.set(0, OPEN);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);

        oracle.set(-1, OPEN);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);

        oracle.set(100e8, 0);
        assertEq(hook.getStatus(key.toId()).fee, 30_000);

        oracle.set(100e8, OPEN + 1);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.feedStale);
        assertEq(status.oracleAge, type(uint256).max);

        oracle.setRevert(true);
        status = hook.getStatus(key.toId());
        assertFalse(status.oracleOk);
        assertEq(status.fee, 30_000);

        oracle.setRevert(false);
        oracle.setBurnGas(true);
        status = hook.getStatus(key.toId());
        assertFalse(status.oracleOk);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));

        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(0xBEEF));
        status = hook.getStatus(key.toId());
        assertEq(status.fee, 30_000);
        assertFalse(status.oracleOk);
    }

    function test_ramp_interpolatesAndStaleStillWins() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 600, address(oracle));

        uint256 pre = OPEN - 300;
        _fresh(pre);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertFalse(status.inRamp);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);

        _fresh(OPEN);
        assertEq(hook.getStatus(key.toId()).fee, 3_000);

        uint256 post = CLOSE + 300;
        _fresh(post);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Ramping));
        assertEq(status.fee, 6_500);

        _fresh(CLOSE + 600);
        assertEq(hook.getStatus(key.toId()).fee, 10_000);

        // Before the open, two hours is inside closedStaleThreshold, so the fee stays the closed fee.
        vm.warp(pre);
        oracle.set(100e8, pre - 2 hours);
        status = hook.getStatus(key.toId());
        assertFalse(status.inRamp);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);

        // A feed older than the closed-hours window, or a failed read, is stale. The pre-open window is not a ramp.
        oracle.set(100e8, pre - 4 days - 1);
        status = hook.getStatus(key.toId());
        assertFalse(status.inRamp);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        oracle.setRevert(true);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertFalse(status.oracleOk);
    }

    function test_ownerCanEditTheCalendar() public {
        hook.setHoliday(20260617, NyseTime.DAY_CLOSED);
        _fresh(OPEN);
        PoolKey memory key = _withDefaults();
        assertFalse(hook.getStatus(key.toId()).marketOpen);
        assertEq(hook.getStatus(key.toId()).fee, 10_000);

        hook.setHoliday(20260617, NyseTime.DAY_NORMAL);
        assertTrue(hook.getStatus(key.toId()).marketOpen);

        hook.setHoliday(20261126, NyseTime.DAY_NORMAL);
        _fresh(THANKSGIVING);
        assertTrue(hook.getStatus(key.toId()).marketOpen);

        hook.seedDefaultCalendar();
        assertEq(hook.dayKindOf(20261126), NyseTime.DAY_CLOSED);
        assertFalse(hook.getStatus(key.toId()).marketOpen);
    }

    function test_accessControl_andFeeBounds() public {
        PoolKey memory key = _hookKey(60);
        address stranger = address(0xB0B);

        vm.startPrank(stranger);
        vm.expectRevert(StockHoursHook.NotOwner.selector);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        vm.expectRevert(StockHoursHook.NotOwner.selector);
        hook.setHoliday(20260102, NyseTime.DAY_CLOSED);
        vm.expectRevert(StockHoursHook.NotOwner.selector);
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        vm.expectRevert(StockHoursHook.NotOwner.selector);
        hook.transferOwnership(stranger);
        vm.stopPrank();

        vm.expectRevert(StockHoursHook.FeeOrderInvalid.selector);
        hook.configurePool(key, 10_000, 3_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        vm.expectRevert(StockHoursHook.FeeOrderInvalid.selector);
        hook.configurePool(key, 3_000, 30_000, 10_000, 1 hours, 4 days, 0, address(oracle));
        vm.expectRevert(StockHoursHook.FeeOutOfBounds.selector);
        hook.configurePool(key, 3_000, 10_000, 100_001, 1 hours, 4 days, 0, address(oracle));
        vm.expectRevert(StockHoursHook.StaleAfterOutOfBounds.selector);
        hook.configurePool(key, 3_000, 10_000, 30_000, 29, 4 days, 0, address(oracle));
        vm.expectRevert(StockHoursHook.StaleAfterOutOfBounds.selector);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 30 minutes, 0, address(oracle));
        vm.expectRevert(StockHoursHook.StaleAfterOutOfBounds.selector);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, uint32(14 days + 1), 0, address(oracle));
        vm.expectRevert(StockHoursHook.RampTooLong.selector);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, uint16(30 minutes + 1), address(oracle));
        vm.expectRevert(StockHoursHook.InvalidDayKind.selector);
        hook.setHoliday(20260618, 3);
        vm.expectRevert(StockHoursHook.InvalidDate.selector);
        hook.setHoliday(20190101, NyseTime.DAY_CLOSED);

        PoolKey memory other = key;
        other.hooks = IHooks(address(0x1234));
        vm.expectRevert(StockHoursHook.HookMismatch.selector);
        hook.configurePool(other, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));

        uint32[] memory dates = new uint32[](1);
        uint8[] memory kinds = new uint8[](2);
        vm.expectRevert(StockHoursHook.ArrayLengthMismatch.selector);
        hook.setHolidays(dates, kinds);
    }

    function test_twoStepOwnership() public {
        address next = address(0x1111);
        vm.expectEmit(true, true, false, true);
        emit StockHoursHook.OwnershipTransferStarted(address(this), next);
        hook.transferOwnership(next);
        assertEq(hook.pendingOwner(), next);
        assertEq(hook.owner(), address(this));

        vm.prank(address(0x2222));
        vm.expectRevert(StockHoursHook.NotPendingOwner.selector);
        hook.acceptOwnership();

        vm.prank(next);
        vm.expectEmit(true, true, false, true);
        emit StockHoursHook.OwnershipTransferred(address(this), next);
        hook.acceptOwnership();
        assertEq(hook.owner(), next);
        assertEq(hook.pendingOwner(), address(0));

        vm.prank(next);
        vm.expectRevert(StockHoursHook.ZeroAddress.selector);
        hook.transferOwnership(address(0));
    }

    function test_ownerSettersEmit() public {
        PoolKey memory key = _hookKey(60);
        vm.expectEmit(true, false, false, true);
        emit StockHoursHook.PoolRegistered(key.toId(), address(oracle));
        vm.expectEmit(true, true, true, true);
        emit StockHoursHook.PoolConfigured(key.toId(), 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));

        vm.expectEmit(true, false, false, true);
        emit StockHoursHook.HolidaySet(20261224, NyseTime.DAY_EARLY);
        hook.setHoliday(20261224, NyseTime.DAY_EARLY);

        uint32[] memory dates = new uint32[](1);
        uint8[] memory kinds = new uint8[](1);
        dates[0] = 20261231;
        kinds[0] = NyseTime.DAY_NORMAL;
        vm.expectEmit(true, false, false, true);
        emit StockHoursHook.HolidaySet(20261231, NyseTime.DAY_NORMAL);
        hook.setHolidays(dates, kinds);

        vm.expectEmit(false, false, false, true);
        emit StockHoursHook.DefaultsUpdated(4_000, 8_000, 12_000, 2 hours, 5 days, 0, address(oracle));
        hook.setDefaults(4_000, 8_000, 12_000, 2 hours, 5 days, 0, address(oracle));

        vm.recordLogs();
        hook.seedDefaultCalendar();
        assertEq(vm.getRecordedLogs().length, 23);
    }

    function test_unregisteredPoolRevertsAndIgnoresDefaultOracle() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 500, 1_000, 2_000, 2 hours, 2 days, 0, address(oracle));
        hook.setDefaults(4_000, 8_000, 12_000, 3 hours, 5 days, 0, address(oracle));

        _fresh(OPEN);
        assertEq(hook.getStatus(key.toId()).fee, 500);
        assertEq(hook.getPoolConfig(key.toId()).closedStaleThreshold, 2 days);

        PoolKey memory later = _hookKey(120);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.afterInitialize.selector,
                abi.encodeWithSelector(StockHoursHook.PoolNotRegistered.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(later, SQRT_PRICE_1_1);

        StockHoursHook.Status memory status = hook.getStatus(later.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, hook.MAX_FEE());
        assertFalse(status.oracleOk);
        assertEq(status.oraclePrice, 0);
        assertEq(hook.getPoolConfig(later.toId()).oracle, address(0));
    }

    function test_initializeSenderMustBeOwner() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.afterInitialize.selector,
                abi.encodeWithSelector(StockHoursHook.NotOwner.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        vm.prank(address(0xBEEF));
        manager.initialize(key, SQRT_PRICE_1_1);
    }

    function test_getStatusAtUsesTheCurrentOracleObservation() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        _fresh(OPEN);
        StockHoursHook.Status memory past = hook.getStatusAt(key.toId(), OPEN - 1 days);
        assertEq(past.oracleUpdatedAt, OPEN);
        assertEq(past.oracleAge, type(uint256).max);
        assertEq(uint8(past.regime), uint8(StockHoursHook.Regime.Stale));
    }

    function test_mockOracleSettersAreOwnerOnly() public {
        vm.expectRevert(MockPriceOracle.NotOwner.selector);
        vm.prank(address(0xBEEF));
        oracle.set(1, 1);

        vm.expectRevert(MockPriceOracle.NotOwner.selector);
        vm.prank(address(0xBEEF));
        oracle.setRevert(true);

        vm.expectRevert(MockPriceOracle.NotOwner.selector);
        vm.prank(address(0xBEEF));
        oracle.setBurnGas(true);
    }

    function test_lastFeePackedIntoConfigSlot() public {
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        _swap(key, SWAP_AMOUNT);

        // lastFee is byte 20 and regimePlusOne is byte 23 of the same word `getPoolConfig` reads.
        uint256 raw = _configWordReadByGetPoolConfig(key);
        assertEq((raw >> 160) & 0xffffff, 3_000, "lastFee");
        assertEq((raw >> 184) & 0xff, uint8(StockHoursHook.Regime.Open) + 1, "regimePlusOne");
        assertEq((raw >> 152) & 0xff, 1, "exists");
        assertEq(raw & 0xffffff, 3_000, "baseFee shares the word");
    }

    /// @dev The mapping slot is whichever word `getPoolConfig` actually read that already holds this pool's fees.
    function _configWordReadByGetPoolConfig(PoolKey memory key) internal returns (uint256 raw) {
        vm.record();
        hook.getPoolConfig(key.toId());
        (bytes32[] memory reads,) = vm.accesses(address(hook));
        uint256 hits;
        for (uint256 i; i < reads.length; ++i) {
            uint256 word = uint256(vm.load(address(hook), reads[i]));
            bool packed = (word >> 152) & 0xff == 1 && (word & 0xffffff) == 3_000 && (word >> 160) & 0xffffff == 3_000;
            if (!packed) continue;
            raw = word;
            hits++;
        }
        assertEq(hits, 1, "lastFee packed into the config word");
    }

    function test_isRegisteredAndConfigThresholds() public {
        PoolKey memory key = _hookKey(60);
        assertFalse(hook.isRegistered(key.toId()));

        StockHoursHook.PoolConfig memory empty = hook.getPoolConfig(key.toId());
        assertEq(empty.staleAfter, 0);
        assertEq(empty.closedStaleThreshold, 0);
        assertFalse(empty.exists);

        vm.expectEmit(true, false, false, true);
        emit StockHoursHook.PoolRegistered(key.toId(), address(oracle));
        hook.configurePool(key, 3_000, 10_000, 30_000, 24 hours, 4 days, 0, address(oracle));

        assertTrue(hook.isRegistered(key.toId()));
        StockHoursHook.PoolConfig memory cfg = hook.getPoolConfig(key.toId());
        assertEq(cfg.staleAfter, 24 hours);
        assertEq(cfg.closedStaleThreshold, 4 days);
        assertEq(cfg.oracle, address(oracle));
        assertTrue(cfg.exists);

        // A later edit is a config change, not a second registration.
        vm.recordLogs();
        hook.configurePool(key, 3_000, 10_000, 30_000, 24 hours, 5 days, 0, address(oracle));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 registered = keccak256("PoolRegistered(bytes32,address)");
        uint256 registrations;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == registered) registrations++;
        }
        assertEq(registrations, 0);
        cfg = hook.getPoolConfig(key.toId());
        assertEq(cfg.staleAfter, 24 hours);
        assertEq(cfg.closedStaleThreshold, 5 days);
    }

    function test_preconfigureSurvivesInitialize() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 400, 800, 1_600, 90, 1 days, 0, address(oracle));
        manager.initialize(key, SQRT_PRICE_1_1);
        assertEq(hook.getPoolConfig(key.toId()).baseFee, 400);
        assertEq(hook.getPoolConfig(key.toId()).closedStaleThreshold, 1 days);
        assertTrue(hook.getPoolConfig(key.toId()).exists);
    }

    function test_staticFeePoolIsRejected() public {
        PoolKey memory key = _hookKey(60);
        key.fee = 3_000;
        vm.expectRevert();
        manager.initialize(key, SQRT_PRICE_1_1);
    }

    function test_unminedAddressCannotDeploy() public {
        vm.expectRevert();
        new StockHoursHook(manager, address(this));
    }

    function test_unconfiguredStatusUsesTheCeiling() public {
        PoolKey memory key = _hookKey(60);
        _fresh(OPEN);
        // Not configured and not initialized: the view must not quote a cheap fee, and must not read defaultOracle.
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, hook.MAX_FEE());
        assertTrue(status.marketOpen);
        assertFalse(status.oracleOk);
        assertEq(status.oraclePrice, 0);
    }

    function test_halfDayEarlyClose() public {
        PoolKey memory key = _withDefaults();
        uint256 earlyOpen = 1_798_122_600; // Thu 24 Dec 2026 09:30 EST
        uint256 lastMinute = 1_798_135_140; // 12:59 EST
        uint256 earlyClose = 1_798_135_200; // 13:00 EST

        _fresh(earlyOpen);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(status.nyDate, 20261224);
        assertEq(status.dayKind, NyseTime.DAY_EARLY);
        assertTrue(status.earlyClose);
        assertTrue(status.marketOpen);
        assertEq(status.sessionClose, 46_800);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));
        assertEq(status.fee, 3_000);

        _fresh(lastMinute);
        status = hook.getStatus(key.toId());
        assertTrue(status.marketOpen);
        assertEq(status.fee, 3_000);

        _fresh(earlyClose);
        status = hook.getStatus(key.toId());
        assertTrue(status.earlyClose);
        assertFalse(status.marketOpen);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);
    }

    function test_closingRamp() public {
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 600, address(oracle));

        _fresh(CLOSE + 300);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertFalse(status.marketOpen);
        assertTrue(status.inRamp);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Ramping));
        assertEq(status.fee, 6_500);

        _fresh(CLOSE + 600);
        status = hook.getStatus(key.toId());
        assertFalse(status.inRamp);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);
    }

    function test_datesAfter2027AreTradingDays() public {
        PoolKey memory key = _withDefaults();
        uint256 monday = 1_830_524_400; // Mon 3 Jan 2028 10:00 EST, not in the seed
        _fresh(monday);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(status.nyDate, 20280103);
        assertEq(status.dayKind, NyseTime.DAY_NORMAL);
        assertTrue(status.tradingDay);
        assertTrue(status.marketOpen);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));
        assertEq(status.fee, 3_000);
    }

    function testFuzz_feeConfig(
        uint24 baseFee,
        uint24 closedFee,
        uint24 staleFee,
        uint32 staleAfter,
        uint32 closedStaleThreshold,
        uint16 ramp
    ) public {
        baseFee = uint24(bound(baseFee, 0, hook.MAX_FEE()));
        closedFee = uint24(bound(closedFee, 0, hook.MAX_FEE()));
        staleFee = uint24(bound(staleFee, 0, hook.MAX_FEE()));
        staleAfter = uint32(bound(staleAfter, hook.MIN_STALE_AFTER(), hook.MAX_STALE_AFTER()));
        closedStaleThreshold = uint32(bound(closedStaleThreshold, hook.MIN_STALE_AFTER(), hook.MAX_STALE_AFTER()));
        ramp = uint16(bound(ramp, 0, hook.MAX_RAMP_SECONDS()));
        PoolKey memory key = _hookKey(60);

        if (baseFee > closedFee || closedFee > staleFee) {
            vm.expectRevert(StockHoursHook.FeeOrderInvalid.selector);
            hook.configurePool(
                key, baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, ramp, address(oracle)
            );
        } else if (closedStaleThreshold < staleAfter) {
            vm.expectRevert(StockHoursHook.StaleAfterOutOfBounds.selector);
            hook.configurePool(
                key, baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, ramp, address(oracle)
            );
        } else {
            hook.configurePool(
                key, baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, ramp, address(oracle)
            );
            assertEq(hook.getPoolConfig(key.toId()).closedStaleThreshold, closedStaleThreshold);
        }
    }

    function testFuzz_strangerCannotSetHoliday(address stranger, uint8 kind) public {
        vm.assume(stranger != address(this));
        kind = uint8(bound(kind, 0, 2));
        vm.prank(stranger);
        vm.expectRevert(StockHoursHook.NotOwner.selector);
        hook.setHoliday(20260618, kind);
    }

    /// @notice Friday 16:00 through Monday 09:30. Closed hours keep Friday's print; Monday's open does not.
    function test_weekend_fridayCloseToMondayOpen() public {
        PoolKey memory key = _withDefaults();
        uint256 fridayClose = 1_781_899_200; // Fri 19 Jun 2026 16:00 EDT
        uint256 mondayOpen = 1_782_135_000; // Mon 22 Jun 2026 09:30 EDT

        _fresh(fridayClose);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(status.nyDate, 20260619);
        assertFalse(status.marketOpen);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);

        vm.warp(1_781_971_200); // Sat 20 Jun 2026 12:00 EDT
        oracle.set(100e8, fridayClose);
        status = hook.getStatus(key.toId());
        assertEq(status.weekday, 6);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);

        vm.warp(1_782_057_600); // Sun 21 Jun 2026 12:00 EDT
        status = hook.getStatus(key.toId());
        assertEq(status.weekday, 0);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertLt(status.oracleAge, 4 days);

        vm.warp(mondayOpen);
        status = hook.getStatus(key.toId());
        assertTrue(status.marketOpen);
        assertGt(status.oracleAge, 1 hours);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        oracle.setRevert(true);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertFalse(status.oracleOk);
    }

    /// @notice Thanksgiving 2026 is closed. The next day is an early close, and the session uses the one-hour window.
    function test_thanksgiving2026_closedThenEarlyClose() public {
        PoolKey memory key = _withDefaults();

        vm.warp(THANKSGIVING);
        oracle.set(100e8, THANKSGIVING - 2 hours);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(status.nyDate, 20261126);
        assertEq(status.dayKind, NyseTime.DAY_CLOSED);
        assertFalse(status.marketOpen);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);

        oracle.set(100e8, THANKSGIVING - 4 days - 1);
        status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        _fresh(BLACK_FRIDAY_OPEN);
        status = hook.getStatus(key.toId());
        assertEq(status.nyDate, 20261127);
        assertTrue(status.earlyClose);
        assertTrue(status.marketOpen);
        assertEq(status.sessionClose, 46_800);
        assertEq(status.fee, 3_000);

        // The early-close morning is a regular session, so a two-hour-old print is stale.
        oracle.set(100e8, BLACK_FRIDAY_OPEN - 2 hours);
        status = hook.getStatus(key.toId());
        assertTrue(status.marketOpen);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        vm.warp(BLACK_FRIDAY_CLOSE);
        status = hook.getStatus(key.toId());
        assertFalse(status.marketOpen);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);
    }

    /// @notice The weekend around each 2026 DST change uses the closed-hours window. Monday's open uses one hour.
    function test_dst2026_weekendUsesClosedThreshold() public {
        PoolKey memory key = _withDefaults();

        uint256 springFridayClose = 1_772_830_800; // Fri 6 Mar 2026 16:00 EST
        vm.warp(1_772_985_600); // Sun 8 Mar 2026 12:00 EDT, after the spring jump
        oracle.set(100e8, springFridayClose);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertTrue(status.isDst);
        assertEq(status.weekday, 0);
        assertFalse(status.marketOpen);
        assertLt(status.oracleAge, 4 days);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(status.fee, 10_000);

        vm.warp(1_773_063_000); // Mon 9 Mar 2026 09:30 EDT
        status = hook.getStatus(key.toId());
        assertTrue(status.isDst);
        assertTrue(status.marketOpen);
        assertGt(status.oracleAge, 1 hours);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        uint256 fallFridayClose = 1_793_390_400; // Fri 30 Oct 2026 16:00 EDT
        vm.warp(1_793_552_400); // Sun 1 Nov 2026 12:00 EST, after the fall jump
        oracle.set(100e8, fallFridayClose);
        status = hook.getStatus(key.toId());
        assertFalse(status.isDst);
        assertEq(status.weekday, 0);
        assertFalse(status.marketOpen);
        assertLt(status.oracleAge, 4 days);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Closed));

        vm.warp(1_793_629_800); // Mon 2 Nov 2026 09:30 EST
        status = hook.getStatus(key.toId());
        assertFalse(status.isDst);
        assertTrue(status.marketOpen);
        assertGt(status.oracleAge, 1 hours);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);
    }

    function test_chainlinkSequencerDownIsStale() public {
        MockAggregator feed = new MockAggregator();
        MockAggregator sequencer = new MockAggregator();
        feed.set(100e8, OPEN);
        sequencer.set(1, OPEN);
        sequencer.setStartedAt(OPEN - 1 days);
        ChainlinkOracleAdapter adapter =
            new ChainlinkOracleAdapter(address(feed), address(sequencer), 1 hours, 24 hours);

        PoolKey memory key = _hookKey(60);
        // 24h heartbeat: two hours of silence during the session is still fresh.
        hook.configurePool(key, 3_000, 10_000, 30_000, 24 hours, 4 days, 0, address(adapter));
        vm.warp(OPEN);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertFalse(status.oracleOk);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(status.fee, 30_000);

        sequencer.set(0, OPEN);
        sequencer.setStartedAt(OPEN - 2 hours);
        vm.warp(OPEN + 2 hours);
        feed.set(100e8, OPEN);
        status = hook.getStatus(key.toId());
        assertTrue(status.oracleOk);
        assertEq(status.oracleAge, 2 hours);
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Open));
        assertEq(status.fee, 3_000);
    }

    function _withDefaults() internal returns (PoolKey memory key) {
        key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
    }
}
