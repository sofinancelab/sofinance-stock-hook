// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {HookFlags} from "../src/libraries/HookFlags.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {DeployAnvil} from "../script/DeployAnvil.s.sol";
import {HookCreate2} from "../script/HookCreate2.sol";

/// @notice The broadcast path mines against the CREATE2 factory, not the broadcaster.
/// @dev `forge test` executes `new {salt}` from the calling contract. `forge script --broadcast`
///      sends it through `HookCreate2.FACTORY`. A test that only mines from `address(this)`
///      stays green while the script reverts `HookAddressNotValid` on Anvil. This deploys
///      through the factory, and `script/ci-anvil-deploy.sh` broadcasts `DeployAnvil` on a node.
contract DeployAnvilTest is Test {
    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function test_factoryDeployHasHookFlags() public {
        vm.etch(HookCreate2.FACTORY, HookCreate2.FACTORY_CODE);
        PoolManager manager = new PoolManager(address(this));
        address owner = address(this);

        (address viaFactory, bytes32 salt) = HookCreate2.mine(IPoolManager(address(manager)), owner);
        (address viaBroadcaster,) =
            HookMiner.find(owner, HookFlags.mask(), type(StockHoursHook).creationCode, abi.encode(manager, owner));
        assertTrue(viaFactory != viaBroadcaster, "broadcaster salt is a different address");

        StockHoursHook hook = HookCreate2.deploy(IPoolManager(address(manager)), owner, salt, viaFactory);
        assertEq(address(hook), viaFactory);
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, HookFlags.mask());
    }

    function test_deployAnvilScriptRun() public {
        vm.etch(HookCreate2.FACTORY, HookCreate2.FACTORY_CODE);
        vm.deal(vm.addr(ANVIL_KEY), 100 ether);
        DeployAnvil script = new DeployAnvil();
        vm.allowCheatcodes(address(script));
        script.run();
    }
}
