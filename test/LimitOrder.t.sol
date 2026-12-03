// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {LimitOrderBook} from "../src/libraries/LimitOrderBook.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {Fixture} from "./Fixture.sol";

/// @notice Limit orders fill only during an open session with a fresh oracle, and they fill before the pool.
contract LimitOrderTest is Fixture {
    using PoolIdLibrary for PoolKey;
    using BalanceDeltaLibrary for BalanceDelta;

    uint256 internal constant OPEN = 1_781_703_000; // Wed 17 Jun 2026 09:30 EDT
    uint256 internal constant SATURDAY = 1_781_971_200; // Sat 20 Jun 2026 12:00 EDT
    bytes32 internal constant SWAP_EVENT =
        keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    address internal agentA = address(0xA11A);
    address internal agentB = address(0xB0B);

    function test_placeCancelAndClaimAccess() public {
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        MockERC20 t1 = MockERC20(Currency.unwrap(key.currency1));
        t1.mint(agentA, 10e18);
        vm.prank(agentA);
        t1.approve(address(hook), type(uint256).max);

        vm.prank(agentA);
        vm.expectRevert(LimitOrderBook.ZeroAmount.selector);
        hook.placeLimitOrder(key, false, 0, 0);

        PoolKey memory unregistered = _hookKey(60);
        vm.prank(agentA);
        vm.expectRevert(StockHoursHook.PoolNotRegistered.selector);
        hook.placeLimitOrder(unregistered, false, 0, 1);

        PoolKey memory other = PoolKey({
            currency0: key.currency0,
            currency1: key.currency1,
            fee: key.fee,
            tickSpacing: key.tickSpacing,
            hooks: IHooks(address(0))
        });
        vm.prank(agentA);
        vm.expectRevert(StockHoursHook.HookMismatch.selector);
        hook.placeLimitOrder(other, false, 0, 1);

        vm.prank(agentA);
        uint256 id = hook.placeLimitOrder(key, false, 0, 4e18);
        assertEq(t1.balanceOf(agentA), 6e18);

        vm.prank(agentB);
        vm.expectRevert(LimitOrderBook.NotOrderOwner.selector);
        hook.cancelLimitOrder(key, id);
        vm.prank(agentB);
        vm.expectRevert(LimitOrderBook.NotOrderOwner.selector);
        hook.claimLimitOrder(key, id);

        vm.prank(agentA);
        assertEq(hook.cancelLimitOrder(key, id), 4e18);
        assertEq(t1.balanceOf(agentA), 10e18);
        (address owner,,,,, uint128 remaining, uint128 claimable) = hook.getLimitOrder(id);
        assertEq(owner, agentA);
        assertEq(remaining, 0);
        assertEq(claimable, 0);
    }

    function test_closedSessionDoesNotFillUntilTheOpen() public {
        PoolKey memory key = _initHookPool();
        _fresh(SATURDAY);
        uint256 id = _place(key, false, 0, 1e18);

        vm.recordLogs();
        BalanceDelta closedDelta = _swap(key, -1e15);
        assertEq(_lastSwapFee(), 10_000);
        assertEq(_remaining(id), 1e18);
        assertGt(closedDelta.amount1(), 0);
        (uint160 afterClosed,,,) = StateLibrary.getSlot0(manager, key.toId());

        _fresh(OPEN);
        BalanceDelta openDelta = _swap(key, -1e18);
        assertEq(_remaining(id), 0);
        assertEq(_claimable(id), 1e18);
        assertEq(openDelta.amount0(), -1e18);
        assertEq(openDelta.amount1(), 1e18, "the open fill trades at the maker tick, with no pool fee");
        (uint160 afterOpen,,,) = StateLibrary.getSlot0(manager, key.toId());
        assertEq(afterOpen, afterClosed, "a full fill does not move the pool");

        MockERC20 t0 = MockERC20(Currency.unwrap(key.currency0));
        vm.prank(agentA);
        assertEq(hook.claimLimitOrder(key, id), 1e18);
        assertEq(t0.balanceOf(agentA), 1e18);
    }

    function test_stalePriceDoesNotFill() public {
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        uint256 id = _place(key, false, 0, 1e18);

        vm.warp(OPEN + 2 hours);
        vm.recordLogs();
        _swap(key, -1e15);
        assertEq(_lastSwapFee(), 30_000);
        assertEq(_remaining(id), 1e18);

        oracle.set(100e8, OPEN + 2 hours);
        _swap(key, -1e18);
        assertEq(_remaining(id), 0);
        assertEq(_claimable(id), 1e18);
    }

    function test_staleVolatilityDoesNotFill() public {
        PoolKey memory key = _initHookPool();
        VolatilityOracle vol = new VolatilityOracle(address(this));
        vol.setKeeper(address(this), true);
        hook.configureVolatility(key, address(vol), 10_000, 2_000, 8_000);
        _fresh(OPEN);
        uint256 id = _place(key, false, 60, 1e18);

        vm.recordLogs();
        _swap(key, -1e15);
        assertEq(_lastSwapFee(), 30_000);
        assertEq(_remaining(id), 1e18);

        vol.updateVolatility(key.toId(), 5_000);
        vm.recordLogs();
        BalanceDelta delta = _swap(key, -2e17);
        assertEq(_lastSwapFee(), 6_500);
        assertEq(_claimable(id), 2e17);
        assertLt(_remaining(id), 1e18 - 2e17, "the maker paid more token1 than the token0 they can claim");
        assertEq(delta.amount0(), -2e17);
        assertGt(delta.amount1(), 2e17, "tick 60 pays the taker more token1 than a 1:1 print");
    }

    function test_agentToAgent_priorityFillThenPool() public {
        PoolKey memory booked = _initHookPool();
        PoolKey memory plain = _initHookPool();
        _fresh(OPEN);
        uint128 resting = 4e14;
        uint256 id = _place(booked, false, 0, resting);

        MockERC20 b0 = MockERC20(Currency.unwrap(booked.currency0));
        MockERC20 b1 = MockERC20(Currency.unwrap(booked.currency1));
        b0.mint(agentB, 10e18);
        b1.mint(agentB, 10e18);
        vm.startPrank(agentB);
        b0.approve(address(swapRouter), type(uint256).max);
        b1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();

        (uint160 start,,,) = StateLibrary.getSlot0(manager, booked.toId());
        vm.recordLogs();
        BalanceDelta throughBook = _swapFrom(agentB, booked, true, -1e15);
        assertEq(_lastSwapFee(), 3_000, "the pool remainder still pays the open trading fee");
        assertEq(throughBook.amount0(), -1e15);
        assertEq(_remaining(id), 0);
        assertEq(_claimable(id), resting);

        BalanceDelta onlyPool = _swap(plain, -1e15);
        assertGt(throughBook.amount1(), onlyPool.amount1(), "the matched size is not charged the pool trading fee");

        (uint160 bookedSqrt,,,) = StateLibrary.getSlot0(manager, booked.toId());
        (uint160 plainSqrt,,,) = StateLibrary.getSlot0(manager, plain.toId());
        assertLt(bookedSqrt, start);
        assertGt(bookedSqrt, plainSqrt, "the pool moves only by the unfilled remainder");

        vm.prank(agentA);
        hook.claimLimitOrder(booked, id);
        assertEq(MockERC20(Currency.unwrap(booked.currency0)).balanceOf(agentA), resting);
    }

    function test_partialOrderAndExactOutput() public {
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        uint256 id = _place(key, false, 0, 1e18);

        BalanceDelta exactOut = _swapFrom(address(this), key, true, 4e14);
        assertEq(exactOut.amount1(), 4e14);
        assertEq(exactOut.amount0(), -4e14);
        assertEq(_remaining(id), 1e18 - 4e14);
        assertEq(_claimable(id), 4e14);
        (uint160 sqrtAfter,,,) = StateLibrary.getSlot0(manager, key.toId());
        assertEq(sqrtAfter, SQRT_PRICE_1_1);

        vm.prank(agentA);
        assertEq(hook.cancelLimitOrder(key, id), 1e18 - 4e14);
        vm.prank(agentA);
        assertEq(hook.claimLimitOrder(key, id), 4e14);
    }

    function test_oneForZeroSwapFillsAToken0Order() public {
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        MockERC20 t0 = MockERC20(Currency.unwrap(key.currency0));
        t0.mint(agentA, 5e18);
        vm.prank(agentA);
        t0.approve(address(hook), type(uint256).max);
        vm.prank(agentA);
        uint256 id = hook.placeLimitOrder(key, true, 0, 2e18);

        BalanceDelta delta = _swapFrom(address(this), key, false, -2e18);
        assertEq(delta.amount1(), -2e18);
        assertEq(delta.amount0(), 2e18);
        assertEq(_remaining(id), 0);
        (uint160 sqrtAfter,,,) = StateLibrary.getSlot0(manager, key.toId());
        assertEq(sqrtAfter, SQRT_PRICE_1_1);
    }

    function test_sameSideOrderDoesNotFill() public {
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        uint256 id = _place(key, true, 0, 1e18);
        _swap(key, -1e15);
        assertEq(_remaining(id), 1e18);
        (bool active, int24 tick) = hook.bestLimitTick(key.toId(), true);
        assertTrue(active);
        assertEq(tick, 0);
    }

    function test_reentrancyOnPlaceCannotCancel() public {
        HookReenter evil = new HookReenter();
        MockERC20 other = new MockERC20("USD coin", "USDC", 18);
        (Currency c0, Currency c1, bool zeroForOne) = address(evil) < address(other)
            ? (Currency.wrap(address(evil)), Currency.wrap(address(other)), true)
            : (Currency.wrap(address(other)), Currency.wrap(address(evil)), false);
        PoolKey memory key =
            PoolKey({currency0: c0, currency1: c1, fee: keyFee(), tickSpacing: 60, hooks: IHooks(address(hook))});
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        evil.mint(agentA, 5e18);
        evil.arm(hook, key);
        vm.startPrank(agentA);
        evil.approve(address(hook), type(uint256).max);
        vm.expectRevert(LimitOrderBook.Reentrancy.selector);
        hook.placeLimitOrder(key, zeroForOne, 0, 1e18);
        vm.stopPrank();
        (address owner,,,,,,) = hook.getLimitOrder(1);
        assertEq(owner, address(0));
        assertEq(evil.balanceOf(agentA), 5e18);
    }

    /// @notice Same-transaction cost of a swap that fills a resting order, versus the same hook with an empty book.
    function test_snapshot_swapGas_limitFill() public {
        vm.pauseGasMetering();
        PoolKey memory booked = _initHookPool();
        PoolKey memory empty = _initHookPool();
        _fresh(OPEN);
        _place(booked, false, 0, 1e18);
        vm.resumeGasMetering();

        _swap(empty, -4e14);
        uint256 emptyFirst = vm.lastCallGas().gasTotalUsed;
        _swap(booked, -4e14);
        uint256 fillFirst = vm.lastCallGas().gasTotalUsed;
        _swap(empty, -4e14);
        uint256 emptyWarm = vm.lastCallGas().gasTotalUsed;
        _swap(booked, -4e14);
        uint256 fillWarm = vm.lastCallGas().gasTotalUsed;

        console2.log("same-tx limit fill first");
        console2.log(fillFirst);
        console2.log("same-tx empty book first");
        console2.log(emptyFirst);
        console2.log("same-tx limit fill repeat");
        console2.log(fillWarm);
        console2.log("same-tx empty book repeat");
        console2.log(emptyWarm);
        console2.log("fill repeat overhead");
        console2.log(fillWarm - emptyWarm);

        if (vm.isContext(VmSafe.ForgeContext.Coverage)) return;
        vm.snapshotValue("limitFillFirst", fillFirst);
        vm.snapshotValue("limitFillWarm", fillWarm);
        vm.snapshotValue("limitFillOverhead", fillWarm - emptyWarm);
        assertEq(fillFirst, 220_457);
        assertEq(emptyFirst, 185_074);
        assertEq(fillWarm, 192_656);
        assertEq(emptyWarm, 154_067);
        assertEq(fillWarm - emptyWarm, 38_589);
        assertEq(fillFirst - emptyFirst, 35_383);
    }

    function test_runtimeFitsUnderTheContractLimit() public view {
        uint256 size;
        address hookAddr = address(hook);
        assembly {
            size := extcodesize(hookAddr)
        }
        assertEq(size, 20_341);
        assertLt(size, 24_576);
    }

    function testFuzz_closedSessionKeepsTheOrder(uint128 amount) public {
        amount = uint128(bound(amount, 1, 1e21));
        PoolKey memory key = _initHookPool();
        _fresh(SATURDAY);
        uint256 id = _place(key, false, 120, amount);
        int256 swapSize = -int256(uint256(amount > 1e15 ? 1e15 : amount));
        _swap(key, swapSize);
        assertEq(_remaining(id), amount);
        assertEq(_claimable(id), 0);
    }

    function testFuzz_openFillIsBoundedByTheOrder(uint128 deposit, uint128 swapIn) public {
        deposit = uint128(bound(deposit, 1, 1e21));
        swapIn = uint128(bound(swapIn, 1, 1e21));
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        uint256 id = _place(key, false, 0, deposit);
        uint128 spend = swapIn > 1e18 ? 1e18 : swapIn;
        BalanceDelta delta = _swap(key, -int256(uint256(spend)));
        uint128 filled = spend > deposit ? deposit : spend;
        assertEq(_remaining(id), deposit - filled);
        assertEq(_claimable(id), filled);
        assertEq(delta.amount0(), -int256(uint256(spend)));
        assertGe(delta.amount1(), int256(uint256(filled)));
    }

    function _place(PoolKey memory key, bool zeroForOne, int24 tick, uint128 amount) internal returns (uint256 id) {
        MockERC20 token = MockERC20(Currency.unwrap(zeroForOne ? key.currency0 : key.currency1));
        token.mint(agentA, amount);
        vm.startPrank(agentA);
        token.approve(address(hook), type(uint256).max);
        id = hook.placeLimitOrder(key, zeroForOne, tick, amount);
        vm.stopPrank();
    }

    function _remaining(uint256 id) internal view returns (uint128 remaining) {
        (,,,,, remaining,) = hook.getLimitOrder(id);
    }

    function _claimable(uint256 id) internal view returns (uint128 claimable) {
        (,,,,,, claimable) = hook.getLimitOrder(id);
    }

    function _swapFrom(address trader, PoolKey memory key, bool zeroForOne, int256 amount)
        internal
        returns (BalanceDelta delta)
    {
        vm.prank(trader);
        delta = swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amount,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _lastSwapFee() internal returns (uint24 fee) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = SWAP_EVENT;
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics.length > 0 && logs[i - 1].topics[0] == topic) {
                (,,,,, fee) = abi.decode(logs[i - 1].data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("swap event missing");
    }

    function keyFee() internal pure returns (uint24) {
        return 0x800000;
    }
}

/// @dev `transferFrom` calls `cancelLimitOrder` so the book lock has to hold.
contract HookReenter is MockERC20 {
    StockHoursHook internal hook;
    PoolKey internal key;
    bool internal armed;

    constructor() MockERC20("Reenter", "RE", 18) {}

    function arm(StockHoursHook hook_, PoolKey memory key_) external {
        hook = hook_;
        key = key_;
        armed = true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (armed) {
            armed = false;
            hook.cancelLimitOrder(key, 1);
        }
        return super.transferFrom(from, to, amount);
    }
}
