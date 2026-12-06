// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {LimitOrderBook} from "../src/libraries/LimitOrderBook.sol";

/// @notice Place, cancel, claim, and match against the book. No PoolManager yet.
contract LimitOrderBookTest is Test {
    using PoolIdLibrary for PoolKey;

    BookHarness internal book;
    MockERC20 internal token0;
    MockERC20 internal token1;
    PoolKey internal key;
    uint160 internal poolSqrt;
    address internal maker = address(0xA11A);

    function setUp() public {
        book = new BookHarness();
        MockERC20 a = new MockERC20("Tokenized stock", "cSTK", 18);
        MockERC20 b = new MockERC20("USD coin", "USDC", 18);
        if (address(a) > address(b)) (a, b) = (b, a);
        token0 = a;
        token1 = b;
        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });
        poolSqrt = TickMath.getSqrtPriceAtTick(0);
        token0.mint(maker, 1e30);
        token1.mint(maker, 1e30);
        vm.startPrank(maker);
        token0.approve(address(book), type(uint256).max);
        token1.approve(address(book), type(uint256).max);
        vm.stopPrank();
    }

    function test_placeCancelRestoresTheDeposit() public {
        uint128 amount = 25e18;
        vm.prank(maker);
        uint256 id = book.place(key, true, -120, amount);
        assertEq(token0.balanceOf(maker), 1e30 - amount);
        assertEq(token0.balanceOf(address(book)), amount);

        (address owner, PoolId poolId, int24 tick, bool zeroForOne, bool live, uint128 remaining, uint128 claimable) =
            book.getOrder(id);
        assertEq(owner, maker);
        assertEq(PoolId.unwrap(poolId), PoolId.unwrap(key.toId()));
        assertEq(tick, -120);
        assertTrue(zeroForOne);
        assertTrue(live);
        assertEq(remaining, amount);
        assertEq(claimable, 0);
        (bool active, int24 best) = book.bestTick(key.toId(), true);
        assertTrue(active);
        assertEq(best, -120);

        vm.prank(maker);
        uint128 returned = book.cancel(key, id);
        assertEq(returned, amount);
        assertEq(token0.balanceOf(maker), 1e30);
        (,,,, live, remaining,) = book.getOrder(id);
        assertFalse(live);
        assertEq(remaining, 0);
        (active,) = book.bestTick(key.toId(), true);
        assertFalse(active);
    }

    function test_rejectsZeroAmountBadTickStrangerAndDoubleCancel() public {
        vm.prank(maker);
        vm.expectRevert(LimitOrderBook.ZeroAmount.selector);
        book.place(key, false, 0, 0);

        vm.prank(maker);
        vm.expectRevert(LimitOrderBook.TickOutOfRange.selector);
        book.place(key, false, TickMath.MAX_TICK + 1, 1);

        vm.prank(maker);
        uint256 id = book.place(key, false, 60, 1e18);

        vm.prank(address(0xBEEF));
        vm.expectRevert(LimitOrderBook.NotOrderOwner.selector);
        book.cancel(key, id);

        vm.prank(maker);
        book.cancel(key, id);
        vm.prank(maker);
        vm.expectRevert(LimitOrderBook.NothingToCancel.selector);
        book.cancel(key, id);

        vm.expectRevert(LimitOrderBook.OrderNotFound.selector);
        book.cancel(key, 99);
        vm.prank(maker);
        vm.expectRevert(LimitOrderBook.NothingToClaim.selector);
        book.claim(key, id);
    }

    function test_bestTickTracksBothSides() public {
        vm.startPrank(maker);
        book.place(key, true, 100, 1);
        book.place(key, true, -100, 1);
        book.place(key, true, 0, 1);
        book.place(key, false, -60, 1);
        book.place(key, false, 60, 1);
        vm.stopPrank();

        (bool active, int24 tick) = book.bestTick(key.toId(), true);
        assertTrue(active);
        assertEq(tick, -100, "sell token0: lowest tick is best");
        (active, tick) = book.bestTick(key.toId(), false);
        assertTrue(active);
        assertEq(tick, 60, "sell token1: highest tick is best");

        vm.prank(maker);
        book.cancel(key, 2); // the -100 order, second place
        (, tick) = book.bestTick(key.toId(), true);
        assertEq(tick, 0);
    }

    function test_fifoAndPartialMatchAtThePoolPrice() public {
        vm.startPrank(maker);
        uint256 first = book.place(key, false, 0, 400);
        uint256 second = book.place(key, false, 0, 500);
        vm.stopPrank();

        (uint128 takerIn, uint128 takerOut) = book.matchResting(key.toId(), true, true, 700, poolSqrt, poolSqrt - 1);
        assertEq(takerIn, 700);
        assertEq(takerOut, 700);

        (,,,,, uint128 remaining, uint128 claimable) = book.getOrder(first);
        assertEq(remaining, 0);
        assertEq(claimable, 400);
        (,,,,, remaining, claimable) = book.getOrder(second);
        assertEq(remaining, 200);
        assertEq(claimable, 300);

        token0.mint(address(book), claimable);
        vm.prank(maker);
        assertEq(book.claim(key, second), 300);
        assertEq(token0.balanceOf(maker), 1e30 + 300);
        (,,,,, remaining, claimable) = book.getOrder(second);
        assertEq(remaining, 200);
        assertEq(claimable, 0);

        vm.prank(maker);
        assertEq(book.cancel(key, second), 200);
        assertEq(token1.balanceOf(maker), 1e30 - 400 - 500 + 200);
    }

    function test_betterTickFillsFirstAndAWorseTickDoesNot() public {
        vm.startPrank(maker);
        uint256 worse = book.place(key, false, -120, 1e18);
        uint256 better = book.place(key, false, 120, 2e18);
        uint256 sameSide = book.place(key, true, -120, 1e18);
        vm.stopPrank();

        uint256 expectedOut = LimitOrderBook.quoteExactInput(true, 120, 1e18);
        assertGt(expectedOut, 1e18, "a higher tick pays the taker more token1");
        assertLt(expectedOut, 2e18);

        (uint128 takerIn, uint128 takerOut) = book.matchResting(key.toId(), true, true, 1e18, poolSqrt, poolSqrt - 1);
        assertEq(takerIn, 1e18);
        assertEq(takerOut, expectedOut);

        (,,,,, uint128 remaining,) = book.getOrder(better);
        assertEq(remaining, 2e18 - expectedOut);
        (,,,,, remaining,) = book.getOrder(worse);
        assertEq(remaining, 1e18, "below the pool price stays resting");
        (,,,,, remaining,) = book.getOrder(sameSide);
        assertEq(remaining, 1e18, "same-direction order is not the other side");
    }

    function test_exactOutputStopsAtTheMakerSize() public {
        vm.prank(maker);
        book.place(key, false, 0, 40);
        (uint128 takerIn, uint128 takerOut) = book.matchResting(key.toId(), true, false, 100, poolSqrt, poolSqrt - 1);
        assertEq(takerOut, 40);
        assertEq(takerIn, 40);
    }

    function test_invalidPriceLimitDoesNotMatch() public {
        vm.prank(maker);
        book.place(key, false, 0, 1e18);
        (uint128 takerIn, uint128 takerOut) = book.matchResting(key.toId(), true, true, 1e18, poolSqrt, poolSqrt);
        assertEq(takerIn, 0);
        assertEq(takerOut, 0);
        (,,,,, uint128 remaining,) = book.getOrder(1);
        assertEq(remaining, 1e18);
    }

    function test_reentrancyDuringPullRevertsAndLeavesNoOrder() public {
        ReenteringToken evil = new ReenteringToken();
        MockERC20 other = new MockERC20("other", "OTH", 18);
        Currency c0;
        Currency c1;
        bool zeroForOne;
        if (address(evil) < address(other)) {
            c0 = Currency.wrap(address(evil));
            c1 = Currency.wrap(address(other));
            zeroForOne = true;
        } else {
            c0 = Currency.wrap(address(other));
            c1 = Currency.wrap(address(evil));
            zeroForOne = false;
        }
        PoolKey memory evilKey = PoolKey({
            currency0: c0, currency1: c1, fee: LPFeeLibrary.DYNAMIC_FEE_FLAG, tickSpacing: 60, hooks: IHooks(address(0))
        });
        evil.mint(maker, 10e18);
        evil.arm(book, evilKey);
        vm.startPrank(maker);
        evil.approve(address(book), type(uint256).max);
        vm.expectRevert(LimitOrderBook.Reentrancy.selector);
        book.place(evilKey, zeroForOne, 0, 1e18);
        vm.stopPrank();
        (address owner,,,,,,) = book.getOrder(1);
        assertEq(owner, address(0));
        assertEq(evil.balanceOf(maker), 10e18);

        vm.prank(maker);
        uint256 id = book.place(key, false, 0, 1e18);
        assertGt(id, 0);
    }

    function test_tickCapAndPerTickCap() public {
        vm.startPrank(maker);
        for (int24 tick = 0; tick < 32; ++tick) {
            book.place(key, false, tick, 1);
        }
        vm.expectRevert(LimitOrderBook.BookTooDeep.selector);
        book.place(key, false, 32, 1);
        for (uint256 i; i < 32; ++i) {
            book.place(key, true, 0, 1);
        }
        vm.expectRevert(LimitOrderBook.BookTooDeep.selector);
        book.place(key, true, 0, 1);
        vm.stopPrank();
    }

    function testFuzz_roundTripNeverPaysTheTakerExtra(int24 tick, uint128 amount) public pure {
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        amount = uint128(bound(amount, 1, 1e24));
        uint256 out = LimitOrderBook.quoteExactInput(true, tick, amount);
        if (out == 0 || out > type(uint128).max) return;
        uint256 back = LimitOrderBook.quoteExactInput(false, tick, uint128(out));
        assertLe(back, amount);
    }

    function testFuzz_matchPaysTheQuoteAndLeavesTheRest(uint128 deposit, uint128 swapIn) public {
        deposit = uint128(bound(deposit, 1, 1e24));
        swapIn = uint128(bound(swapIn, 1, 1e24));
        vm.prank(maker);
        uint256 id = book.place(key, false, 0, deposit);
        (uint128 takerIn, uint128 takerOut) = book.matchResting(key.toId(), true, true, swapIn, poolSqrt, poolSqrt - 1);
        uint256 expect = swapIn > deposit ? deposit : swapIn;
        assertEq(takerIn, expect);
        assertEq(takerOut, expect);
        (,,,,, uint128 remaining, uint128 claimable) = book.getOrder(id);
        assertEq(remaining, deposit - expect);
        assertEq(claimable, expect);
    }
}

contract BookHarness {
    using LimitOrderBook for LimitOrderBook.State;

    LimitOrderBook.State internal state;

    function place(PoolKey calldata key, bool zeroForOne, int24 tick, uint128 amount) external returns (uint256) {
        return state.place(key, msg.sender, zeroForOne, tick, amount);
    }

    function cancel(PoolKey calldata key, uint256 orderId) external returns (uint128) {
        return state.cancel(key, orderId, msg.sender);
    }

    function claim(PoolKey calldata key, uint256 orderId) external returns (uint128) {
        return state.claim(key, orderId, msg.sender);
    }

    function getOrder(uint256 orderId) external view returns (address, PoolId, int24, bool, bool, uint128, uint128) {
        return state.getOrder(orderId);
    }

    function bestTick(PoolId id, bool zeroForOne) external view returns (bool, int24) {
        return state.bestTick(id, zeroForOne);
    }

    function matchResting(
        PoolId id,
        bool swapZeroForOne,
        bool exactInput,
        uint256 amount,
        uint160 poolSqrt,
        uint160 limitSqrt
    ) external returns (uint128, uint128) {
        return state.matchResting(id, swapZeroForOne, exactInput, amount, poolSqrt, limitSqrt);
    }
}

/// @dev Calls cancel from `transferFrom` so the book lock has to hold.
contract ReenteringToken is MockERC20 {
    BookHarness internal harness;
    PoolKey internal key;
    bool internal armed;

    constructor() MockERC20("Reenter", "RE", 18) {}

    function arm(BookHarness harness_, PoolKey memory key_) external {
        harness = harness_;
        key = key_;
        armed = true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (armed) {
            armed = false;
            harness.cancel(key, 1);
        }
        return super.transferFrom(from, to, amount);
    }
}
