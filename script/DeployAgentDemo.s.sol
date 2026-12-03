// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Deploy the same-stock demo pool on local Anvil for the agent demo.
/// @dev Chain id must be 31337. The key is Anvil's public default account. It is not a secret
///      and must not be used on any live network. Saturday 20 Jun 2026 20:00 America/New_York
///      is a closed session. Two tokenized TSLA issuers share one pool. The volatility window
///      is four days so a write made now is still fresh at the next Monday open.
contract DeployAgentDemo is DeployGuard {
    using PoolIdLibrary for PoolKey;

    string public constant DEPLOYMENT_PATH = "deployments/anvil-demo.json";
    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 internal constant SATURDAY = 1_782_000_000;
    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;
    address internal constant AGENT_A = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
    address internal constant AGENT_B = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;

    PoolManager internal manager;
    MockPriceOracle internal priceOracle;
    VolatilityOracle internal volOracle;
    StockHoursHook internal hook;
    PoolSwapTest internal swapRouter;
    MockERC20 internal token0;
    MockERC20 internal token1;
    PoolKey internal poolKey;
    address internal book;

    function run() external {
        _requireAnvil();
        vm.warp(SATURDAY);
        address deployer = vm.addr(ANVIL_KEY);
        _broadcast(deployer);
        book = _limitOrderBook(address(hook));
        _write(deployer);
    }

    function _broadcast(address deployer) internal {
        (address predictedManager, address predictedPrice, address predictedVol) = _predict(deployer);
        (address predictedHook, bytes32 salt) = _mine(IPoolManager(predictedManager), deployer);

        vm.startBroadcast(ANVIL_KEY);
        manager = new PoolManager(deployer);
        priceOracle = new MockPriceOracle();
        volOracle = new VolatilityOracle(deployer);
        hook = _deployMined(IPoolManager(address(manager)), deployer, salt, predictedHook);
        volOracle.setKeeper(deployer, true);
        volOracle.setMaxStaleAge(4 days);
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(priceOracle));
        _openPool(deployer);
        vm.stopBroadcast();

        if (address(manager) != predictedManager) revert HookAddressMismatch(predictedManager, address(manager));
        if (address(priceOracle) != predictedPrice) revert HookAddressMismatch(predictedPrice, address(priceOracle));
        if (address(volOracle) != predictedVol) revert HookAddressMismatch(predictedVol, address(volOracle));
    }

    function _predict(address deployer)
        internal
        view
        returns (address predictedManager, address predictedPrice, address predictedVol)
    {
        uint64 nonce = vm.getNonce(deployer);
        predictedManager = vm.computeCreateAddress(deployer, nonce);
        predictedPrice = vm.computeCreateAddress(deployer, nonce + 1);
        predictedVol = vm.computeCreateAddress(deployer, nonce + 2);
    }

    function _openPool(address deployer) internal {
        MockERC20 issuedX = new MockERC20("Tokenized TSLA issuer x", "tTSLAx", 18);
        MockERC20 issued = new MockERC20("Tokenized TSLA", "tTSLA", 18);
        if (address(issuedX) < address(issued)) {
            token0 = issuedX;
            token1 = issued;
        } else {
            token0 = issued;
            token1 = issuedX;
        }
        _fund(deployer);
        swapRouter = new PoolSwapTest(IPoolManager(address(manager)));
        PoolModifyLiquidityTest modifyRouter = new PoolModifyLiquidityTest(IPoolManager(address(manager)));
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        token0.approve(address(modifyRouter), type(uint256).max);
        token1.approve(address(modifyRouter), type(uint256).max);

        poolKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        hook.configurePool(poolKey, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(priceOracle));
        hook.configureVolatility(poolKey, address(volOracle), 10_000, 2_000, 8_000);
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        modifyRouter.modifyLiquidity(
            poolKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: 1e20, salt: bytes32(0)
            }),
            ""
        );
        volOracle.updateVolatility(poolKey.toId(), 1_500);
        priceOracle.set(100e8, block.timestamp);
    }

    function _fund(address deployer) internal {
        token0.mint(deployer, 1e30);
        token1.mint(deployer, 1e30);
        token0.mint(AGENT_A, 1e24);
        token1.mint(AGENT_A, 1e24);
        token0.mint(AGENT_B, 1e24);
        token1.mint(AGENT_B, 1e24);
    }

    function _write(address deployer) internal {
        PoolId id = poolKey.toId();
        vm.createDir("deployments", true);
        vm.writeFile(DEPLOYMENT_PATH, "");
        vm.writeLine(DEPLOYMENT_PATH, "{");
        _lineUint("chainId", block.chainid);
        _lineAddress("deployer", deployer);
        _lineAddress("agentA", AGENT_A);
        _lineAddress("agentB", AGENT_B);
        _lineAddress("poolManager", address(manager));
        _lineAddress("hook", address(hook));
        _lineAddress("priceOracle", address(priceOracle));
        _lineAddress("volatilityOracle", address(volOracle));
        _lineAddress("limitOrderBook", book);
        _lineAddress("swapRouter", address(swapRouter));
        _lineAddress("token0", address(token0));
        _lineAddress("token1", address(token1));
        vm.writeLine(DEPLOYMENT_PATH, string.concat('  "symbol0": "', token0.symbol(), '",'));
        vm.writeLine(DEPLOYMENT_PATH, string.concat('  "symbol1": "', token1.symbol(), '",'));
        vm.writeLine(DEPLOYMENT_PATH, '  "poolKey": {');
        _lineAddress("currency0", address(token0), "    ");
        _lineAddress("currency1", address(token1), "    ");
        vm.writeLine(DEPLOYMENT_PATH, '    "fee": "0x800000",');
        vm.writeLine(DEPLOYMENT_PATH, '    "tickSpacing": 60,');
        vm.writeLine(DEPLOYMENT_PATH, string.concat('    "hooks": "', vm.toString(address(hook)), '"'));
        vm.writeLine(DEPLOYMENT_PATH, "  },");
        vm.writeLine(DEPLOYMENT_PATH, string.concat('  "poolId": "', vm.toString(PoolId.unwrap(id)), '"'));
        vm.writeLine(DEPLOYMENT_PATH, "}");

        console2.log("StockHoursHook", address(hook));
        console2.log("VolatilityOracle", address(volOracle));
        console2.log("LimitOrderBook", book);
        console2.log("swapRouter", address(swapRouter));
        console2.log("poolId", vm.toString(PoolId.unwrap(id)));
        console2.log("token0", address(token0));
        console2.log("token1", address(token1));
    }

    function _lineUint(string memory key, uint256 value) internal {
        vm.writeLine(DEPLOYMENT_PATH, string.concat('  "', key, '": ', vm.toString(value), ","));
    }

    function _lineAddress(string memory key, address value) internal {
        _lineAddress(key, value, "  ");
    }

    function _lineAddress(string memory key, address value, string memory indent) internal {
        vm.writeLine(DEPLOYMENT_PATH, string.concat(indent, '"', key, '": "', vm.toString(value), '",'));
    }
}
