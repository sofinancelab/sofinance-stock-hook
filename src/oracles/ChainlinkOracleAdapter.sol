// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title ChainlinkOracleAdapter
/// @notice Adapts one AggregatorV3 price feed to `IPriceOracle` and checks the L2 sequencer uptime feed.
/// @dev A reverted, non-positive, or incomplete price round becomes `(0, 0)`. Sequencer answer `0` is up and
///      `1` is down. Down, or still inside `gracePeriod` after the sequencer restarted, also becomes `(0, 0)`.
///      The hook then charges the stale trading fee and does not revert the swap.
///
///      `heartbeat` is this feed's own heartbeat. The hook does not read it. Copy it into that pool's
///      `staleAfter` (plus a small buffer) so the open-session window matches the feed. Many equity feeds
///      heartbeat at 24 hours, or update on a 0.5% deviation, so a one-hour window marks a healthy feed stale.
contract ChainlinkOracleAdapter is IPriceOracle {
    IAggregatorV3 public immutable feed;
    IAggregatorV3 public immutable sequencerUptimeFeed;
    /// @notice Seconds after a sequencer restart during which a price is treated as unusable. Equality is still inside the window.
    uint256 public immutable gracePeriod;
    /// @notice The price feed's heartbeat, in seconds. Set the pool's `staleAfter` from this value.
    uint32 public immutable heartbeat;

    error ZeroAddress();
    error GracePeriodTooLong();
    error HeartbeatOutOfBounds();

    uint256 internal constant MAX_GRACE_PERIOD = 1 days;
    uint32 internal constant MIN_HEARTBEAT = 30;
    uint32 internal constant MAX_HEARTBEAT = 14 days;

    constructor(address aggregator, address sequencerUptimeFeed_, uint256 gracePeriod_, uint32 heartbeat_) {
        if (aggregator == address(0) || sequencerUptimeFeed_ == address(0)) revert ZeroAddress();
        if (gracePeriod_ > MAX_GRACE_PERIOD) revert GracePeriodTooLong();
        if (heartbeat_ < MIN_HEARTBEAT || heartbeat_ > MAX_HEARTBEAT) revert HeartbeatOutOfBounds();
        feed = IAggregatorV3(aggregator);
        sequencerUptimeFeed = IAggregatorV3(sequencerUptimeFeed_);
        gracePeriod = gracePeriod_;
        heartbeat = heartbeat_;
    }

    /// @inheritdoc IPriceOracle
    /// @dev Decodes each round with a length check. A short success payload is not catchable with `try/catch`.
    function latestObservation() external view returns (int256 price, uint256 updatedAt) {
        if (!_sequencerUp()) return (0, 0);

        (bool success, bytes memory data) = address(feed).staticcall(abi.encodeCall(IAggregatorV3.latestRoundData, ()));
        if (!success || data.length < 160) return (0, 0);

        uint80 roundId;
        int256 answer;
        uint256 updated;
        uint80 answeredInRound;
        assembly ("memory-safe") {
            // uint80 words are masked. A dirty high bit must not fail the round check.
            // `answer` and `updated` are full ABI words.
            roundId := and(mload(add(data, 32)), 0xffffffffffffffffffff)
            answer := mload(add(data, 64))
            updated := mload(add(data, 128))
            answeredInRound := and(mload(add(data, 160)), 0xffffffffffffffffffff)
        }
        if (answer <= 0 || updated == 0 || answeredInRound < roundId) return (0, 0);
        return (answer, updated);
    }

    /// @dev Answer `0` is up. A down sequencer, a missing start time, or a restart still inside `gracePeriod` is down.
    function _sequencerUp() internal view returns (bool) {
        (bool success, bytes memory data) =
            address(sequencerUptimeFeed).staticcall(abi.encodeCall(IAggregatorV3.latestRoundData, ()));
        if (!success || data.length < 160) return false;

        int256 answer;
        uint256 startedAt;
        assembly ("memory-safe") {
            // Both words are full ABI width. `answer` is int256 (0 up, 1 down).
            answer := mload(add(data, 64))
            startedAt := mload(add(data, 96))
        }
        if (answer != 0 || startedAt == 0 || startedAt > block.timestamp) return false;
        if (block.timestamp - startedAt <= gracePeriod) return false;
        return true;
    }
}
