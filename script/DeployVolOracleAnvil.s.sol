// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";

import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Deploy VolatilityOracle onto a local Anvil node and authorize the deployer as a keeper.
/// @dev The key below is Anvil's public default account. It is not a secret and must not be used on any live network.
///      The script reverts unless the chain id is 31337. It does not deploy the hook and it does not touch Base Sepolia.
contract DeployVolOracleAnvil is DeployGuard {
    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function run() external {
        _requireAnvil();

        address deployer = vm.addr(ANVIL_KEY);
        vm.startBroadcast(ANVIL_KEY);
        VolatilityOracle oracle = new VolatilityOracle(deployer);
        oracle.setKeeper(deployer, true);
        vm.stopBroadcast();

        console2.log("VolatilityOracle", address(oracle));
        console2.log("Keeper", deployer);
    }
}
