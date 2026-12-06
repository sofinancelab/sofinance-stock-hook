// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {DeployGuard} from "../script/DeployGuard.sol";
import {HookCreate2} from "../script/HookCreate2.sol";
import {LimitFillAnvil} from "../script/LimitFillAnvil.s.sol";

/// @notice The fill script stays on chain id 31337 and matches a maker against a swapper.
contract LimitFillAnvilTest is Test {
    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function test_runFillsARestingOrder() public {
        vm.etch(HookCreate2.FACTORY, HookCreate2.FACTORY_CODE);
        vm.deal(vm.addr(ANVIL_KEY), 100 ether);
        LimitFillAnvil script = new LimitFillAnvil();
        vm.allowCheatcodes(address(script));
        script.run();
    }

    function test_refusesBaseSepoliaAndMainnet() public {
        LimitFillAnvil script = new LimitFillAnvil();
        vm.allowCheatcodes(address(script));

        vm.chainId(84_532);
        vm.expectRevert(abi.encodeWithSelector(DeployGuard.UnsupportedChain.selector, uint256(84_532)));
        script.run();

        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(DeployGuard.UnsupportedChain.selector, uint256(1)));
        script.run();
    }
}
