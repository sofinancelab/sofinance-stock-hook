// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {ChainlinkOracleAdapter} from "../src/oracles/ChainlinkOracleAdapter.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {Fixture} from "./Fixture.sol";
import {MockAggregator} from "./mocks/FeedMocks.sol";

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
        bytes32 feeTopic = keccak256("FeeApplied(bytes32,uint8,bool)");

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
    /// @dev Setup is not metered. Pools charge 3000 (open session, fresh feed, ramp off).
    ///      Each figure is `PoolSwapTest.swap` callee gas (`vm.lastCallGas`). The repeat swap
    ///      is inside this same transaction, so PoolManager storage stays warm. That number is
    ///      optimistic. A later transaction pays cold account and storage costs; those figures
    ///      are measured by `script/MeasureGas.s.sol` on Anvil, because Foundry 1.10's `vm.cool`
    ///      does not make the next external call cold.
    ///
    ///      The Chainlink path is a second hook pool whose oracle is `ChainlinkOracleAdapter`
    ///      (sequencer up, past the grace period, fresh equity print), still inside this transaction.
    ///      Pins are the optimized build. `forge coverage` turns the optimizer off, so the exact
    ///      asserts are skipped there and `snapshots/SwapTest.json` is left alone.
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

        console2.log("same-tx hook first");
        console2.log(hookCold);
        console2.log("same-tx plain first");
        console2.log(plainCold);
        console2.log("same-tx hook repeat");
        console2.log(hookWarm);
        console2.log("same-tx plain repeat");
        console2.log(plainWarm);

        // Coverage disables the optimizer and would also overwrite snapshots/SwapTest.json.
        if (vm.isContext(VmSafe.ForgeContext.Coverage)) return;

        vm.snapshotValue("coldSwapHook", hookCold);
        vm.snapshotValue("coldSwapPlain", plainCold);
        vm.snapshotValue("warmSwapHook", hookWarm);
        vm.snapshotValue("warmSwapPlain", plainWarm);
        vm.snapshotValue("coldOverhead", hookCold - plainCold);
        vm.snapshotValue("warmOverhead", hookWarm - plainWarm);

        assertEq(hookCold, 182_437);
        assertEq(plainCold, 143_207);
        assertEq(hookWarm, 151_455);
        assertEq(plainWarm, 120_111);
        assertEq(hookWarm - plainWarm, 31_344);
        assertEq(hookCold - plainCold, 39_230);
    }

    /// @notice Same-transaction Chainlink adapter path. Setup matches the mock snapshot: the first
    ///         swap is the first swap of the test, so it writes the stored fee, and the second is warm.
    function test_snapshot_swapGas_chainlink() public {
        vm.pauseGasMetering();
        vm.warp(OPEN);
        PoolKey memory linkKey = _initChainlinkPool();
        assertEq(_quote(linkKey), 3_000);
        vm.resumeGasMetering();

        _swap(linkKey, SWAP_AMOUNT);
        uint256 linkFirst = vm.lastCallGas().gasTotalUsed;
        _swap(linkKey, SWAP_AMOUNT);
        uint256 linkWarm = vm.lastCallGas().gasTotalUsed;

        console2.log("same-tx chainlink first");
        console2.log(linkFirst);
        console2.log("same-tx chainlink repeat");
        console2.log(linkWarm);

        if (vm.isContext(VmSafe.ForgeContext.Coverage)) return;

        vm.snapshotValue("chainlinkFirst", linkFirst);
        vm.snapshotValue("chainlinkWarm", linkWarm);
        assertEq(linkFirst, 204_635);
        assertEq(linkWarm, 173_653);
    }

    /// @notice Same-transaction cost of a pool that reads a fresh volatility oracle.
    /// @dev The comparison pool is the same hook with no volatility schedule, so the delta is the
    ///      extra storage word and the staticcall. Realized vol is inside the linear span, so the
    ///      scale runs. Pins are the optimized build.
    function test_snapshot_swapGas_volatility() public {
        vm.pauseGasMetering();
        VolatilityOracle vol = new VolatilityOracle(address(this));
        vol.setKeeper(address(this), true);
        PoolKey memory hookKey = _initHookPool();
        PoolKey memory volKey = _initHookPool();
        hook.configureVolatility(volKey, address(vol), 10_000, 2_000, 8_000);
        _fresh(OPEN);
        vol.updateVolatility(volKey.toId(), 5_000);
        assertEq(_quote(hookKey), 3_000);
        assertEq(_quote(volKey), 6_500);
        vm.resumeGasMetering();

        _swap(hookKey, SWAP_AMOUNT);
        uint256 hookFirst = vm.lastCallGas().gasTotalUsed;
        _swap(volKey, SWAP_AMOUNT);
        uint256 volFirst = vm.lastCallGas().gasTotalUsed;
        _swap(hookKey, SWAP_AMOUNT);
        uint256 hookWarm = vm.lastCallGas().gasTotalUsed;
        _swap(volKey, SWAP_AMOUNT);
        uint256 volWarm = vm.lastCallGas().gasTotalUsed;

        console2.log("same-tx vol first");
        console2.log(volFirst);
        console2.log("same-tx vol repeat");
        console2.log(volWarm);
        console2.log("same-tx no-vol repeat");
        console2.log(hookWarm);
        console2.log("vol repeat overhead");
        console2.log(volWarm - hookWarm);
        console2.log("same-tx no-vol first");
        console2.log(hookFirst);

        if (vm.isContext(VmSafe.ForgeContext.Coverage)) return;

        vm.snapshotValue("volFirst", volFirst);
        vm.snapshotValue("volWarm", volWarm);
        vm.snapshotValue("volWarmOverhead", volWarm - hookWarm);
        assertEq(volFirst, 194_090);
        assertEq(volWarm, 163_108);
        assertEq(volWarm - hookWarm, 11_641);
        assertEq(volFirst - hookFirst, 11_641);
    }

    function _initChainlinkPool() internal returns (PoolKey memory key) {
        MockAggregator feed = new MockAggregator();
        MockAggregator sequencer = new MockAggregator();
        sequencer.set(0, 1);
        sequencer.setStartedAt(1);
        ChainlinkOracleAdapter adapter =
            new ChainlinkOracleAdapter(address(feed), address(sequencer), 1 hours, 24 hours);
        feed.set(100e8, OPEN);
        key = _hookKey(60);
        hook.configurePool(key, 3_000, 10_000, 30_000, 24 hours + 15 minutes, 4 days, 0, address(adapter));
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -600, tickUpper: 600, liquidityDelta: LIQUIDITY, salt: bytes32(0)
            }),
            ""
        );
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
