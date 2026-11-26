// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {StockHoursHook} from "../src/StockHoursHook.sol";
import {HookCreate2} from "./HookCreate2.sol";

/// @notice Chain guards and the CREATE2 deploy used by the broadcast scripts.
/// @dev Public-network scripts call `_requireBaseSepolia` and use the address below.
///      The hook is mined and deployed through `HookCreate2.FACTORY`, not from the broadcaster.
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

    /// @dev The deployer in the CREATE2 formula is the factory, not `msg.sender`.
    function _mine(IPoolManager manager, address owner) internal view returns (address predicted, bytes32 salt) {
        (predicted, salt) = HookCreate2.mine(manager, owner);
    }

    function _deployMined(IPoolManager manager, address owner, bytes32 salt, address predicted)
        internal
        returns (StockHoursHook hook)
    {
        hook = HookCreate2.deploy(manager, owner, salt, predicted);
    }
}
