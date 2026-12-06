// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Trade the pool `DeployBaseSepolia` already opened. Chain id must be 84532.
/// @dev Does not move `block.timestamp`. A resting order fills only while the session is open.
///      On a closed day the same swap leaves the order in place. Required env: PRIVATE_KEY,
///      MAKER_KEY, HOOK, VOLATILITY_ORACLE, ORACLE, CURRENCY0, CURRENCY1.
contract LiveBaseSepolia is DeployGuard {
    using PoolIdLibrary for PoolKey;

    uint128 internal constant RESTING = 4e14;
    int256 internal constant SWAP_AMOUNT = -1e15;
    uint256 internal constant MINT = 1e24;
    uint256 internal constant MAKER_ETH = 0.0002 ether;

    error UnexpectedRegime(uint8 regime);
    error UnexpectedFee(uint256 expected, uint256 actual);
    error OrderMoved(uint128 remaining, uint128 claimable);
    error FillMissed(uint128 remaining, uint128 claimable);
    error EthTransferFailed();

    function run() external {
        _requireBaseSepolia();
        uint256 ownerKey = vm.envUint("PRIVATE_KEY");
        uint256 makerKey = vm.envUint("MAKER_KEY");
        PoolKey memory poolKey = _poolKey();
        (PoolSwapTest swapRouter, PoolModifyLiquidityTest modifyRouter) = _prepare(ownerKey, makerKey, poolKey);
        bool open = _moveFee(ownerKey, swapRouter, poolKey);
        uint256 orderId = _rest(ownerKey, makerKey, swapRouter, poolKey, open);
        _stale(ownerKey, makerKey, swapRouter, poolKey, open, orderId);
        console2.log("swapRouter", address(swapRouter));
        console2.log("modifyRouter", address(modifyRouter));
        console2.log("maker", vm.addr(makerKey));
        console2.log("marketOpen", open);
        console2.log("orderId", orderId);
    }

    function _poolKey() internal view returns (PoolKey memory poolKey) {
        poolKey = PoolKey({
            currency0: Currency.wrap(vm.envAddress("CURRENCY0")),
            currency1: Currency.wrap(vm.envAddress("CURRENCY1")),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(vm.envAddress("HOOK"))
        });
    }

    function _prepare(uint256 ownerKey, uint256 makerKey, PoolKey memory poolKey)
        internal
        returns (PoolSwapTest swapRouter, PoolModifyLiquidityTest modifyRouter)
    {
        address maker = vm.addr(makerKey);
        vm.startBroadcast(ownerKey);
        swapRouter = new PoolSwapTest(IPoolManager(BASE_SEPOLIA_POOL_MANAGER));
        modifyRouter = new PoolModifyLiquidityTest(IPoolManager(BASE_SEPOLIA_POOL_MANAGER));
        _mintBoth(poolKey, vm.addr(ownerKey));
        _mintBoth(poolKey, maker);
        (bool sent,) = maker.call{value: MAKER_ETH}("");
        if (!sent) revert EthTransferFailed();
        _approve(poolKey, address(modifyRouter));
        _approve(poolKey, address(swapRouter));
        modifyRouter.modifyLiquidity(
            poolKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: 1e20, salt: bytes32(0)
            }),
            ""
        );
        vm.stopBroadcast();
    }

    function _moveFee(uint256 ownerKey, PoolSwapTest swapRouter, PoolKey memory poolKey) internal returns (bool open) {
        StockHoursHook hook = StockHoursHook(address(poolKey.hooks));
        PoolId id = poolKey.toId();
        StockHoursHook.Status memory status = hook.getStatus(id);
        open = status.marketOpen;
        if (status.regime != StockHoursHook.Regime.Open && status.regime != StockHoursHook.Regime.Closed) {
            revert UnexpectedRegime(uint8(status.regime));
        }
        _expectFee(hook, id, open ? 3_000 : 10_000);
        _swap(ownerKey, swapRouter, poolKey);

        vm.startBroadcast(ownerKey);
        if (!open) {
            // The closed fee is already 1%, which is this pool's volatility cap. Raise the cap
            // so a higher print can move the closed-session trading fee without touching the clock.
            hook.configureVolatility(poolKey, vm.envAddress("VOLATILITY_ORACLE"), 20_000, 2_000, 8_000);
        }
        VolatilityOracle(vm.envAddress("VOLATILITY_ORACLE")).updateVolatility(id, 8_000);
        vm.stopBroadcast();

        _expectFee(hook, id, open ? 10_000 : 20_000);
        _swap(ownerKey, swapRouter, poolKey);
    }

    function _rest(uint256 ownerKey, uint256 makerKey, PoolSwapTest swapRouter, PoolKey memory poolKey, bool open)
        internal
        returns (uint256 orderId)
    {
        StockHoursHook hook = StockHoursHook(address(poolKey.hooks));
        orderId = _place(makerKey, hook, poolKey);
        _swap(ownerKey, swapRouter, poolKey);
        if (open) _expectFilled(hook, poolKey, orderId);
        else _expectResting(hook, orderId);
    }

    function _stale(
        uint256 ownerKey,
        uint256 makerKey,
        PoolSwapTest swapRouter,
        PoolKey memory poolKey,
        bool open,
        uint256 orderId
    ) internal {
        StockHoursHook hook = StockHoursHook(address(poolKey.hooks));
        PoolId id = poolKey.toId();
        vm.startBroadcast(ownerKey);
        MockPriceOracle(vm.envAddress("ORACLE")).set(100e8, block.timestamp - 5 days);
        vm.stopBroadcast();
        _expectFee(hook, id, 30_000);
        uint256 guarded = open ? _place(makerKey, hook, poolKey) : orderId;
        _swap(ownerKey, swapRouter, poolKey);
        _expectResting(hook, guarded);

        vm.startBroadcast(ownerKey);
        MockPriceOracle(vm.envAddress("ORACLE")).set(100e8, block.timestamp);
        vm.stopBroadcast();
        _expectFee(hook, id, open ? 10_000 : 20_000);
        console2.log("guardedOrder", guarded);
    }

    function _mintBoth(PoolKey memory poolKey, address to) internal {
        MockERC20(Currency.unwrap(poolKey.currency0)).mint(to, MINT);
        MockERC20(Currency.unwrap(poolKey.currency1)).mint(to, MINT);
    }

    function _approve(PoolKey memory poolKey, address spender) internal {
        MockERC20(Currency.unwrap(poolKey.currency0)).approve(spender, type(uint256).max);
        MockERC20(Currency.unwrap(poolKey.currency1)).approve(spender, type(uint256).max);
    }

    function _swap(uint256 ownerKey, PoolSwapTest swapRouter, PoolKey memory poolKey) internal {
        vm.startBroadcast(ownerKey);
        swapRouter.swap(
            poolKey,
            IPoolManager.SwapParams({
                zeroForOne: true, amountSpecified: SWAP_AMOUNT, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopBroadcast();
    }

    function _place(uint256 makerKey, StockHoursHook hook, PoolKey memory poolKey) internal returns (uint256 orderId) {
        vm.startBroadcast(makerKey);
        MockERC20(Currency.unwrap(poolKey.currency1)).approve(address(hook), RESTING);
        orderId = hook.placeLimitOrder(poolKey, false, 0, RESTING);
        vm.stopBroadcast();
    }

    function _expectFee(StockHoursHook hook, PoolId id, uint24 expected) internal view {
        (, uint24 fee) = hook.quoteFee(id);
        if (fee != expected) revert UnexpectedFee(expected, fee);
    }

    function _expectResting(StockHoursHook hook, uint256 orderId) internal view {
        (,,,,, uint128 remaining, uint128 claimable) = hook.getLimitOrder(orderId);
        if (remaining != RESTING || claimable != 0) revert OrderMoved(remaining, claimable);
    }

    function _expectFilled(StockHoursHook hook, PoolKey memory poolKey, uint256 orderId) internal {
        (,,,,, uint128 remaining, uint128 claimable) = hook.getLimitOrder(orderId);
        if (remaining != 0 || claimable != RESTING) revert FillMissed(remaining, claimable);
        vm.startBroadcast(vm.envUint("MAKER_KEY"));
        hook.claimLimitOrder(poolKey, orderId);
        vm.stopBroadcast();
    }
}
