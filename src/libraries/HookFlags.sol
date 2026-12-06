// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

/// @title HookFlags
/// @notice Address flags mined for `StockHoursHook`: `afterInitialize`, `beforeSwap`, and `beforeSwapReturnDelta`.
library HookFlags {
    function mask() internal pure returns (uint160) {
        return uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG);
    }
}
