// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {ChainlinkOracleAdapter} from "../src/oracles/ChainlinkOracleAdapter.sol";
import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {MockAggregator} from "../test/mocks/FeedMocks.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Broadcast one swap per transaction on local Anvil and leave receipts for the gas table.
/// @dev Each external call inside `startBroadcast` is its own transaction, so the second swap pays
///      cold account and storage costs. This is the number `vm.cool` does not reproduce on Foundry 1.10.
///      Chain id must be 31337. Nothing here is a public-network deploy.
///
///      `vm.warp` does not change the timestamp of a broadcast transaction. Anvil also rejects
///      `evm_setNextBlockTimestamp` when the target is behind the current head, so start the node
///      before the open:
///
///        anvil --timestamp 1781702000
///        forge script script/MeasureGas.s.sol --rpc-url anvil --broadcast
///
///      The script then pins the next block to Wed 17 Jun 2026 09:30 America/New_York. Foundry sends
///      that RPC before the transactions. Anvil mines the first one at that open and may pack later
///      ones into the same or a nearby block, still a few seconds after 09:30. The oracle `updatedAt`
///      is that same open, so the swaps are regime Open. Receipts land in `broadcast/MeasureGas.s.sol/31337/`.
///      The swap calldata is marked `mock-1`, `mock-2`, `plain-1`, `plain-2`, `link-1`, `link-2`.
///      Steady state is the second swap of each pool. `FeeApplied` regime must be 0 (Open), not 3.
contract MeasureGas is DeployGuard {
    using PoolIdLibrary for PoolKey;
    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 internal constant OPEN = 1_781_703_000; // Wed 17 Jun 2026 09:30 EDT
    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;
    int256 internal constant SWAP_AMOUNT = -1e15;
    int256 internal constant LIQUIDITY = 1e20;

    PoolManager internal manager;
    PoolSwapTest internal swapRouter;
    PoolModifyLiquidityTest internal modifyRouter;
    StockHoursHook internal hook;
    PoolKey internal hookKey;
    PoolKey internal plainKey;
    PoolKey internal linkKey;

    function run() external {
        _requireAnvil();
        // One pin. Foundry sends every `vm.rpc` before the broadcast transactions, so a pin before
        // each swap does not stick. The first block is the open; later transactions stay a few seconds after it.
        vm.rpc("evm_setNextBlockTimestamp", "[1781703000]");

        address deployer = vm.addr(ANVIL_KEY);
        uint64 nonce = vm.getNonce(deployer);
        address predictedManager = vm.computeCreateAddress(deployer, nonce);
        (address predictedHook, bytes32 salt) = _mine(IPoolManager(predictedManager), deployer);

        vm.startBroadcast(ANVIL_KEY);
        manager = new PoolManager(deployer);
        swapRouter = new PoolSwapTest(manager);
        modifyRouter = new PoolModifyLiquidityTest(manager);
        MockPriceOracle oracle = new MockPriceOracle();
        hook = _deployMined(IPoolManager(address(manager)), deployer, salt, predictedHook);
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        oracle.set(100e8, OPEN);

        hookKey = _pool(deployer, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG);
        hook.configurePool(hookKey, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        manager.initialize(hookKey, SQRT_PRICE_1_1);
        _liquidity(hookKey);

        plainKey = _pool(deployer, IHooks(address(0)), 3_000);
        manager.initialize(plainKey, SQRT_PRICE_1_1);
        _liquidity(plainKey);

        _chainlinkPool(deployer);
        _swaps();
        vm.stopBroadcast();
        // `quoteFee` here would use the script fork's timestamp, not the broadcast blocks.
        // Read `FeeApplied` on the receipts: regime 0 and fee 3000.
    }

    function _chainlinkPool(address deployer) internal {
        MockAggregator feed = new MockAggregator();
        MockAggregator sequencer = new MockAggregator();
        sequencer.set(0, 1);
        sequencer.setStartedAt(1);
        ChainlinkOracleAdapter adapter =
            new ChainlinkOracleAdapter(address(feed), address(sequencer), 1 hours, 24 hours);
        feed.set(100e8, OPEN);
        linkKey = _pool(deployer, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG);
        hook.configurePool(linkKey, 3_000, 10_000, 30_000, 24 hours + 15 minutes, 4 days, 0, address(adapter));
        manager.initialize(linkKey, SQRT_PRICE_1_1);
        _liquidity(linkKey);
    }

    function _swaps() internal {
        _swap(hookKey, "mock-1");
        _swap(hookKey, "mock-2");
        _swap(plainKey, "plain-1");
        _swap(plainKey, "plain-2");
        _swap(linkKey, "link-1");
        _swap(linkKey, "link-2");
    }

    function _pool(address deployer, IHooks hooks, uint24 fee) internal returns (PoolKey memory key) {
        MockERC20 a = new MockERC20("Tokenized stock", "cSTK", 18);
        MockERC20 b = new MockERC20("USD coin", "USDC", 18);
        if (address(a) > address(b)) (a, b) = (b, a);
        a.mint(deployer, 1e30);
        b.mint(deployer, 1e30);
        a.approve(address(swapRouter), type(uint256).max);
        b.approve(address(swapRouter), type(uint256).max);
        key = PoolKey({
            currency0: Currency.wrap(address(a)),
            currency1: Currency.wrap(address(b)),
            fee: fee,
            tickSpacing: 60,
            hooks: hooks
        });
    }

    function _liquidity(PoolKey memory key) internal {
        MockERC20(Currency.unwrap(key.currency0)).approve(address(modifyRouter), type(uint256).max);
        MockERC20(Currency.unwrap(key.currency1)).approve(address(modifyRouter), type(uint256).max);
        modifyRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: LIQUIDITY, salt: bytes32(0)
            }),
            ""
        );
    }

    function _swap(PoolKey memory key, bytes memory marker) internal {
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: true, amountSpecified: SWAP_AMOUNT, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            marker
        );
    }
}
