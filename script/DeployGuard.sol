// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {HookFlags} from "../src/libraries/HookFlags.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";

/// @notice Chain checks shared by every script. Mainnet and Base mainnet are refused.
abstract contract DeployGuard is Script {
    uint256 internal constant CHAIN_ANVIL = 31_337;
    uint256 internal constant CHAIN_BASE_SEPOLIA = 84_532;

    /// @dev Official Uniswap v4 PoolManager on Base Sepolia (chain id 84532).
    address internal constant BASE_SEPOLIA_POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;

    error MainnetDisabled(uint256 chainId);
    error UnsupportedChain(uint256 chainId);
    error HookAddressMismatch(address predicted, address actual);

    function _rejectMainnet() internal view {
        if (block.chainid == 1 || block.chainid == 8453) revert MainnetDisabled(block.chainid);
    }

    function _requireChain(uint256 expected) internal view {
        _rejectMainnet();
        if (block.chainid != expected) revert UnsupportedChain(block.chainid);
    }

    /// @dev `broadcaster` is the account that will send the CREATE2 transaction.
    function _mine(IPoolManager manager, address owner, address broadcaster)
        internal
        view
        returns (address predicted, bytes32 salt)
    {
        bytes memory args = abi.encode(manager, owner);
        (predicted, salt) = HookMiner.find(broadcaster, HookFlags.mask(), type(StockHoursHook).creationCode, args);
    }

    function _deployMined(IPoolManager manager, address owner, bytes32 salt, address predicted)
        internal
        returns (StockHoursHook hook)
    {
        hook = new StockHoursHook{salt: salt}(manager, owner);
        if (address(hook) != predicted) revert HookAddressMismatch(predicted, address(hook));
    }
}
