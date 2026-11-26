// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Deploy the hook to Base Sepolia, pointed at the official Uniswap v4 PoolManager.
/// @dev Refuses every chain except 84532, including Ethereum mainnet (1) and Base mainnet (8453).
///      Does not initialize a pool and does not add liquidity.
///
///      Required env: PRIVATE_KEY, and a Base Sepolia RPC when broadcasting.
///      Optional env: HOOK_OWNER, POOL_MANAGER, ORACLE_ADDRESS.
///      If ORACLE_ADDRESS is unset, a MockPriceOracle is deployed and set as the default.
///      That mock starts empty, so swaps use the stale trading fee until it is updated or replaced.
contract DeployBaseSepolia is DeployGuard {
    function run() external {
        _requireChain(CHAIN_BASE_SEPOLIA);

        uint256 key = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(key);
        address owner = vm.envOr("HOOK_OWNER", deployer);
        address poolManager = vm.envOr("POOL_MANAGER", BASE_SEPOLIA_POOL_MANAGER);
        address oracle = vm.envOr("ORACLE_ADDRESS", address(0));

        (address predictedHook, bytes32 salt) = _mine(IPoolManager(poolManager), owner, deployer);

        vm.startBroadcast(key);
        StockHoursHook hook = _deployMined(IPoolManager(poolManager), owner, salt, predictedHook);
        if (oracle == address(0)) {
            MockPriceOracle mock = new MockPriceOracle();
            oracle = address(mock);
            console2.log("Deployed MockPriceOracle", oracle);
        }
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, oracle);
        vm.stopBroadcast();

        console2.log("StockHoursHook", address(hook));
        console2.log("PoolManager", poolManager);
        console2.log("Owner", owner);
        console2.log("Default oracle", oracle);
    }
}
