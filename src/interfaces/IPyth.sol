// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IPyth
/// @notice The slice of the Pyth contract used to read a price without reverting on staleness.
interface IPyth {
    struct Price {
        int64 price;
        uint64 conf;
        int32 expo;
        uint256 publishTime;
    }

    /// @dev Does not revert when the price is old. Reverts if the price id has never been published.
    function getPriceUnsafe(bytes32 id) external view returns (Price memory price);
}
