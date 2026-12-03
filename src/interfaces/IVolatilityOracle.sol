// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IVolatilityOracle
/// @notice Realized-volatility read for one Uniswap v4 pool.
/// @dev Implementations must not revert. An unset pool returns `isStale = true`.
///      `volatilityBps` is annualized realized volatility in basis points: 10_000 bps is 100%.
///      That unit is not the Uniswap fee unit. The fee unit is a hundredth of a bip.
interface IVolatilityOracle {
    /// @notice Latest keeper write for `poolId`.
    /// @return volatilityBps Stored annualized volatility in basis points. 0 when the pool has no write.
    /// @return updatedAt Unix time of that write. 0 when the pool has no write.
    /// @return isStale True when the pool is unset or the write is older than the oracle's staleness window.
    ///         A stale read still returns the stored `volatilityBps`. Callers that size a trading fee must
    ///         treat `isStale` as unusable and must not use the number.
    function getVolatility(PoolId poolId) external view returns (uint24 volatilityBps, uint40 updatedAt, bool isStale);
}
