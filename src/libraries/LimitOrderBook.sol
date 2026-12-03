// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title LimitOrderBook
/// @notice Resting limit orders custodied by the hook. The hook calls `fillResting` from `beforeSwap` only while
///         the NYSE session is open and the oracle is fresh. This library does not read the clock.
/// @dev Orders at one tick are a FIFO queue. The best tick is the lowest on the zeroForOne side and the highest
///      on the other side. A fill trades at the maker's tick. Rounding leaves a fractional wei with the maker.
///      The heavy functions are public so the hook delegatecalls them and stays under the bytecode limit.
library LimitOrderBook {
    using PoolIdLibrary for PoolKey;

    uint256 internal constant Q96 = 2 ** 96;
    /// @dev BeforeSwapDelta packs each leg into an int128.
    uint256 internal constant MAX_DELTA = uint256(uint128(type(int128).max));
    uint8 internal constant MAX_FILLS = 8;
    uint8 internal constant MAX_TICKS = 32;
    uint8 internal constant MAX_PER_TICK = 32;

    struct Order {
        address owner;
        int24 tick;
        bool zeroForOne;
        bool live;
        uint128 inputRemaining;
        uint128 outputClaimable;
        uint128 nextId;
        PoolId poolId;
    }

    struct Side {
        int24 bestTick;
        uint16 tickCount;
        bool active;
        mapping(int24 tick => int24 nextTick) nextTick;
        mapping(int24 tick => bool hasNext) hasNext;
        mapping(int24 tick => bool occupied) occupied;
        mapping(int24 tick => uint8 length) length;
        mapping(int24 tick => uint128 head) head;
        mapping(int24 tick => uint128 tail) tail;
    }

    /// @dev `lock == 1` while tokens move. A callback cannot place, cancel, claim, or fill again.
    struct State {
        uint128 nextId;
        uint8 lock;
        mapping(uint256 id => Order) orders;
        mapping(PoolId id => mapping(bool zeroForOne => Side)) sides;
    }

    event LimitOrderPlaced(
        PoolId indexed poolId,
        uint256 indexed orderId,
        address indexed owner,
        bool zeroForOne,
        int24 tick,
        uint128 amount
    );
    event LimitOrderCancelled(PoolId indexed poolId, uint256 indexed orderId, uint128 inputReturned);
    event LimitOrderClaimed(PoolId indexed poolId, uint256 indexed orderId, uint128 outputAmount);
    /// @notice `makerReceived` is the taker input now claimable. `makerPaid` is the maker's tokens consumed.
    event LimitOrderFilled(PoolId indexed poolId, uint256 indexed orderId, uint128 makerReceived, uint128 makerPaid);

    error ZeroAmount();
    error TickOutOfRange();
    error BookTooDeep();
    error OrderNotFound();
    error NotOrderOwner();
    error NothingToCancel();
    error NothingToClaim();
    error NativeNotSupported();
    error TransferFailed();
    error Reentrancy();

    /// @dev Inlined into the hook so an empty book does not delegatecall.
    function hasResting(State storage self, PoolId id, bool zeroForOne) internal view returns (bool) {
        return self.sides[id][zeroForOne].active;
    }

    function place(State storage self, PoolKey calldata key, address owner, bool zeroForOne, int24 tick, uint128 amount)
        public
        returns (uint256 orderId)
    {
        if (self.lock == 1) revert Reentrancy();
        if (amount == 0) revert ZeroAmount();
        if (tick < TickMath.MIN_TICK || tick > TickMath.MAX_TICK) revert TickOutOfRange();
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        if (Currency.unwrap(input) == address(0)) revert NativeNotSupported();

        self.lock = 1;
        orderId = _enqueue(self, key.toId(), owner, zeroForOne, tick, amount);
        _pull(input, owner, amount);
        self.lock = 0;
        emit LimitOrderPlaced(key.toId(), orderId, owner, zeroForOne, tick, amount);
    }

    function cancel(State storage self, PoolKey calldata key, uint256 orderId, address caller)
        public
        returns (uint128 inputReturned)
    {
        if (self.lock == 1) revert Reentrancy();
        Order storage order = self.orders[orderId];
        if (order.owner == address(0)) revert OrderNotFound();
        if (caller != order.owner) revert NotOrderOwner();
        if (PoolId.unwrap(order.poolId) != PoolId.unwrap(key.toId())) revert OrderNotFound();
        inputReturned = order.inputRemaining;
        if (inputReturned == 0 || !order.live) revert NothingToCancel();

        self.lock = 1;
        order.inputRemaining = 0;
        _unlink(self, self.sides[order.poolId][order.zeroForOne], orderId);
        Currency input = order.zeroForOne ? key.currency0 : key.currency1;
        input.transfer(order.owner, inputReturned);
        self.lock = 0;
        emit LimitOrderCancelled(order.poolId, orderId, inputReturned);
    }

    /// @notice Pays filled output to the maker. Unfilled input stays until `cancel`.
    function claim(State storage self, PoolKey calldata key, uint256 orderId, address caller)
        public
        returns (uint128 outputAmount)
    {
        if (self.lock == 1) revert Reentrancy();
        Order storage order = self.orders[orderId];
        if (order.owner == address(0)) revert OrderNotFound();
        if (caller != order.owner) revert NotOrderOwner();
        if (PoolId.unwrap(order.poolId) != PoolId.unwrap(key.toId())) revert OrderNotFound();
        outputAmount = order.outputClaimable;
        if (outputAmount == 0) revert NothingToClaim();

        self.lock = 1;
        order.outputClaimable = 0;
        // The maker sold token0 when `zeroForOne` is set, so the claim is the other token.
        Currency output = order.zeroForOne ? key.currency1 : key.currency0;
        output.transfer(order.owner, outputAmount);
        self.lock = 0;
        emit LimitOrderClaimed(order.poolId, orderId, outputAmount);
    }

    function getOrder(State storage self, uint256 orderId)
        public
        view
        returns (
            address owner,
            PoolId poolId,
            int24 tick,
            bool zeroForOne,
            bool live,
            uint128 inputRemaining,
            uint128 outputClaimable
        )
    {
        Order storage order = self.orders[orderId];
        return (
            order.owner,
            order.poolId,
            order.tick,
            order.zeroForOne,
            order.live,
            order.inputRemaining,
            order.outputClaimable
        );
    }

    function bestTick(State storage self, PoolId id, bool zeroForOne) public view returns (bool active, int24 tick) {
        Side storage side = self.sides[id][zeroForOne];
        return (side.active, side.bestTick);
    }

    /// @dev Fills opposite orders whose tick price is better than or equal to the pool, at the maker's tick.
    ///      Does not move tokens. The caller settles `takerInput` and `takerOutput`.
    function matchResting(
        State storage self,
        PoolId id,
        bool swapZeroForOne,
        bool exactInput,
        uint256 amountRemaining,
        uint160 poolSqrtPriceX96,
        uint160 sqrtPriceLimitX96
    ) public returns (uint128 takerInput, uint128 takerOutput) {
        Side storage side = self.sides[id][!swapZeroForOne];
        if (!side.active || poolSqrtPriceX96 == 0 || amountRemaining == 0) return (0, 0);
        if (swapZeroForOne) {
            if (sqrtPriceLimitX96 >= poolSqrtPriceX96) return (0, 0);
        } else if (sqrtPriceLimitX96 <= poolSqrtPriceX96) {
            return (0, 0);
        }

        Acc memory acc = Acc({remaining: amountRemaining, filledIn: 0, filledOut: 0});
        for (uint256 i; i < MAX_FILLS && acc.remaining != 0 && side.active; ++i) {
            if (!_step(self, side, swapZeroForOne, exactInput, poolSqrtPriceX96, sqrtPriceLimitX96, acc)) break;
        }
        return (uint128(acc.filledIn), uint128(acc.filledOut));
    }

    struct Acc {
        uint256 remaining;
        uint256 filledIn;
        uint256 filledOut;
    }

    function _step(
        State storage self,
        Side storage side,
        bool swapZeroForOne,
        bool exactInput,
        uint160 poolSqrtPriceX96,
        uint160 sqrtPriceLimitX96,
        Acc memory acc
    ) private returns (bool) {
        uint160 orderSqrt = TickMath.getSqrtPriceAtTick(side.bestTick);
        if (swapZeroForOne) {
            if (orderSqrt < poolSqrtPriceX96 || orderSqrt < sqrtPriceLimitX96) return false;
        } else if (orderSqrt > poolSqrtPriceX96 || orderSqrt > sqrtPriceLimitX96) {
            return false;
        }
        (uint256 pay, uint256 take) = _quoteHead(self, side, orderSqrt, swapZeroForOne, exactInput, acc.remaining);
        if (pay == 0 || take == 0) return false;
        if (acc.filledIn + pay > MAX_DELTA || acc.filledOut + take > MAX_DELTA) return false;
        _applyHead(self, side, pay, take);
        acc.filledIn += pay;
        acc.filledOut += take;
        acc.remaining -= exactInput ? pay : take;
        return true;
    }

    /// @dev Pays the makers' tokens into the PoolManager and takes the taker's tokens back to the hook.
    ///      The delta charges the swapper for that fill and leaves the rest of the swap on the AMM.
    function fillResting(
        State storage self,
        IPoolManager manager,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params
    ) public returns (BeforeSwapDelta) {
        if (self.lock == 1) revert Reentrancy();
        PoolId id = key.toId();
        if (!self.sides[id][!params.zeroForOne].active) return toBeforeSwapDelta(0, 0);

        int256 specified = params.amountSpecified;
        if (specified == type(int256).min) return toBeforeSwapDelta(0, 0);
        (uint160 poolSqrt,,,) = StateLibrary.getSlot0(manager, id);

        self.lock = 1;
        (uint128 takerInput, uint128 takerOutput) = matchResting(
            self, id, params.zeroForOne, specified < 0, _abs(specified), poolSqrt, params.sqrtPriceLimitX96
        );
        if (takerInput == 0 || takerOutput == 0) {
            self.lock = 0;
            return toBeforeSwapDelta(0, 0);
        }

        Currency input = params.zeroForOne ? key.currency0 : key.currency1;
        Currency output = params.zeroForOne ? key.currency1 : key.currency0;
        manager.sync(output);
        output.transfer(address(manager), takerOutput);
        manager.settle();
        manager.take(input, address(this), takerInput);
        self.lock = 0;

        int128 spec = specified < 0 ? int128(takerInput) : -int128(takerOutput);
        int128 unspec = specified < 0 ? -int128(takerOutput) : int128(takerInput);
        return toBeforeSwapDelta(spec, unspec);
    }

    /// @notice Taker sells token0 when `zeroForOne` is true. The output is rounded down.
    function quoteExactInput(bool zeroForOne, int24 tick, uint128 amountIn) public pure returns (uint256 amountOut) {
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);
        amountOut = zeroForOne ? _token1Out(amountIn, sqrtPriceX96) : _token0Out(amountIn, sqrtPriceX96);
    }

    function _enqueue(State storage self, PoolId poolId, address owner, bool zeroForOne, int24 tick, uint128 amount)
        private
        returns (uint256 orderId)
    {
        Side storage side = self.sides[poolId][zeroForOne];
        if (!side.occupied[tick]) {
            if (side.tickCount == MAX_TICKS) revert BookTooDeep();
            _linkTick(side, tick, zeroForOne);
            side.occupied[tick] = true;
            unchecked {
                side.tickCount += 1;
            }
        } else if (side.length[tick] == MAX_PER_TICK) {
            revert BookTooDeep();
        }

        uint128 id = self.nextId + 1;
        if (id == 0) revert BookTooDeep();
        self.nextId = id;
        orderId = id;

        Order storage order = self.orders[orderId];
        order.owner = owner;
        order.tick = tick;
        order.zeroForOne = zeroForOne;
        order.live = true;
        order.inputRemaining = amount;
        order.poolId = poolId;

        uint128 tail = side.tail[tick];
        if (tail == 0) side.head[tick] = id;
        else self.orders[tail].nextId = id;
        side.tail[tick] = id;
        unchecked {
            side.length[tick] += 1;
        }
    }

    function _linkTick(Side storage side, int24 tick, bool zeroForOne) private {
        bool lowIsBest = zeroForOne;
        if (!side.active) {
            side.active = true;
            side.bestTick = tick;
            return;
        }
        int24 best = side.bestTick;
        if (lowIsBest ? tick < best : tick > best) {
            side.nextTick[tick] = best;
            side.hasNext[tick] = true;
            side.bestTick = tick;
            return;
        }
        int24 prev = best;
        for (uint256 i; i < MAX_TICKS; ++i) {
            if (!side.hasNext[prev]) {
                side.nextTick[prev] = tick;
                side.hasNext[prev] = true;
                return;
            }
            int24 nxt = side.nextTick[prev];
            if (lowIsBest ? tick < nxt : tick > nxt) {
                side.nextTick[tick] = nxt;
                side.hasNext[tick] = true;
                side.nextTick[prev] = tick;
                return;
            }
            prev = nxt;
        }
        revert BookTooDeep();
    }

    function _unlink(State storage self, Side storage side, uint256 orderId) private {
        Order storage order = self.orders[orderId];
        int24 tick = order.tick;
        uint128 id = uint128(orderId);
        uint128 head = side.head[tick];
        bool found;
        if (head == id) {
            side.head[tick] = order.nextId;
            if (order.nextId == 0) side.tail[tick] = 0;
            found = true;
        } else {
            uint128 prev = head;
            for (uint256 i; i < MAX_PER_TICK && prev != 0; ++i) {
                uint128 nxt = self.orders[prev].nextId;
                if (nxt == id) {
                    self.orders[prev].nextId = order.nextId;
                    if (order.nextId == 0) side.tail[tick] = prev;
                    found = true;
                    break;
                }
                prev = nxt;
            }
        }
        if (!found) revert OrderNotFound();
        order.nextId = 0;
        order.live = false;
        side.length[tick] -= 1;
        if (side.length[tick] == 0) _removeTick(side, tick);
    }

    function _removeTick(Side storage side, int24 tick) private {
        if (side.bestTick == tick) {
            if (side.hasNext[tick]) side.bestTick = side.nextTick[tick];
            else side.active = false;
        } else {
            int24 prev = side.bestTick;
            for (uint256 i; i < MAX_TICKS && side.hasNext[prev]; ++i) {
                int24 nxt = side.nextTick[prev];
                if (nxt == tick) {
                    if (side.hasNext[tick]) side.nextTick[prev] = side.nextTick[tick];
                    else side.hasNext[prev] = false;
                    break;
                }
                prev = nxt;
            }
        }
        side.hasNext[tick] = false;
        side.occupied[tick] = false;
        side.tickCount -= 1;
    }

    function _quoteHead(
        State storage self,
        Side storage side,
        uint160 orderSqrt,
        bool swapZeroForOne,
        bool exactInput,
        uint256 remaining
    ) private view returns (uint256 payToMaker, uint256 takeFromMaker) {
        Order storage order = self.orders[side.head[side.bestTick]];
        uint256 makerLeft = order.inputRemaining;
        if (makerLeft == 0 || remaining == 0) return (0, 0);
        uint256 budget = remaining > MAX_DELTA ? MAX_DELTA : remaining;

        if (exactInput) {
            uint256 out = swapZeroForOne ? _token1Out(budget, orderSqrt) : _token0Out(budget, orderSqrt);
            if (out == 0) return (0, 0);
            if (out > makerLeft) {
                takeFromMaker = makerLeft;
                payToMaker = swapZeroForOne
                    ? _token0InForToken1Out(takeFromMaker, orderSqrt)
                    : _token1InForToken0Out(takeFromMaker, orderSqrt);
                if (payToMaker == 0 || payToMaker > budget) return (0, 0);
            } else {
                takeFromMaker = out;
                payToMaker = budget;
            }
        } else {
            takeFromMaker = budget > makerLeft ? makerLeft : budget;
            payToMaker = swapZeroForOne
                ? _token0InForToken1Out(takeFromMaker, orderSqrt)
                : _token1InForToken0Out(takeFromMaker, orderSqrt);
            if (payToMaker == 0 || payToMaker > MAX_DELTA) return (0, 0);
        }
        if (payToMaker > type(uint128).max || takeFromMaker > type(uint128).max) return (0, 0);
        if (uint256(order.outputClaimable) + payToMaker > type(uint128).max) return (0, 0);
    }

    function _applyHead(State storage self, Side storage side, uint256 payToMaker, uint256 takeFromMaker) private {
        uint128 head = side.head[side.bestTick];
        Order storage order = self.orders[head];
        order.inputRemaining -= uint128(takeFromMaker);
        order.outputClaimable += uint128(payToMaker);
        emit LimitOrderFilled(order.poolId, head, uint128(payToMaker), uint128(takeFromMaker));
        if (order.inputRemaining == 0) _unlink(self, side, head);
    }

    function _pull(Currency currency, address from, uint256 amount) private {
        uint256 beforeBal = currency.balanceOfSelf();
        (bool success, bytes memory data) = Currency.unwrap(currency)
            .call(abi.encodeWithSelector(IERC20Minimal.transferFrom.selector, from, address(this), amount));
        if (!success) {
            if (data.length == 0) revert TransferFailed();
            assembly ("memory-safe") {
                revert(add(data, 32), mload(data))
            }
        }
        if (data.length != 0 && !abi.decode(data, (bool))) revert TransferFailed();
        if (currency.balanceOfSelf() - beforeBal != amount) revert TransferFailed();
    }

    function _abs(int256 value) private pure returns (uint256) {
        return value < 0 ? uint256(-value) : uint256(value);
    }

    function _token1Out(uint256 token0In, uint160 sqrtPriceX96) private pure returns (uint256) {
        if (token0In == 0 || sqrtPriceX96 == 0) return 0;
        uint256 priceX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), Q96);
        return FullMath.mulDiv(token0In, priceX96, Q96);
    }

    function _token0Out(uint256 token1In, uint160 sqrtPriceX96) private pure returns (uint256) {
        if (token1In == 0 || sqrtPriceX96 == 0) return 0;
        uint256 priceX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), Q96);
        if (priceX96 == 0) return 0;
        return FullMath.mulDiv(token1In, Q96, priceX96);
    }

    function _token0InForToken1Out(uint256 token1Out, uint160 sqrtPriceX96) private pure returns (uint256) {
        if (token1Out == 0 || sqrtPriceX96 == 0) return 0;
        uint256 priceX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), Q96);
        if (priceX96 == 0) return type(uint256).max;
        return FullMath.mulDivRoundingUp(token1Out, Q96, priceX96);
    }

    function _token1InForToken0Out(uint256 token0Out, uint160 sqrtPriceX96) private pure returns (uint256) {
        if (token0Out == 0 || sqrtPriceX96 == 0) return 0;
        uint256 priceX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), Q96);
        return FullMath.mulDivRoundingUp(token0Out, priceX96, Q96);
    }
}
