// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {HookCreate2} from "../script/HookCreate2.sol";
import {DeployAgentDemo} from "../script/DeployAgentDemo.s.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";

/// @notice The agent-demo deploy stays on chain id 31337 and opens one same-stock pool.
contract DeployAgentDemoTest is Test {
    using stdJson for string;

    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function test_runOpensTheSameStockPool() public {
        vm.etch(HookCreate2.FACTORY, HookCreate2.FACTORY_CODE);
        vm.deal(vm.addr(ANVIL_KEY), 100 ether);
        DeployAgentDemo script = new DeployAgentDemo();
        vm.allowCheatcodes(address(script));
        script.run();

        string memory json = vm.readFile(script.DEPLOYMENT_PATH());
        StockHoursHook hook = StockHoursHook(json.readAddress(".hook"));
        assertEq(json.readUint(".chainId"), 31_337);
        assertGt(json.readAddress(".limitOrderBook").code.length, 0);
        assertGt(json.readAddress(".volatilityOracle").code.length, 0);
        assertGt(json.readAddress(".swapRouter").code.length, 0);
        assertEq(json.readAddress(".poolKey.hooks"), address(hook));
        assertEq(json.readString(".poolKey.fee"), "0x800000");

        address token0 = json.readAddress(".token0");
        address token1 = json.readAddress(".token1");
        assertTrue(token0 < token1, "sorted");
        assertEq(json.readString(".symbol0"), MockERC20(token0).symbol());
        assertEq(json.readString(".symbol1"), MockERC20(token1).symbol());
        assertTrue(_isTsla(MockERC20(token0).symbol()) && _isTsla(MockERC20(token1).symbol()));

        address agentA = json.readAddress(".agentA");
        address agentB = json.readAddress(".agentB");
        assertEq(MockERC20(token1).balanceOf(agentA), 1e24);
        assertEq(MockERC20(token0).balanceOf(agentB), 1e24);

        (StockHoursHook.Regime regime, uint24 fee) = hook.quoteFee(PoolId.wrap(json.readBytes32(".poolId")));
        assertEq(uint8(regime), uint8(StockHoursHook.Regime.Closed));
        assertEq(fee, 10_000);
    }

    function _isTsla(string memory symbol) internal pure returns (bool) {
        return keccak256(bytes(symbol)) == keccak256("tTSLA") || keccak256(bytes(symbol)) == keccak256("tTSLAx");
    }
}
