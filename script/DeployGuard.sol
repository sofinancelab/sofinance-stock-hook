// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {HookFlags} from "../src/libraries/HookFlags.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";

/// @notice Mining helpers. Public-network scripts call `_requireBaseSepolia` and use the address below.
abstract contract DeployGuard is Script {
    uint256 internal constant CHAIN_ANVIL = 31_337;
    uint256 internal constant CHAIN_BASE_SEPOLIA = 84_532;

    /// @dev Official Uniswap v4 PoolManager on Base Sepolia (chain id 84532).
    ///      Source: Uniswap v4 deployments, Base Sepolia row.
    ///      https://developers.uniswap.org/docs/protocols/v4/deployments
    address internal constant BASE_SEPOLIA_POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;

    error UnsupportedChain(uint256 chainId);
    error HookAddressMismatch(address predicted, address actual);

    function _requireBaseSepolia() internal view {
        if (block.chainid != CHAIN_BASE_SEPOLIA) revert UnsupportedChain(block.chainid);
    }

    /// @dev Local Anvil only. This is not a public-network deploy.
    function _requireAnvil() internal view {
        if (block.chainid != CHAIN_ANVIL) revert UnsupportedChain(block.chainid);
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
