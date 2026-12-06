// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {DeployGuard} from "../script/DeployGuard.sol";
import {DeployVolOracleAnvil} from "../script/DeployVolOracleAnvil.s.sol";

/// @notice The volatility oracle deploy script runs only on local Anvil.
contract DeployVolOracleAnvilTest is Test {
    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function test_runDeploysAndAuthorizesTheDeployer() public {
        address deployer = vm.addr(ANVIL_KEY);
        vm.deal(deployer, 100 ether);
        uint64 nonce = vm.getNonce(deployer);
        address predicted = vm.computeCreateAddress(deployer, nonce);

        DeployVolOracleAnvil script = new DeployVolOracleAnvil();
        vm.allowCheatcodes(address(script));
        script.run();

        VolatilityOracle oracle = VolatilityOracle(predicted);
        assertEq(oracle.owner(), deployer);
        assertTrue(oracle.isKeeper(deployer));
        assertEq(oracle.maxStaleAge(), 1 hours);
        assertEq(oracle.MAX_VOLATILITY_BPS(), 100_000);
    }

    function test_refusesBaseSepoliaAndMainnet() public {
        DeployVolOracleAnvil script = new DeployVolOracleAnvil();
        vm.allowCheatcodes(address(script));

        vm.chainId(84_532);
        vm.expectRevert(abi.encodeWithSelector(DeployGuard.UnsupportedChain.selector, uint256(84_532)));
        script.run();

        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(DeployGuard.UnsupportedChain.selector, uint256(1)));
        script.run();
    }
}
