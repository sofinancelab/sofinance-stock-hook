// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {HookFlags} from "../src/libraries/HookFlags.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";

/// @title HookCreate2
/// @notice Mine and deploy `StockHoursHook` through the deterministic CREATE2 factory.
/// @dev `forge script --broadcast` does not CREATE2 from the broadcaster. Salted `new`
///      is sent to `0x4e59b44847b379578588920cA78FbF26c0B4956C`. Mining against the
///      broadcaster produces an address whose low bits are not `0x1088`, and the
///      constructor reverts `HookAddressNotValid`. This helper calls the factory
///      itself, so a dry run and a broadcast use the same deployer.
///
///      Tests and the in-memory demo still mine from `address(this)`. They deploy
///      with `new {salt}` from that contract, and the factory is not involved.
library HookCreate2 {
    /// @dev Arachnid deterministic deployer. Present on Anvil and on Base Sepolia.
    address internal constant FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// @dev Runtime bytecode at `FACTORY`. Etched in tests when the factory is absent.
    bytes internal constant FACTORY_CODE =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";

    error Create2FactoryMissing();
    error Create2DeployFailed();

    function mine(IPoolManager manager, address owner) internal view returns (address predicted, bytes32 salt) {
        if (FACTORY.code.length == 0) revert Create2FactoryMissing();
        bytes memory args = abi.encode(manager, owner);
        (predicted, salt) = HookMiner.find(FACTORY, HookFlags.mask(), type(StockHoursHook).creationCode, args);
    }

    function deploy(IPoolManager manager, address owner, bytes32 salt, address predicted)
        internal
        returns (StockHoursHook hook)
    {
        if (FACTORY.code.length == 0) revert Create2FactoryMissing();
        bytes memory init = abi.encodePacked(type(StockHoursHook).creationCode, abi.encode(manager, owner));
        (bool ok, bytes memory ret) = FACTORY.call(abi.encodePacked(salt, init));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
        if (ret.length < 20) revert Create2DeployFailed();
        address deployed;
        assembly ("memory-safe") {
            // The factory returns the raw 20-byte address, left-aligned in the word.
            deployed := shr(96, mload(add(ret, 32)))
        }
        if (deployed != predicted) revert Create2DeployFailed();
        hook = StockHoursHook(deployed);
        if (uint160(deployed) & Hooks.ALL_HOOK_MASK != HookFlags.mask()) revert Create2DeployFailed();
    }
}
