// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Place a resting order from one account and fill it with another's swap, on local Anvil only.
/// @dev The key below is Anvil's public default account. It is not a secret and must not be used on any live network.
contract LimitFillAnvil is DeployGuard {
    using BalanceDeltaLibrary for BalanceDelta;

    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 internal constant OPEN = 1_781_703_000; // Wed 17 Jun 2026 09:30 EDT
    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;
    uint128 internal constant RESTING = 4e14;
    int256 internal constant SWAP_AMOUNT = -1e15;

    error FillMissed(uint128 remaining, uint128 claimable);
    error FillNotBetter(int128 bookedOut, int128 plainOut);
    error HookTooLarge(uint256 size);

    function run() external {
        _requireAnvil();
        vm.warp(OPEN);
        (PoolManager manager, MockPriceOracle oracle, StockHoursHook hook) = _deployCore();
        _trade(manager, oracle, hook);
    }

    function _deployCore() internal returns (PoolManager manager, MockPriceOracle oracle, StockHoursHook hook) {
        address deployer = vm.addr(ANVIL_KEY);
        uint64 nonce = vm.getNonce(deployer);
        address predictedManager = vm.computeCreateAddress(deployer, nonce);
        address predictedOracle = vm.computeCreateAddress(deployer, nonce + 1);
        (address predictedHook, bytes32 salt) = _mine(IPoolManager(predictedManager), deployer);

        vm.startBroadcast(ANVIL_KEY);
        manager = new PoolManager(deployer);
        oracle = new MockPriceOracle();
        hook = _deployMined(IPoolManager(address(manager)), deployer, salt, predictedHook);
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        oracle.set(100e8, OPEN);
        vm.stopBroadcast();

        if (address(manager) != predictedManager) revert HookAddressMismatch(predictedManager, address(manager));
        if (address(oracle) != predictedOracle) revert HookAddressMismatch(predictedOracle, address(oracle));
    }

    function _trade(PoolManager manager, MockPriceOracle oracle, StockHoursHook hook) internal {
        vm.startBroadcast(ANVIL_KEY);
        PoolSwapTest swapRouter = new PoolSwapTest(manager);
        PoolModifyLiquidityTest modifyRouter = new PoolModifyLiquidityTest(manager);
        LimitMaker maker = new LimitMaker();
        address deployer = vm.addr(ANVIL_KEY);
        PoolKey memory booked = _pool(manager, modifyRouter, swapRouter, hook, oracle, maker, deployer);
        PoolKey memory plain = _pool(manager, modifyRouter, swapRouter, hook, oracle, maker, deployer);
        uint256 orderId = maker.place(hook, booked, Currency.unwrap(booked.currency1), RESTING);
        BalanceDelta bookedDelta = _swap(swapRouter, booked);
        BalanceDelta plainDelta = _swap(swapRouter, plain);
        vm.stopBroadcast();
        _check(hook, orderId, bookedDelta, plainDelta);
    }

    function _check(StockHoursHook hook, uint256 orderId, BalanceDelta bookedDelta, BalanceDelta plainDelta)
        internal
        view
    {
        (,,,,, uint128 remaining, uint128 claimable) = hook.getLimitOrder(orderId);
        if (remaining != 0 || claimable != RESTING) revert FillMissed(remaining, claimable);
        if (bookedDelta.amount1() <= plainDelta.amount1()) {
            revert FillNotBetter(bookedDelta.amount1(), plainDelta.amount1());
        }

        uint256 size;
        address hookAddr = address(hook);
        assembly {
            size := extcodesize(hookAddr)
        }
        if (size >= 24_576) revert HookTooLarge(size);

        console2.log("StockHoursHook", hookAddr);
        console2.log("runtime bytes", size);
        console2.log("claimable", claimable);
        console2.log("bookedOut", uint256(int256(bookedDelta.amount1())));
        console2.log("plainOut", uint256(int256(plainDelta.amount1())));
    }

    function _pool(
        PoolManager manager,
        PoolModifyLiquidityTest modifyRouter,
        PoolSwapTest swapRouter,
        StockHoursHook hook,
        MockPriceOracle oracle,
        LimitMaker maker,
        address deployer
    ) internal returns (PoolKey memory key) {
        MockERC20 a = new MockERC20("Tokenized stock", "cSTK", 18);
        MockERC20 b = new MockERC20("USD coin", "USDC", 18);
        if (address(a) > address(b)) (a, b) = (b, a);
        a.mint(deployer, 1e30);
        b.mint(deployer, 1e30);
        b.mint(address(maker), RESTING);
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
                zeroForOne: true, amountSpecified: SWAP_AMOUNT, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}

/// @notice The maker account. `place` is called by the swapper, and the order owner is this contract.
contract LimitMaker {
    function place(StockHoursHook hook, PoolKey calldata key, address token, uint128 amount)
        external
        returns (uint256 orderId)
    {
        MockERC20(token).approve(address(hook), amount);
        orderId = hook.placeLimitOrder(key, false, 0, amount);
    }
}
