// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {VolatilityOracle} from "../src/VolatilityOracle.sol";

contract VolatilityOracleTest is Test {
    VolatilityOracle internal oracle;
    address internal keeper = makeAddr("keeper");
    address internal otherKeeper = makeAddr("otherKeeper");
    PoolId internal id = PoolId.wrap(keccak256("stock-pool"));

    function setUp() public {
        vm.warp(1_781_703_000);
        oracle = new VolatilityOracle(address(this));
        oracle.setKeeper(keeper, true);
    }

    function test_defaultsAndUnsetReadDoesNotRevert() public view {
        assertEq(oracle.owner(), address(this));
        assertEq(oracle.maxStaleAge(), 1 hours);
        assertEq(oracle.MAX_VOLATILITY_BPS(), 100_000);
        assertTrue(oracle.isKeeper(keeper));

        (uint24 bps, uint40 updatedAt, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 0);
        assertEq(updatedAt, 0);
        assertTrue(isStale);
    }

    function test_constructorRejectsZeroOwner() public {
        vm.expectRevert(VolatilityOracle.ZeroAddress.selector);
        new VolatilityOracle(address(0));
    }

    function test_ownerGatesKeepers() public {
        vm.expectEmit(true, false, false, true);
        emit VolatilityOracle.KeeperUpdated(otherKeeper, true);
        oracle.setKeeper(otherKeeper, true);
        assertTrue(oracle.isKeeper(otherKeeper));

        oracle.setKeeper(otherKeeper, false);
        assertFalse(oracle.isKeeper(otherKeeper));

        vm.expectRevert(VolatilityOracle.ZeroAddress.selector);
        oracle.setKeeper(address(0), true);

        vm.prank(keeper);
        vm.expectRevert(VolatilityOracle.NotOwner.selector);
        oracle.setKeeper(otherKeeper, true);
    }

    function test_ownerIsNotAKeeperUntilAuthorized() public {
        vm.expectRevert(VolatilityOracle.NotKeeper.selector);
        oracle.updateVolatility(id, 1_000);

        oracle.setKeeper(address(this), true);
        oracle.updateVolatility(id, 1_000);
        (uint24 bps,, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 1_000);
        assertFalse(isStale);
    }

    function test_keeperWritesAndReplaces() public {
        vm.expectEmit(true, false, false, true);
        emit VolatilityOracle.VolatilityUpdated(id, 2_500, uint40(block.timestamp));
        vm.prank(keeper);
        oracle.updateVolatility(id, 2_500);

        (uint24 bps, uint40 updatedAt, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 2_500);
        assertEq(updatedAt, uint40(block.timestamp));
        assertFalse(isStale);

        vm.warp(block.timestamp + 10);
        vm.prank(keeper);
        oracle.updateVolatility(id, 0);
        (bps, updatedAt, isStale) = oracle.getVolatility(id);
        assertEq(bps, 0);
        assertEq(updatedAt, uint40(block.timestamp));
        assertFalse(isStale);
    }

    function test_removedKeeperCannotWrite() public {
        oracle.setKeeper(keeper, false);
        vm.prank(keeper);
        vm.expectRevert(VolatilityOracle.NotKeeper.selector);
        oracle.updateVolatility(id, 100);

        (uint24 bps, uint40 updatedAt, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 0);
        assertEq(updatedAt, 0);
        assertTrue(isStale);
    }

    function test_volatilityBounds() public {
        vm.startPrank(keeper);
        oracle.updateVolatility(id, oracle.MAX_VOLATILITY_BPS());
        (uint24 bps,, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 100_000);
        assertFalse(isStale);

        vm.expectRevert(VolatilityOracle.VolatilityOutOfBounds.selector);
        oracle.updateVolatility(id, 100_001);
        vm.stopPrank();

        (bps,,) = oracle.getVolatility(id);
        assertEq(bps, 100_000, "a rejected write leaves the previous observation");
    }

    function test_stalenessBoundary() public {
        vm.prank(keeper);
        oracle.updateVolatility(id, 4_200);
        uint256 written = block.timestamp;

        vm.warp(written + 1 hours);
        (uint24 bps, uint40 updatedAt, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 4_200);
        assertEq(updatedAt, uint40(written));
        assertFalse(isStale, "age equal to the window is fresh");

        vm.warp(written + 1 hours + 1);
        (bps,, isStale) = oracle.getVolatility(id);
        assertEq(bps, 4_200, "a stale read still returns the stored value");
        assertTrue(isStale);
    }

    function test_futureTimestampIsStale() public {
        vm.prank(keeper);
        oracle.updateVolatility(id, 8_000);
        vm.warp(block.timestamp - 1);
        (uint24 bps,, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 8_000);
        assertTrue(isStale);
    }

    function test_wideningTheWindowClearsStale() public {
        vm.prank(keeper);
        oracle.updateVolatility(id, 4_200);
        vm.warp(block.timestamp + 2 hours);
        (uint24 bps, uint40 updatedAt, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 4_200);
        assertGt(updatedAt, 0);
        assertTrue(isStale);

        vm.expectEmit(false, false, false, true);
        emit VolatilityOracle.MaxStaleAgeUpdated(3 hours);
        oracle.setMaxStaleAge(3 hours);

        (bps, updatedAt, isStale) = oracle.getVolatility(id);
        assertFalse(isStale);
        assertEq(bps, 4_200);
        assertEq(updatedAt, uint40(block.timestamp - 2 hours));
    }

    function test_maxStaleAgeBounds() public {
        vm.expectRevert(VolatilityOracle.StaleAgeOutOfBounds.selector);
        oracle.setMaxStaleAge(29);
        vm.expectRevert(VolatilityOracle.StaleAgeOutOfBounds.selector);
        oracle.setMaxStaleAge(uint32(14 days + 1));

        oracle.setMaxStaleAge(30);
        assertEq(oracle.maxStaleAge(), 30);
        oracle.setMaxStaleAge(uint32(14 days));
        assertEq(oracle.maxStaleAge(), 14 days);

        vm.prank(keeper);
        vm.expectRevert(VolatilityOracle.NotOwner.selector);
        oracle.setMaxStaleAge(1 hours);
    }

    function test_batchUpdatesEachPool() public {
        PoolId[] memory ids = new PoolId[](3);
        uint24[] memory vols = new uint24[](3);
        ids[0] = id;
        ids[1] = PoolId.wrap(bytes32(uint256(2)));
        ids[2] = PoolId.wrap(bytes32(uint256(3)));
        vols[0] = 1_000;
        vols[1] = 0;
        vols[2] = 100_000;

        vm.prank(keeper);
        oracle.updateVolatilityBatch(ids, vols);

        for (uint256 i; i < ids.length; ++i) {
            (uint24 bps,, bool isStale) = oracle.getVolatility(ids[i]);
            assertEq(bps, vols[i]);
            assertFalse(isStale);
        }
    }

    function test_batchRejectsALengthMismatchAndRollsBack() public {
        PoolId[] memory ids = new PoolId[](2);
        uint24[] memory vols = new uint24[](1);
        ids[0] = id;
        ids[1] = PoolId.wrap(bytes32(uint256(2)));
        vols[0] = 50;

        vm.prank(keeper);
        vm.expectRevert(VolatilityOracle.ArrayLengthMismatch.selector);
        oracle.updateVolatilityBatch(ids, vols);

        PoolId[] memory badIds = new PoolId[](2);
        uint24[] memory badVols = new uint24[](2);
        badIds[0] = id;
        badIds[1] = PoolId.wrap(bytes32(uint256(2)));
        badVols[0] = 50;
        badVols[1] = 100_001;
        vm.prank(keeper);
        vm.expectRevert(VolatilityOracle.VolatilityOutOfBounds.selector);
        oracle.updateVolatilityBatch(badIds, badVols);

        (uint24 bps,, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 0);
        assertTrue(isStale);

        PoolId[] memory none = new PoolId[](0);
        uint24[] memory noneVols = new uint24[](0);
        vm.prank(keeper);
        oracle.updateVolatilityBatch(none, noneVols);
    }

    function test_batchStrangerReverts() public {
        PoolId[] memory ids = new PoolId[](1);
        uint24[] memory vols = new uint24[](1);
        ids[0] = id;
        vols[0] = 10;
        vm.expectRevert(VolatilityOracle.NotKeeper.selector);
        oracle.updateVolatilityBatch(ids, vols);
    }

    function test_twoStepOwnershipMovesKeeperControl() public {
        address next = makeAddr("next");
        vm.expectRevert(VolatilityOracle.ZeroAddress.selector);
        oracle.transferOwnership(address(0));

        vm.expectEmit(true, true, false, true);
        emit VolatilityOracle.OwnershipTransferStarted(address(this), next);
        oracle.transferOwnership(next);

        vm.prank(keeper);
        vm.expectRevert(VolatilityOracle.NotPendingOwner.selector);
        oracle.acceptOwnership();

        vm.prank(next);
        vm.expectEmit(true, true, false, true);
        emit VolatilityOracle.OwnershipTransferred(address(this), next);
        oracle.acceptOwnership();

        assertEq(oracle.owner(), next);
        assertEq(oracle.pendingOwner(), address(0));

        vm.expectRevert(VolatilityOracle.NotOwner.selector);
        oracle.setKeeper(otherKeeper, true);

        vm.prank(next);
        oracle.setKeeper(otherKeeper, true);
        assertTrue(oracle.isKeeper(otherKeeper));
    }

    function testFuzz_onlyKeeperWrites(address stranger, uint24 bps) public {
        vm.assume(stranger != keeper);
        bps = uint24(bound(bps, 0, oracle.MAX_VOLATILITY_BPS()));
        vm.prank(stranger);
        vm.expectRevert(VolatilityOracle.NotKeeper.selector);
        oracle.updateVolatility(id, bps);
    }

    function testFuzz_ownerGatesKeepers(address stranger) public {
        vm.assume(stranger != address(this) && stranger != address(0));
        vm.prank(stranger);
        vm.expectRevert(VolatilityOracle.NotOwner.selector);
        oracle.setKeeper(makeAddr("candidate"), true);
    }

    function testFuzz_boundsAndFreshness(uint24 bps) public {
        uint24 maxBps = oracle.MAX_VOLATILITY_BPS();
        vm.prank(keeper);
        if (bps > maxBps) {
            vm.expectRevert(VolatilityOracle.VolatilityOutOfBounds.selector);
            oracle.updateVolatility(id, bps);
            (uint24 got, uint40 updatedAt, bool isStale) = oracle.getVolatility(id);
            assertEq(got, 0);
            assertEq(updatedAt, 0);
            assertTrue(isStale);
        } else {
            oracle.updateVolatility(id, bps);
            (uint24 got, uint40 updatedAt, bool isStale) = oracle.getVolatility(id);
            assertEq(got, bps);
            assertEq(updatedAt, uint40(block.timestamp));
            assertFalse(isStale);
        }
    }

    function testFuzz_stalenessTracksAge(uint32 age, uint32 window) public {
        window = uint32(bound(window, oracle.MIN_STALE_AGE(), oracle.MAX_STALE_AGE()));
        age = uint32(bound(age, 0, 30 days));
        oracle.setMaxStaleAge(window);

        vm.prank(keeper);
        oracle.updateVolatility(id, 3_333);
        vm.warp(block.timestamp + age);

        (uint24 bps,, bool isStale) = oracle.getVolatility(id);
        assertEq(bps, 3_333);
        assertEq(isStale, age > window);
    }

    function testFuzz_unsetPoolNeverReverts(bytes32 raw) public view {
        (uint24 bps, uint40 updatedAt, bool isStale) = oracle.getVolatility(PoolId.wrap(raw));
        assertEq(bps, 0);
        assertEq(updatedAt, 0);
        assertTrue(isStale);
    }

    function testFuzz_batchAgreesWithTheInputs(uint8 n, uint256 seed) public {
        n = uint8(bound(n, 1, 8));
        PoolId[] memory ids = new PoolId[](n);
        uint24[] memory vols = new uint24[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = PoolId.wrap(keccak256(abi.encode(seed, i)));
            vols[i] = uint24(uint256(keccak256(abi.encode(seed, i, "vol"))) % (oracle.MAX_VOLATILITY_BPS() + 1));
        }
        vm.prank(keeper);
        oracle.updateVolatilityBatch(ids, vols);
        for (uint256 i; i < n; ++i) {
            (uint24 bps,, bool isStale) = oracle.getVolatility(ids[i]);
            assertEq(bps, vols[i]);
            assertFalse(isStale);
        }
    }
}
