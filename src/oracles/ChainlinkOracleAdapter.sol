// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title ChainlinkOracleAdapter
/// @notice Adapts an AggregatorV3 feed to `IPriceOracle`. A reverted or unusable round becomes `(0, 0)`.
contract ChainlinkOracleAdapter is IPriceOracle {
    IAggregatorV3 public immutable feed;

    error ZeroAddress();

    constructor(address aggregator) {
        if (aggregator == address(0)) revert ZeroAddress();
        feed = IAggregatorV3(aggregator);
    }

    /// @inheritdoc IPriceOracle
    /// @dev Decodes the round with a length check. A short success payload is not catchable with `try/catch`.
    function latestObservation() external view returns (int256 price, uint256 updatedAt) {
        (bool success, bytes memory data) = address(feed).staticcall(abi.encodeCall(IAggregatorV3.latestRoundData, ()));
        if (!success || data.length < 160) return (0, 0);

        uint80 roundId;
        int256 answer;
        uint256 updated;
        uint80 answeredInRound;
        assembly ("memory-safe") {
            roundId := mload(add(data, 32))
            answer := mload(add(data, 64))
            updated := mload(add(data, 128))
            answeredInRound := mload(add(data, 160))
        }
        if (answer <= 0 || updated == 0 || answeredInRound < roundId) return (0, 0);
        return (answer, updated);
    }
}
