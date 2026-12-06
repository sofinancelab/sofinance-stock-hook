// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {Script} from "forge-std/Script.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {HookFlags} from "../src/libraries/HookFlags.sol";
import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Local simulation of the fee regimes. Do not broadcast this script.
/// @dev Run: `forge script script/Demo.s.sol --tc Demo -vv`
///      Chain id must be 31337, which is what `forge script` uses for a local simulation.
///      The session runs in a helper so the hook can be mined from a real deployer address.
///      Each shot pushes its own price update before the swap.
contract Demo is DeployGuard {
    function run() external {
        _requireAnvil();
        new DemoSession().run();
    }
}

contract DemoSession is Script {
    using BalanceDeltaLibrary for BalanceDelta;
    using PoolIdLibrary for PoolKey;

    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;
    uint256 internal constant OPEN = 1_781_703_000; // Wed 17 Jun 2026 09:30 EDT
    uint256 internal constant THANKSGIVING = 1_795_705_200; // Thu 26 Nov 2026 10:00 EST
    uint256 internal constant SATURDAY_NIGHT = 1_782_000_000; // Sat 20 Jun 2026 20:00 EDT

    function run() external {
        PoolManager manager = new PoolManager(address(this));
        bytes memory args = abi.encode(IPoolManager(address(manager)), address(this));
        (address predicted, bytes32 salt) =
            HookMiner.find(address(this), HookFlags.mask(), type(StockHoursHook).creationCode, args);
        StockHoursHook hook = new StockHoursHook{salt: salt}(IPoolManager(address(manager)), address(this));
        require(address(hook) == predicted, "hook address mismatch");

        MockPriceOracle oracle = new MockPriceOracle();
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));

        PoolSwapTest swapRouter = new PoolSwapTest(manager);
        PoolModifyLiquidityTest modifyRouter = new PoolModifyLiquidityTest(manager);
        PoolKey memory openKey = _pool(manager, modifyRouter, swapRouter, hook, oracle);
        PoolKey memory holidayKey = _pool(manager, modifyRouter, swapRouter, hook, oracle);
        PoolKey memory closedKey = _pool(manager, modifyRouter, swapRouter, hook, oracle);
        PoolKey memory staleKey = _pool(manager, modifyRouter, swapRouter, hook, oracle);

        console2.log("StockHoursHook", address(hook));
        console2.log("--- Wednesday 17 Jun 2026 09:30 America/New_York, fresh feed ---");
        _show(hook, swapRouter, openKey, oracle, OPEN, true);

        console2.log("--- Thanksgiving 26 Nov 2026 10:00 America/New_York, fresh closing print ---");
        _show(hook, swapRouter, holidayKey, oracle, THANKSGIVING, true);

        console2.log("--- Saturday night, feed two hours old: still the closed fee ---");
        _show(hook, swapRouter, closedKey, oracle, SATURDAY_NIGHT, false);

        console2.log("--- Same Saturday, feed five days old ---");
        vm.warp(SATURDAY_NIGHT);
        oracle.setRevert(false);
        uint256 agedAt = SATURDAY_NIGHT - 5 days;
        oracle.set(100e8, agedAt);
        console2.log("pushed updatedAt", agedAt);
        StockHoursHook.Status memory aged = hook.getStatus(staleKey.toId());
        console2.log("regime", uint8(aged.regime));
        console2.log("fee", aged.fee);
        BalanceDelta agedDelta = _swap(swapRouter, staleKey);
        console2.log("amountOut", uint256(int256(agedDelta.amount1())));

        console2.log("--- Same Saturday, oracle reverts; the swap still clears ---");
        vm.warp(SATURDAY_NIGHT);
        oracle.setRevert(true);
        BalanceDelta delta = _swap(swapRouter, staleKey);
        (StockHoursHook.Regime regime, uint24 fee) = hook.quoteFee(staleKey.toId());
        console2.log("regime", uint8(regime));
        console2.log("fee", fee);
        console2.log("amountOut", uint256(int256(delta.amount1())));
    }

    function _show(
        StockHoursHook hook,
        PoolSwapTest swapRouter,
        PoolKey memory key,
        MockPriceOracle oracle,
        uint256 timestamp,
        bool fresh
    ) internal {
        vm.warp(timestamp);
        oracle.setRevert(false);
        uint256 published = fresh ? timestamp : timestamp - 2 hours;
        oracle.set(100e8, published);
        console2.log("pushed updatedAt", published);
        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        console2.log("nyDate", status.nyDate);
        console2.log("marketOpen", status.marketOpen);
        console2.log("feedStale", status.feedStale);
        console2.log("regime", uint8(status.regime));
        console2.log("fee", status.fee);
        BalanceDelta delta = _swap(swapRouter, key);
        console2.log("amountOut", uint256(int256(delta.amount1())));
    }

    function _pool(
        PoolManager manager,
        PoolModifyLiquidityTest modifyRouter,
        PoolSwapTest swapRouter,
        StockHoursHook hook,
        MockPriceOracle oracle
    ) internal returns (PoolKey memory key) {
        MockERC20 a = new MockERC20("Tokenized stock", "cSTK", 18);
        MockERC20 b = new MockERC20("USD coin", "USDC", 18);
        if (address(a) > address(b)) (a, b) = (b, a);
        a.mint(address(this), 1e30);
        b.mint(address(this), 1e30);
        a.approve(address(swapRouter), type(uint256).max);
        b.approve(address(swapRouter), type(uint256).max);
        a.approve(address(modifyRouter), type(uint256).max);
        b.approve(address(modifyRouter), type(uint256).max);

        key = PoolKey({
            currency0: Currency.wrap(address(a)),
            currency1: Currency.wrap(address(b)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: 1e20, salt: bytes32(0)
            }),
            ""
        );
    }

    function _swap(PoolSwapTest swapRouter, PoolKey memory key) internal returns (BalanceDelta) {
        return swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: true, amountSpecified: -1e15, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
