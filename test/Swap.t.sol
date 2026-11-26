// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {StockHoursHook} from "../src/StockHoursHook.sol";
import {Fixture} from "./Fixture.sol";

/// @notice Fork-free swaps through PoolManager, including the trading fee each regime charges.
contract SwapTest is Fixture {
    using PoolIdLibrary for PoolKey;
    using BalanceDeltaLibrary for BalanceDelta;

    uint256 internal constant OPEN = 1_781_703_000; // Wed 17 Jun 2026 09:30 EDT
    uint256 internal constant SATURDAY = 1_781_971_200; // Sat 20 Jun 2026 12:00 EDT
    bytes32 internal constant SWAP_EVENT =
        keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    function test_swap_chargesRegimeFeeAndPaysLessWhenClosed() public {
        PoolKey memory openKey = _initHookPool();
        PoolKey memory closedKey = _initHookPool();
        PoolKey memory staleKey = _initHookPool();

        _fresh(OPEN);
        vm.recordLogs();
        BalanceDelta openDelta = _swap(openKey, SWAP_AMOUNT);
        uint24 openFee = _lastSwapFee(vm.getRecordedLogs());
        assertEq(openFee, 3_000);
        assertLt(openDelta.amount0(), 0);
        assertGt(openDelta.amount1(), 0);
        (,,, uint24 stored) = StateLibrary.getSlot0(manager, openKey.toId());
        assertEq(stored, 3_000);

        _fresh(SATURDAY);
        vm.recordLogs();
        BalanceDelta closedDelta = _swap(closedKey, SWAP_AMOUNT);
        assertEq(_lastSwapFee(vm.getRecordedLogs()), 10_000);
        (,,, stored) = StateLibrary.getSlot0(manager, closedKey.toId());
        assertEq(stored, 10_000);

        vm.warp(OPEN);
        oracle.set(100e8, OPEN - 2 hours);
        vm.recordLogs();
        BalanceDelta staleDelta = _swap(staleKey, SWAP_AMOUNT);
        assertEq(_lastSwapFee(vm.getRecordedLogs()), 30_000);

        // Same liquidity and starting price. A higher trading fee leaves the trader with fewer tokens out.
        assertGt(int256(openDelta.amount1()), int256(closedDelta.amount1()));
        assertGt(int256(closedDelta.amount1()), int256(staleDelta.amount1()));
    }

    function test_swap_oracleDownStillClears() public {
        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        oracle.setRevert(true);

        vm.recordLogs();
        BalanceDelta delta = _swap(key, SWAP_AMOUNT);
        assertEq(_lastSwapFee(vm.getRecordedLogs()), 30_000);
        assertGt(delta.amount1(), 0);

        StockHoursHook.Status memory status = hook.getStatus(key.toId());
        assertEq(uint8(status.regime), uint8(StockHoursHook.Regime.Stale));
        assertFalse(status.oracleOk);
    }

    function test_swap_emitsRegimeChangeOnce() public {
        bytes32 regimeTopic = keccak256("RegimeChanged(bytes32,uint8,uint8,uint24)");
        bytes32 feeTopic = keccak256("FeeApplied(bytes32,uint8,uint24,bool,bool,uint256)");

        PoolKey memory key = _initHookPool();
        _fresh(OPEN);
        vm.recordLogs();
        _swap(key, SWAP_AMOUNT);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, regimeTopic), 1, "first regime");
        assertEq(_count(logs, feeTopic), 1, "first fee");

        vm.recordLogs();
        _swap(key, SWAP_AMOUNT);
        logs = vm.getRecordedLogs();
        assertEq(_count(logs, regimeTopic), 0, "repeat regime");
        assertEq(_count(logs, feeTopic), 1, "repeat fee");

        _fresh(SATURDAY);
        vm.recordLogs();
        _swap(key, SWAP_AMOUNT);
        logs = vm.getRecordedLogs();
        assertEq(_count(logs, regimeTopic), 1, "closed regime");
        assertEq(_lastSwapFee(logs), 10_000);
    }

    function test_gas_hookVsStaticFee() public {
        PoolKey memory hookKey = _initHookPool();
        PoolKey memory plainKey = _initStaticPool(3_000);
        _fresh(OPEN);

        _swap(hookKey, SWAP_AMOUNT);
        uint256 hookCold = vm.lastCallGas().gasTotalUsed;
        _swap(plainKey, SWAP_AMOUNT);
        uint256 plainCold = vm.lastCallGas().gasTotalUsed;

        _swap(hookKey, SWAP_AMOUNT);
        uint256 hookWarm = vm.lastCallGas().gasTotalUsed;
        _swap(plainKey, SWAP_AMOUNT);
        uint256 plainWarm = vm.lastCallGas().gasTotalUsed;

        console2.log("hook swap gas, first (cold)");
        console2.log(hookCold);
        console2.log("static-fee swap gas, first (cold)");
        console2.log(plainCold);
        console2.log("hook swap gas, second (warm)");
        console2.log(hookWarm);
        console2.log("static-fee swap gas, second (warm)");
        console2.log(plainWarm);
        console2.log("warm overhead, hook minus static");
        console2.log(hookWarm - plainWarm);

        assertGt(hookWarm, plainWarm);
        // The hook reads the clock, one calendar slot, and the mock oracle. It should not approach an extra 150k.
        assertLt(hookWarm - plainWarm, 120_000);
        assertEq(_quote(hookKey), 3_000);
    }

    /// @notice Gas of one swap through PoolManager, hook vs the same pool with no hook.
    /// @dev Setup is not metered. Both pools charge 3000 (open session, fresh feed, ramp off).
    ///      Each figure is `PoolSwapTest.swap` callee gas (`vm.lastCallGas`), the call that enters
    ///      `PoolManager.unlock` and `PoolManager.swap`. Written to `snapshots/SwapTest.json`.
    ///      The pins are for the optimized build. `forge coverage` turns the optimizer off, so this
    ///      test does not hold under that command.
    function test_snapshot_swapGas_hookVsPlain() public {
        vm.pauseGasMetering();
        PoolKey memory hookKey = _initHookPool();
        PoolKey memory plainKey = _initStaticPool(3_000);
        _fresh(OPEN);
        assertEq(_quote(hookKey), 3_000);
        vm.resumeGasMetering();

        _swap(hookKey, SWAP_AMOUNT);
        uint256 hookCold = vm.lastCallGas().gasTotalUsed;
        _swap(plainKey, SWAP_AMOUNT);
        uint256 plainCold = vm.lastCallGas().gasTotalUsed;
        _swap(hookKey, SWAP_AMOUNT);
        uint256 hookWarm = vm.lastCallGas().gasTotalUsed;
        _swap(plainKey, SWAP_AMOUNT);
        uint256 plainWarm = vm.lastCallGas().gasTotalUsed;

        vm.snapshotValue("coldSwapHook", hookCold);
        vm.snapshotValue("coldSwapPlain", plainCold);
        vm.snapshotValue("warmSwapHook", hookWarm);
        vm.snapshotValue("warmSwapPlain", plainWarm);
        vm.snapshotValue("coldOverhead", hookCold - plainCold);
        vm.snapshotValue("warmOverhead", hookWarm - plainWarm);

        assertEq(hookCold, 212_275);
        assertEq(plainCold, 143_207);
        assertEq(hookWarm, 164_173);
        assertEq(plainWarm, 120_111);
        assertEq(hookWarm - plainWarm, 44_062);
        assertEq(hookCold - plainCold, 69_068);
    }

    function _quote(PoolKey memory key) private view returns (uint24 fee) {
        (, fee) = hook.quoteFee(key.toId());
    }

    function _lastSwapFee(Vm.Log[] memory logs) private pure returns (uint24 fee) {
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics.length > 0 && logs[i - 1].topics[0] == SWAP_EVENT) {
                (,,,,, fee) = abi.decode(logs[i - 1].data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("swap event missing");
    }

    function _count(Vm.Log[] memory logs, bytes32 topic0) private pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic0) ++n;
        }
    }
}
