// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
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
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {HookFlags} from "../src/libraries/HookFlags.sol";
import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";

/// @notice Shared PoolManager, mined hook, and oracle for the hook tests.
contract Fixture is Test {
    using PoolIdLibrary for PoolKey;
    using BalanceDeltaLibrary for BalanceDelta;

    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;
    int256 internal constant SWAP_AMOUNT = -1e15;
    int256 internal constant LIQUIDITY = 1e20;

    PoolManager internal manager;
    PoolSwapTest internal swapRouter;
    PoolModifyLiquidityTest internal modifyRouter;
    StockHoursHook internal hook;
    MockPriceOracle internal oracle;

    function setUp() public virtual {
        manager = new PoolManager(address(this));
        swapRouter = new PoolSwapTest(manager);
        modifyRouter = new PoolModifyLiquidityTest(manager);
        oracle = new MockPriceOracle();
        hook = _deployHook(address(this));
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
    }

    function _deployHook(address owner_) internal returns (StockHoursHook deployed) {
        bytes memory args = abi.encode(IPoolManager(address(manager)), owner_);
        (address predicted, bytes32 salt) =
            HookMiner.find(address(this), HookFlags.mask(), type(StockHoursHook).creationCode, args);
        deployed = new StockHoursHook{salt: salt}(IPoolManager(address(manager)), owner_);
        require(address(deployed) == predicted, "hook address mismatch");
        uint160 flags = uint160(address(deployed)) & Hooks.ALL_HOOK_MASK;
        require(flags == HookFlags.mask(), "hook flags mismatch");
    }

    function _mintPair() internal returns (Currency currency0, Currency currency1) {
        MockERC20 a = new MockERC20("Tokenized stock", "cSTK", 18);
        MockERC20 b = new MockERC20("USD coin", "USDC", 18);
        if (address(a) > address(b)) (a, b) = (b, a);
        a.mint(address(this), 1e30);
        b.mint(address(this), 1e30);
        a.approve(address(swapRouter), type(uint256).max);
        b.approve(address(swapRouter), type(uint256).max);
        a.approve(address(modifyRouter), type(uint256).max);
        b.approve(address(modifyRouter), type(uint256).max);
        currency0 = Currency.wrap(address(a));
        currency1 = Currency.wrap(address(b));
    }

    function _hookKey(int24 tickSpacing) internal returns (PoolKey memory key) {
        (Currency currency0, Currency currency1) = _mintPair();
        key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: tickSpacing,
            hooks: IHooks(address(hook))
        });
    }

    function _initHookPool() internal returns (PoolKey memory key) {
        key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: LIQUIDITY, salt: bytes32(0)
            }),
            ""
        );
    }

    function _initStaticPool(uint24 fee) internal returns (PoolKey memory key) {
        (Currency currency0, Currency currency1) = _mintPair();
        key =
            PoolKey({currency0: currency0, currency1: currency1, fee: fee, tickSpacing: 60, hooks: IHooks(address(0))});
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: LIQUIDITY, salt: bytes32(0)
            }),
            ""
        );
    }

    function _swap(PoolKey memory key, int256 amount) internal returns (BalanceDelta delta) {
        delta = swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: true, amountSpecified: amount, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _fresh(uint256 timestamp) internal {
        vm.warp(timestamp);
        oracle.set(100e8, timestamp);
    }
}
