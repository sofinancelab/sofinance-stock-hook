// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {HookFlags} from "../src/libraries/HookFlags.sol";
import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {DeployBaseSepolia} from "../script/DeployBaseSepolia.s.sol";
import {HookCreate2} from "../script/HookCreate2.sol";

/// @notice Runs `DeployBaseSepolia` inside the test EVM. This is not a public broadcast.
/// @dev `initialize` is `noDelegateCall`, and that immutable is the contract's own address.
///      Copying the runtime code onto the official PoolManager address requires replacing
///      those bytes, or the call reverts `DelegateCallNotAllowed`.
contract DeployBaseSepoliaTest is Test {
    using stdJson for string;

    uint256 internal constant ANVIL_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;
    address internal constant MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;

    function test_deployBaseSepoliaCreatesTheDemoPool() public {
        address deployer = vm.addr(ANVIL_KEY);
        vm.chainId(84_532);
        vm.etch(HookCreate2.FACTORY, HookCreate2.FACTORY_CODE);
        PoolManager local = new PoolManager(address(this));
        vm.etch(MANAGER, _retarget(address(local).code, address(local), MANAGER));
        vm.deal(deployer, 100 ether);
        vm.setEnv("PRIVATE_KEY", "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80");
        vm.setEnv("HOOK_OWNER", vm.toString(deployer));
        vm.setEnv("ORACLE_ADDRESS", "0x0000000000000000000000000000000000000000");

        DeployBaseSepolia script = new DeployBaseSepolia();
        vm.allowCheatcodes(address(script));
        script.run();

        string memory json = vm.readFile(script.DEPLOYMENT_PATH());
        StockHoursHook hook = StockHoursHook(json.readAddress(".hook"));
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, HookFlags.mask());
        assertEq(hook.owner(), deployer);
        assertEq(json.readAddress(".poolManager"), MANAGER);
        assertEq(json.readAddress(".owner"), deployer);
        assertEq(json.readAddress(".pendingOwner"), address(0));
        assertEq(json.readAddress(".poolKey.hooks"), address(hook));
        assertEq(json.readString(".poolKey.fee"), "0x800000");
        assertEq(json.readUint(".poolKey.tickSpacing"), 60);
        assertEq(json.readString(".initializeTx"), "");

        address currency0 = json.readAddress(".poolKey.currency0");
        address currency1 = json.readAddress(".poolKey.currency1");
        address stock = json.readAddress(".testStock");
        address usd = json.readAddress(".testUsd");
        assertTrue(currency0 < currency1, "currencies sorted");
        assertTrue(currency0 == stock || currency0 == usd);
        assertTrue(currency1 == stock || currency1 == usd);
        assertEq(MockERC20(stock).name(), "SoFinance Test Stock");
        assertEq(MockERC20(stock).symbol(), "tSTOCK");
        assertEq(MockERC20(usd).name(), "SoFinance Test USD");
        assertEq(MockERC20(usd).symbol(), "tUSDC");

        PoolId id = PoolId.wrap(json.readBytes32(".poolId"));
        assertTrue(hook.isRegistered(id));
        assertEq(hook.getPoolConfig(id).oracle, json.readAddress(".oracle"));
        (uint160 sqrtPrice,,,) = StateLibrary.getSlot0(IPoolManager(MANAGER), id);
        assertEq(sqrtPrice, SQRT_PRICE_1_1);

        MockPriceOracle price = MockPriceOracle(json.readAddress(".oracle"));
        assertEq(price.price(), 100e8);
        assertGt(price.updatedAt(), 0);
        assertEq(price.owner(), deployer);

        VolatilityOracle vol = VolatilityOracle(json.readAddress(".volatilityOracle"));
        assertEq(vol.owner(), deployer);
        assertTrue(vol.isKeeper(deployer));
        (uint24 bps,, bool stale) = vol.getVolatility(id);
        assertEq(bps, 2_000);
        assertFalse(stale);
        StockHoursHook.PoolConfig memory cfg = hook.getPoolConfig(id);
        assertTrue(cfg.volEnabled);
        assertEq(cfg.volatilityOracle, address(vol));
        assertEq(cfg.volFeeCap, 10_000);
        assertEq(cfg.volLowBps, 2_000);
        assertEq(cfg.volHighBps, 8_000);
        address book = json.readAddress(".limitOrderBook");
        assertGt(book.code.length, 0);
        assertTrue(book != address(hook) && book != MANAGER);
    }

    /// @dev Replace every copy of `from` in `code` with `to`. `noDelegateCall` embeds `address(this)`.
    function _retarget(bytes memory code, address from, address to) internal pure returns (bytes memory) {
        bytes memory a = abi.encodePacked(from);
        bytes memory b = abi.encodePacked(to);
        uint256 hits;
        for (uint256 i; i + 20 <= code.length;) {
            bool same = true;
            for (uint256 j; j < 20; ++j) {
                if (code[i + j] != a[j]) {
                    same = false;
                    break;
                }
            }
            if (!same) {
                ++i;
                continue;
            }
            for (uint256 j; j < 20; ++j) {
                code[i + j] = b[j];
            }
            hits++;
            i += 20;
        }
        require(hits > 0, "immutable address missing");
        return code;
    }
}
