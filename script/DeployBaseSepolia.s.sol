// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Deploy the hook on Base Sepolia, pointed at the official Uniswap v4 PoolManager.
/// @dev Chain id must be 84532. The PoolManager address is the Base Sepolia deployment from
///      https://developers.uniswap.org/docs/protocols/v4/deployments and is not overridable.
///      Does not initialize a pool and does not add liquidity. `setDefaults` only publishes a template.
///      `initialize` reverts until `configurePool` has registered that pool.
///
///      The hook is constructed owned by the broadcaster. `setDefaults` runs next, while that key is
///      still the owner. If `HOOK_OWNER` is a different address, the script then calls
///      `transferOwnership`. That address must call `acceptOwnership` before it can configure or
///      initialize a pool. Constructing the hook with `HOOK_OWNER` already set reverts `NotOwner`
///      on `setDefaults`, because the broadcaster is not the owner.
///
///      Required env: PRIVATE_KEY, and a Base Sepolia RPC when broadcasting.
///      Optional env: HOOK_OWNER, ORACLE_ADDRESS.
///      If ORACLE_ADDRESS is unset, a MockPriceOracle is deployed and stored as the template oracle.
///      That mock starts empty. A pool still has to be registered, and its oracle has to be updated,
///      or every swap on that pool uses the stale trading fee.
contract DeployBaseSepolia is DeployGuard {
    function run() external {
        _requireBaseSepolia();

        uint256 key = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(key);
        address nextOwner = vm.envOr("HOOK_OWNER", deployer);
        address poolManager = BASE_SEPOLIA_POOL_MANAGER;
        address oracle = vm.envOr("ORACLE_ADDRESS", address(0));

        // Constructor owner is the broadcaster so `setDefaults` does not revert NotOwner.
        (address predictedHook, bytes32 salt) = _mine(IPoolManager(poolManager), deployer);

        vm.startBroadcast(key);
        StockHoursHook hook = _deployMined(IPoolManager(poolManager), deployer, salt, predictedHook);
        if (oracle == address(0)) {
            MockPriceOracle mock = new MockPriceOracle();
            oracle = address(mock);
            console2.log("Deployed MockPriceOracle", oracle);
        }
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, oracle);
        if (nextOwner != deployer) hook.transferOwnership(nextOwner);
        vm.stopBroadcast();

        console2.log("StockHoursHook", address(hook));
        console2.log("PoolManager", poolManager);
        console2.log("Owner", deployer);
        if (nextOwner != deployer) console2.log("Pending owner", nextOwner);
        console2.log("Default oracle", oracle);
    }
}
