// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import {DeployGuard} from "./DeployGuard.sol";

/// @notice Initialize a dynamic-fee pool that uses the hook. Does not add liquidity.
/// @dev Allowed on Base Sepolia and local Anvil only.
///
///      Env: PRIVATE_KEY, HOOK, CURRENCY0, CURRENCY1.
///      Optional: POOL_MANAGER (Base Sepolia's official manager when the chain is 84532),
///      TICK_SPACING (60), SQRT_PRICE_X96 (1:1).
contract InitializePool is DeployGuard {
    error UnsortedCurrencies();
    error PoolManagerRequired();

    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;

    function run() external {
        _rejectMainnet();
        if (block.chainid != CHAIN_BASE_SEPOLIA && block.chainid != CHAIN_ANVIL) {
            revert UnsupportedChain(block.chainid);
        }

        uint256 key = vm.envUint("PRIVATE_KEY");
        address hook = vm.envAddress("HOOK");
        address currency0 = vm.envAddress("CURRENCY0");
        address currency1 = vm.envAddress("CURRENCY1");
        if (currency0 >= currency1) revert UnsortedCurrencies();

        address poolManager = vm.envOr("POOL_MANAGER", address(0));
        if (poolManager == address(0)) {
            if (block.chainid != CHAIN_BASE_SEPOLIA) revert PoolManagerRequired();
            poolManager = BASE_SEPOLIA_POOL_MANAGER;
        }

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: int24(uint24(vm.envOr("TICK_SPACING", uint256(60)))),
            hooks: IHooks(hook)
        });
        uint160 sqrtPriceX96 = uint160(vm.envOr("SQRT_PRICE_X96", uint256(SQRT_PRICE_1_1)));

        vm.startBroadcast(key);
        int24 tick = IPoolManager(poolManager).initialize(poolKey, sqrtPriceX96);
        vm.stopBroadcast();

        console2.log("Initialized pool, tick");
        console2.logInt(tick);
    }
}
