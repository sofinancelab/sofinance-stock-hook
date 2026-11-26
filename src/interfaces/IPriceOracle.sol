// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IPriceOracle
/// @notice Freshness check for a tokenized-stock price. The hook does not use the price level,
///         only whether a positive observation exists and how old it is.
/// @dev Implementations should not revert. The hook also catches reverts and treats them as a stale feed.
interface IPriceOracle {
    /// @notice Latest observation.
    /// @return price Signed price in the feed's own units. `<= 0` means unusable.
    /// @return updatedAt Unix time of the observation. `0` means unavailable.
    function latestObservation() external view returns (int256 price, uint256 updatedAt);
}
