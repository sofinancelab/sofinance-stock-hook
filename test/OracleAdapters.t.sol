// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {ChainlinkOracleAdapter} from "../src/oracles/ChainlinkOracleAdapter.sol";
import {PythOracleAdapter} from "../src/oracles/PythOracleAdapter.sol";
import {MockAggregator, MockPyth} from "./mocks/FeedMocks.sol";

contract OracleAdaptersTest is Test {
    function test_chainlink_happyPathAndFailures() public {
        MockAggregator feed = new MockAggregator();
        ChainlinkOracleAdapter adapter = new ChainlinkOracleAdapter(address(feed));

        feed.set(100e8, 1_700_000_000);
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
        new ChainlinkOracleAdapter(address(0));
    }

    function test_pyth_happyPathAndFailures() public {
        MockPyth pyth = new MockPyth();
        bytes32 id = keccak256("AAPL");
        PythOracleAdapter adapter = new PythOracleAdapter(address(pyth), id);

        pyth.set(19_000_000_000, 1_700_000_100);
        (int256 price, uint256 updatedAt) = adapter.latestObservation();
        assertEq(price, 19_000_000_000);
        assertEq(updatedAt, 1_700_000_100);

        pyth.set(0, 1_700_000_100);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);

        pyth.set(19_000_000_000, 1_700_000_100);
        pyth.setDown(true);
        (price, updatedAt) = adapter.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        vm.expectRevert(PythOracleAdapter.InvalidPythConfig.selector);
        new PythOracleAdapter(address(0), id);
        vm.expectRevert(PythOracleAdapter.InvalidPythConfig.selector);
        new PythOracleAdapter(address(pyth), bytes32(0));
    }

    function test_adapters_doNotRevertOnEmptyCode() public {
        ChainlinkOracleAdapter chainlink = new ChainlinkOracleAdapter(address(0xBEEF));
        (int256 price, uint256 updatedAt) = chainlink.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        PythOracleAdapter pyth = new PythOracleAdapter(address(0xBEEF), keccak256("AAPL"));
        (price, updatedAt) = pyth.latestObservation();
        assertEq(price, 0);
        assertEq(updatedAt, 0);
    }
}
