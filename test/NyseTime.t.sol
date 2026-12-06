// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {NyseTime} from "../src/libraries/NyseTime.sol";

/// @dev Exposes the internal time library to the test contract.
contract NyseTimeHarness {
    function toNewYork(uint256 timestamp) external pure returns (NyseTime.NyStamp memory) {
        return NyseTime.toNewYork(timestamp);
    }

    function assess(uint256 timestamp, uint8 dayKind, uint16 rampSeconds)
        external
        pure
        returns (NyseTime.Session memory)
    {
        return NyseTime.assess(NyseTime.toNewYork(timestamp), dayKind, rampSeconds);
    }
}

/// @notice Civil time and DST, checked against America/New_York.
contract NyseTimeTest is Test {
    NyseTimeHarness internal clock;

    function setUp() public {
        clock = new NyseTimeHarness();
    }

    function test_vectors_matchNewYork() public view {
        // timestamp, YYYYMMDD, weekday (0 = Sunday), seconds since midnight, daylight saving
        _expect(1_772_807_400, 20260306, 5, 34_200, false); // Fri 09:30 EST, before the March transition
        _expect(1_772_830_800, 20260306, 5, 57_600, false); // Fri 16:00 EST
        _expect(1_772_951_400, 20260308, 0, 5_400, false); // Sun 01:30 EST, before the spring jump
        _expect(1_772_953_199, 20260308, 0, 7_199, false); // 06:59:59 UTC, still EST
        _expect(1_772_953_200, 20260308, 0, 10_800, true); // 07:00:00 UTC, now 03:00 EDT
        _expect(1_772_955_000, 20260308, 0, 12_600, true); // Sun 03:30 EDT
        _expect(1_773_063_000, 20260309, 1, 34_200, true); // Mon 09:30 EDT, first session after the jump
        _expect(1_773_086_399, 20260309, 1, 57_599, true);
        _expect(1_773_086_400, 20260309, 1, 57_600, true); // Mon 16:00 EDT
        _expect(1_781_702_999, 20260617, 3, 34_199, true); // Wed 09:29:59 EDT
        _expect(1_781_703_000, 20260617, 3, 34_200, true); // Wed 09:30:00 EDT
        _expect(1_781_726_399, 20260617, 3, 57_599, true);
        _expect(1_781_726_400, 20260617, 3, 57_600, true); // Wed 16:00 EDT
        _expect(1_781_971_200, 20260620, 6, 43_200, true); // Saturday
        _expect(1_782_057_600, 20260621, 0, 43_200, true); // Sunday
        _expect(1_793_367_000, 20261030, 5, 34_200, true); // Fri 09:30 EDT, before the fall transition
        _expect(1_793_390_400, 20261030, 5, 57_600, true);
        _expect(1_793_511_000, 20261101, 0, 5_400, true); // first 01:30, still EDT
        _expect(1_793_512_799, 20261101, 0, 7_199, true); // 05:59:59 UTC = 01:59:59 EDT
        _expect(1_793_512_800, 20261101, 0, 3_600, false); // 06:00:00 UTC = 01:00:00 EST
        _expect(1_793_514_600, 20261101, 0, 5_400, false); // second 01:30, now EST
        _expect(1_793_629_800, 20261102, 1, 34_200, false); // Mon 09:30 EST
        _expect(1_793_653_200, 20261102, 1, 57_600, false); // Mon 16:00 EST
        _expect(1_000_000_000, 20010908, 6, 78_400, true); // 2001-09-08 21:46:40 EDT
        _expect(1_805_031_000, 20270314, 0, 34_200, true); // DST already started, Sunday
        _expect(1_805_117_400, 20270315, 1, 34_200, true); // Monday after the 2027 spring transition
        _expect(1_825_565_400, 20271107, 0, 5_400, true); // 2027 fall-back Sunday, first 01:30 EDT
        _expect(1_825_684_200, 20271108, 1, 34_200, false); // Monday 09:30 EST
    }

    function test_sessionBounds() public view {
        NyseTime.Session memory openBell = clock.assess(1_781_703_000, NyseTime.DAY_NORMAL, 0);
        assertTrue(openBell.marketOpen);
        assertTrue(openBell.tradingDay);
        assertEq(openBell.openAt, 34_200);
        assertEq(openBell.closeAt, 57_600);

        NyseTime.Session memory beforeBell = clock.assess(1_781_702_999, NyseTime.DAY_NORMAL, 0);
        assertFalse(beforeBell.marketOpen);

        NyseTime.Session memory closeBell = clock.assess(1_781_726_400, NyseTime.DAY_NORMAL, 0);
        assertFalse(closeBell.marketOpen);
        assertTrue(closeBell.tradingDay);

        NyseTime.Session memory saturday = clock.assess(1_781_971_200, NyseTime.DAY_NORMAL, 0);
        assertFalse(saturday.tradingDay);
        assertFalse(saturday.marketOpen);

        NyseTime.Session memory early = clock.assess(1_795_802_340, NyseTime.DAY_EARLY, 0); // 12:59
        assertTrue(early.marketOpen);
        assertTrue(early.earlyClose);
        assertEq(early.closeAt, 46_800);

        NyseTime.Session memory earlyClose = clock.assess(1_795_802_400, NyseTime.DAY_EARLY, 0); // 13:00
        assertFalse(earlyClose.marketOpen);
        assertEq(earlyClose.closeAt, 46_800);

        NyseTime.Session memory holiday = clock.assess(1_781_703_000, NyseTime.DAY_CLOSED, 0);
        assertFalse(holiday.tradingDay);
        assertFalse(holiday.marketOpen);
        assertFalse(holiday.inPreOpenRamp);
    }

    function test_rampWindows() public view {
        uint16 ramp = 600;
        // 09:25 on a normal Wednesday. The ramp does not run before the open: the print is still the prior close.
        NyseTime.Session memory pre = clock.assess(1_781_702_700, NyseTime.DAY_NORMAL, ramp);
        assertFalse(pre.inPreOpenRamp);
        assertFalse(pre.inPostCloseRamp);
        assertFalse(pre.marketOpen);

        NyseTime.Session memory atOpen = clock.assess(1_781_703_000, NyseTime.DAY_NORMAL, ramp);
        assertTrue(atOpen.marketOpen);
        assertFalse(atOpen.inPreOpenRamp);

        // 16:05, 300 seconds after the close.
        NyseTime.Session memory post = clock.assess(1_781_726_700, NyseTime.DAY_NORMAL, ramp);
        assertTrue(post.inPostCloseRamp);
        assertFalse(post.marketOpen);

        // Exactly `ramp` seconds after the close is outside the window.
        NyseTime.Session memory done = clock.assess(1_781_726_400 + 600, NyseTime.DAY_NORMAL, ramp);
        assertFalse(done.inPostCloseRamp);
        assertFalse(done.marketOpen);

        // A holiday has no ramp, even with the window enabled.
        NyseTime.Session memory holiday = clock.assess(1_781_702_700, NyseTime.DAY_CLOSED, ramp);
        assertFalse(holiday.inPreOpenRamp);

        // Saturday has no Monday-style ramp.
        NyseTime.Session memory saturday = clock.assess(1_781_971_200, NyseTime.DAY_NORMAL, ramp);
        assertFalse(saturday.inPreOpenRamp);
        assertFalse(saturday.inPostCloseRamp);
    }

    function test_outOfRangeDoesNotRevert() public view {
        NyseTime.Session memory ancient = clock.assess(0, NyseTime.DAY_NORMAL, 0);
        assertFalse(ancient.marketOpen);
        NyseTime.NyStamp memory ancientStamp = clock.toNewYork(0);
        assertEq(ancientStamp.weekday, 0);

        NyseTime.Session memory future = clock.assess(type(uint64).max, NyseTime.DAY_NORMAL, 0);
        assertFalse(future.marketOpen);
        assertEq(clock.toNewYork(type(uint64).max).weekday, 0);
    }

    function testFuzz_openImpliesRegularWeekdaySession(uint32 raw) public view {
        uint256 timestamp = uint256(raw);
        if (timestamp < 5 hours || timestamp > 4_000_000_000) return;
        NyseTime.NyStamp memory ny = clock.toNewYork(timestamp);
        NyseTime.Session memory session = clock.assess(timestamp, NyseTime.DAY_NORMAL, 0);
        if (session.marketOpen) {
            assertGe(ny.weekday, 1);
            assertLe(ny.weekday, 5);
            assertGe(ny.secondsSinceMidnight, 9 hours + 30 minutes);
            assertLt(ny.secondsSinceMidnight, 16 hours);
        }
        if (ny.weekday == 0 || ny.weekday == 6) {
            assertFalse(session.marketOpen);
            assertFalse(session.tradingDay);
        }
    }

    function testFuzz_earlyCloseIsInsideTheNormalSession(uint32 raw) public view {
        uint256 timestamp = uint256(raw);
        if (timestamp < 5 hours || timestamp > 4_000_000_000) return;
        NyseTime.Session memory early = clock.assess(timestamp, NyseTime.DAY_EARLY, 0);
        if (early.marketOpen) {
            NyseTime.NyStamp memory ny = clock.toNewYork(timestamp);
            assertGe(ny.secondsSinceMidnight, 9 hours + 30 minutes);
            assertLt(ny.secondsSinceMidnight, 13 hours);
        }
    }

    function _expect(uint256 timestamp, uint32 yyyymmdd, uint8 weekday, uint32 secondsSinceMidnight, bool dst)
        private
        view
    {
        NyseTime.NyStamp memory ny = clock.toNewYork(timestamp);
        assertEq(ny.yyyymmdd, yyyymmdd, "date");
        assertEq(ny.weekday, weekday, "weekday");
        assertEq(ny.secondsSinceMidnight, secondsSinceMidnight, "seconds");
        assertEq(ny.isDst, dst, "dst");
    }
}
