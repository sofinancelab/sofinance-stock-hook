// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import {StockHoursHook} from "../src/StockHoursHook.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Set one pool's fees, both staleness thresholds, ramp, and oracle.
/// @dev Allowed on Base Sepolia and local Anvil only. The pool may already be initialized, or not.
///
///      Env: PRIVATE_KEY, HOOK, CURRENCY0, CURRENCY1, ORACLE_ADDRESS.
///      Optional: TICK_SPACING (60), BASE_FEE (3000), CLOSED_FEE (10000), STALE_FEE (30000),
///      STALE_AFTER (3600), CLOSED_STALE_THRESHOLD (345600), RAMP_SECONDS (0).
contract ConfigurePool is DeployGuard {
    error UnsortedCurrencies();

    function run() external {
        _rejectMainnet();
        if (block.chainid != CHAIN_BASE_SEPOLIA && block.chainid != CHAIN_ANVIL) {
            revert UnsupportedChain(block.chainid);
        }

        uint256 key = vm.envUint("PRIVATE_KEY");
        StockHoursHook hook = StockHoursHook(vm.envAddress("HOOK"));
        address currency0 = vm.envAddress("CURRENCY0");
        address currency1 = vm.envAddress("CURRENCY1");
        if (currency0 >= currency1) revert UnsortedCurrencies();

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: int24(uint24(vm.envOr("TICK_SPACING", uint256(60)))),
            hooks: IHooks(address(hook))
        });

        uint24 baseFee = uint24(vm.envOr("BASE_FEE", uint256(3_000)));
        uint24 closedFee = uint24(vm.envOr("CLOSED_FEE", uint256(10_000)));
        uint24 staleFee = uint24(vm.envOr("STALE_FEE", uint256(30_000)));
        uint32 staleAfter = uint32(vm.envOr("STALE_AFTER", uint256(1 hours)));
        uint32 closedStaleThreshold = uint32(vm.envOr("CLOSED_STALE_THRESHOLD", uint256(4 days)));
        uint16 rampSeconds = uint16(vm.envOr("RAMP_SECONDS", uint256(0)));
        address oracle = vm.envAddress("ORACLE_ADDRESS");

        vm.startBroadcast(key);
        hook.configurePool(poolKey, baseFee, closedFee, staleFee, staleAfter, closedStaleThreshold, rampSeconds, oracle);
        vm.stopBroadcast();

        console2.log("Configured pool on hook", address(hook));
    }
}
