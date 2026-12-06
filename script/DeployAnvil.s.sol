// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";

import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Deploy PoolManager, a mock oracle, and the hook onto a local Anvil node.
/// @dev The key below is Anvil's public default account. It is not a secret and must not be used on any live network.
///      The script reverts unless the chain id is 31337.
contract DeployAnvil is DeployGuard {
    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function run() external {
        _requireAnvil();

        address deployer = vm.addr(ANVIL_KEY);
        uint64 nonce = vm.getNonce(deployer);
        address predictedManager = vm.computeCreateAddress(deployer, nonce);
        // MockPriceOracle is the second CREATE. The hook is a call to the CREATE2 factory,
        // so its address does not depend on the broadcaster nonce.
        address predictedOracle = vm.computeCreateAddress(deployer, nonce + 1);

        (address predictedHook, bytes32 salt) = _mine(IPoolManager(predictedManager), deployer);

        vm.startBroadcast(ANVIL_KEY);
        PoolManager manager = new PoolManager(deployer);
        MockPriceOracle oracle = new MockPriceOracle();
        StockHoursHook hook = _deployMined(IPoolManager(address(manager)), deployer, salt, predictedHook);
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, address(oracle));
        vm.stopBroadcast();

        if (address(manager) != predictedManager) revert HookAddressMismatch(predictedManager, address(manager));
        if (address(oracle) != predictedOracle) revert HookAddressMismatch(predictedOracle, address(oracle));

        console2.log("PoolManager", address(manager));
        console2.log("MockPriceOracle", address(oracle));
        console2.log("StockHoursHook", address(hook));
        console2.log("Owner", deployer);
    }
}
