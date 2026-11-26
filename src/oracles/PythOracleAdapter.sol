// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPriceOracle} from "../interfaces/IPriceOracle.sol";
import {IPyth} from "../interfaces/IPyth.sol";

/// @title PythOracleAdapter
/// @notice Adapts one Pyth price id to `IPriceOracle`.
/// @dev Uses `getPriceUnsafe` so an old publish time is returned instead of reverting. The hook decides staleness.
///      The expo is ignored: the hook only checks that the price is positive.
contract PythOracleAdapter is IPriceOracle {
    IPyth public immutable pyth;
    bytes32 public immutable priceId;

    error InvalidPythConfig();

    constructor(address pyth_, bytes32 priceId_) {
        if (pyth_ == address(0) || priceId_ == bytes32(0)) revert InvalidPythConfig();
        pyth = IPyth(pyth_);
        priceId = priceId_;
    }

    /// @inheritdoc IPriceOracle
    /// @dev Decodes the price with a length check. A short success payload is not catchable with `try/catch`.
    function latestObservation() external view returns (int256 price, uint256 updatedAt) {
        (bool success, bytes memory data) = address(pyth).staticcall(abi.encodeCall(IPyth.getPriceUnsafe, (priceId)));
        if (!success || data.length < 128) return (0, 0);

        int64 raw;
        uint256 published;
        assembly ("memory-safe") {
            raw := mload(add(data, 32))
            published := mload(add(data, 128))
        }
        if (raw <= 0 || published == 0) return (0, 0);
        return (int256(raw), published);
    }
}
