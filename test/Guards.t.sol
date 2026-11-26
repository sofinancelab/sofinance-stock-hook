// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ImmutableState} from "@uniswap/v4-periphery/src/base/ImmutableState.sol";

import {StockHoursHook} from "../src/StockHoursHook.sol";
import {Fixture} from "./Fixture.sol";

/// @notice Oracle that tries to reenter PoolManager while the hook is reading it.
contract ReenteringOracle {
    IPoolManager public immutable manager;
    uint256 public calls;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function latestObservation() external returns (int256, uint256) {
        // The call is attempted inside the hook's staticcall. The write after it cannot stick.
        manager.unlock("");
        calls = 1;
        return (100e8, block.timestamp);
    }
}

contract GuardsTest is Fixture {
    using PoolIdLibrary for PoolKey;

    uint256 internal constant OPEN = 1_781_703_000;

    function test_onlyPoolManager() public {
        PoolKey memory key = _hookKey(60);
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: true, amountSpecified: SWAP_AMOUNT, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.beforeSwap(address(this), key, params, "");

        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.afterInitialize(address(this), key, SQRT_PRICE_1_1, 0);
    }

    function test_oracleReentrancyCannotChangeState() public {
        ReenteringOracle evil = new ReenteringOracle(manager);
        PoolKey memory key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(evil));
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: LIQUIDITY, salt: bytes32(0)
            }),
            ""
        );

        vm.warp(OPEN);
        vm.expectCall(address(manager), abi.encodeWithSelector(IPoolManager.unlock.selector, ""));
        BalanceDelta delta = _swap(key, SWAP_AMOUNT);

        assertGt(delta.amount1(), 0, "the swap still clears");
        assertEq(evil.calls(), 0, "the staticcall rolled the reentrant write back");
        (StockHoursHook.Regime regime, uint24 fee) = hook.quoteFee(key.toId());
        assertEq(uint8(regime), uint8(StockHoursHook.Regime.Stale));
        assertEq(fee, 30_000);
    }
}
