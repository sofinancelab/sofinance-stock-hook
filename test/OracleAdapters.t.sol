// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {ChainlinkOracleAdapter} from "../src/oracles/ChainlinkOracleAdapter.sol";
import {PythOracleAdapter} from "../src/oracles/PythOracleAdapter.sol";
import {MockAggregator, MockPyth} from "./mocks/FeedMocks.sol";

contract OracleAdaptersTest is Test {
    uint256 internal constant GRACE = 1 hours;

    function test_chainlink_happyPathAndFailures() public {
        MockAggregator feed = new MockAggregator();
        (ChainlinkOracleAdapter adapter, MockAggregator sequencer) = _adapter(feed);

        feed.set(100e8, 1_700_000_000);
        vm.warp(sequencer.startedAt() + GRACE + 1);
        (int256 price, uint256 updatedAt) = adapter.latestObservation();
        assertEq(price, 100e8);
        assertEq(updatedAt, 1_700_000_000);

        feed.set(-5, 1_700_000_000);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        feed.set(100e8, 0);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(updatedAt, 0);

        feed.set(100e8, 1_700_000_000);
        feed.setRound(5, 4);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);

        feed.setRound(5, 5);
        feed.setDown(true);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        vm.expectRevert(ChainlinkOracleAdapter.ZeroAddress.selector);
        new ChainlinkOracleAdapter(address(0), address(sequencer), GRACE, 1 hours);
        vm.expectRevert(ChainlinkOracleAdapter.ZeroAddress.selector);
        new ChainlinkOracleAdapter(address(feed), address(0), GRACE, 1 hours);
    }

    function test_chainlink_sequencerDownOrGraceIsUnusable() public {
        MockAggregator feed = new MockAggregator();
        (ChainlinkOracleAdapter adapter, MockAggregator sequencer) = _adapter(feed);
        feed.set(100e8, 1_700_000_000);

        sequencer.set(1, 1);
        vm.warp(10 days);
        (int256 price, uint256 updatedAt) = adapter.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        sequencer.set(0, 1);
        sequencer.setStartedAt(block.timestamp);
        vm.warp(block.timestamp + GRACE);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0, "elapsed == grace is still inside the window");

        vm.warp(block.timestamp + 1);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 100e8);
        assertEq(updatedAt, 1_700_000_000);

        sequencer.setDown(true);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);
    }

    function test_chainlink_heartbeatIsStoredPerFeed() public {
        MockAggregator feed = new MockAggregator();
        MockAggregator sequencer = new MockAggregator();
        sequencer.set(0, 1);
        sequencer.setStartedAt(1);
        ChainlinkOracleAdapter equity = new ChainlinkOracleAdapter(address(feed), address(sequencer), GRACE, 24 hours);
        ChainlinkOracleAdapter fast = new ChainlinkOracleAdapter(address(feed), address(sequencer), GRACE, 1 hours);
        assertEq(equity.heartbeat(), 24 hours);
        assertEq(fast.heartbeat(), 1 hours);
    }

    function test_pyth_negativeExponentAndConfidence() public {
        MockPyth pyth = new MockPyth();
        bytes32 id = keccak256("AAPL");
        PythOracleAdapter adapter = new PythOracleAdapter(address(pyth), id, 50);

        // 190.00000000 with expo -8 is 190. A negative exponent must not zero a positive price.
        pyth.setFull(19_000_000_000, 0, -8, 1_700_000_100);
        (int256 price, uint256 updatedAt) = adapter.latestObservation();
        assertEq(price, 190);
        assertEq(updatedAt, 1_700_000_100);

        // expo +2 multiplies: 190 * 100 = 19000.
        pyth.setFull(190, 0, 2, 1_700_000_100);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 19_000);

        // conf/price = 51 bps is wider than the 50 bps cap.
        pyth.setFull(10_000, 51, 0, 1_700_000_100);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        // Equality is still accepted: 50 / 10000 = 50 bps.
        pyth.setFull(10_000, 50, 0, 1_700_000_100);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 10_000);
        assertEq(updatedAt, 1_700_000_100);

        pyth.setFull(19_000_000_000, 0, -8, 0);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);

        pyth.setFull(0, 0, -8, 1_700_000_100);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);

        pyth.setFull(1, 0, -8, 1_700_000_100);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0, "a positive mantissa that scales to zero is unusable");

        pyth.setDown(true);
        pyth.setFull(19_000_000_000, 0, -8, 1_700_000_100);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        vm.expectRevert(PythOracleAdapter.InvalidPythConfig.selector);
        new PythOracleAdapter(address(0), id, 50);
        vm.expectRevert(PythOracleAdapter.InvalidPythConfig.selector);
        new PythOracleAdapter(address(pyth), bytes32(0), 50);
        vm.expectRevert(PythOracleAdapter.InvalidPythConfig.selector);
        new PythOracleAdapter(address(pyth), id, 0);
        vm.expectRevert(PythOracleAdapter.InvalidPythConfig.selector);
        new PythOracleAdapter(address(pyth), id, 10_001);
    }

    function test_chainlink_masksDirtyRoundWords() public {
        DirtyRound feed = new DirtyRound();
        MockAggregator up = new MockAggregator();
        up.set(0, 1);
        up.setStartedAt(1);
        ChainlinkOracleAdapter adapter = new ChainlinkOracleAdapter(address(feed), address(up), GRACE, 24 hours);
        vm.warp(GRACE + 2);
        (int256 price, uint256 updatedAt) = adapter.latestObservation();
        assertEq(price, 100e8);
        assertEq(updatedAt, 1_700_000_000);
    }

    function test_pyth_masksDirtyPriceWords() public {
        DirtyPyth pyth = new DirtyPyth();
        PythOracleAdapter adapter = new PythOracleAdapter(address(pyth), keccak256("AAPL"), 50);
        (int256 price, uint256 updatedAt) = adapter.latestObservation();
        assertEq(price, 190);
        assertEq(updatedAt, 1_700_000_000);
    }

    function test_adapters_doNotRevertOnEmptyCode() public {
        ChainlinkOracleAdapter chainlink = new ChainlinkOracleAdapter(address(0xBEEF), address(0xCAFE), GRACE, 24 hours);
        (int256 price, uint256 updatedAt) = chainlink.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        PythOracleAdapter pyth = new PythOracleAdapter(address(0xBEEF), keccak256("AAPL"), 50);
        (price, updatedAt) = pyth.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);
    }

    function _adapter(MockAggregator feed) internal returns (ChainlinkOracleAdapter adapter, MockAggregator sequencer) {
        sequencer = new MockAggregator();
        sequencer.set(0, 1);
        sequencer.setStartedAt(1);
        adapter = new ChainlinkOracleAdapter(address(feed), address(sequencer), GRACE, 24 hours);
    }
}

/// @dev Returns a round whose uint80 words have dirty high bits. The low 80 bits of both ids are 1.
contract DirtyRound {
    fallback() external {
        assembly ("memory-safe") {
            mstore(0x00, or(1, shl(80, 0xffffffff)))
            mstore(0x20, 10000000000)
            mstore(0x40, 1)
            mstore(0x60, 1700000000)
            mstore(0x80, 1)
            return(0x00, 0xa0)
        }
    }
}

/// @dev Price, confidence, and exponent words carry dirty bits above their ABI widths.
contract DirtyPyth {
    fallback() external {
        assembly ("memory-safe") {
            mstore(0x00, or(19000000000, shl(64, 1)))
            mstore(0x20, or(1, shl(64, 1)))
            mstore(0x40, or(and(sub(0, 8), 0xffffffff), shl(32, 1)))
            mstore(0x60, 1700000000)
            return(0x00, 0x80)
        }
    }
}
