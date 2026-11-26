// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPyth} from "../../src/interfaces/IPyth.sol";

contract MockAggregator {
    int256 public answer;
    uint256 public updatedAt;
    uint80 public roundId = 1;
    uint80 public answeredInRound = 1;
    uint256 public startedAt;
    bool public down;

    function set(int256 answer_, uint256 updatedAt_) external {
        answer = answer_;
        updatedAt = updatedAt_;
    }

    function setRound(uint80 roundId_, uint80 answeredInRound_) external {
        roundId = roundId_;
        answeredInRound = answeredInRound_;
    }

    function setStartedAt(uint256 startedAt_) external {
        startedAt = startedAt_;
    }

    function setDown(bool down_) external {
        down = down_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        if (down) revert("aggregator down");
        uint256 started = startedAt == 0 ? updatedAt : startedAt;
        return (roundId, answer, started, updatedAt, answeredInRound);
    }
}

contract MockPyth {
    IPyth.Price public stored;
    bool public down;

    function set(int64 price, uint256 publishTime) external {
        stored = IPyth.Price({price: price, conf: 0, expo: -8, publishTime: publishTime});
    }

    function setFull(int64 price, uint64 conf, int32 expo, uint256 publishTime) external {
        stored = IPyth.Price({price: price, conf: conf, expo: expo, publishTime: publishTime});
    }

    function setDown(bool down_) external {
        down = down_;
    }

    function getPriceUnsafe(bytes32) external view returns (IPyth.Price memory) {
        if (down) revert("pyth down");
        return stored;
    }
}
