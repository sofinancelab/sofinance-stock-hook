// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {NyseTime} from "./NyseTime.sol";

/// @title NyseHolidaySeed
/// @notice NYSE cash-equities full closes and 13:00 America/New_York early closes for 2026 and 2027.
/// @dev Dates follow the NYSE Group holiday calendar published for those years. The hook owner can replace any entry.
///      Weekends are closed by the session rules even when they are not listed here.
library NyseHolidaySeed {
    uint256 internal constant COUNT = 23;

    function count() internal pure returns (uint256) {
        return COUNT;
    }

    /// @notice `kind` is `NyseTime.DAY_CLOSED` (1) or `NyseTime.DAY_EARLY` (2).
    function entry(uint256 index) internal pure returns (uint32 yyyymmdd, uint8 kind) {
        if (index == 0) return (20260101, NyseTime.DAY_CLOSED); // New Year's Day
        if (index == 1) return (20260119, NyseTime.DAY_CLOSED); // Martin Luther King Jr. Day
        if (index == 2) return (20260216, NyseTime.DAY_CLOSED); // Washington's Birthday
        if (index == 3) return (20260403, NyseTime.DAY_CLOSED); // Good Friday
        if (index == 4) return (20260525, NyseTime.DAY_CLOSED); // Memorial Day
        if (index == 5) return (20260619, NyseTime.DAY_CLOSED); // Juneteenth
        if (index == 6) return (20260703, NyseTime.DAY_CLOSED); // Independence Day observed
        if (index == 7) return (20260907, NyseTime.DAY_CLOSED); // Labor Day
        if (index == 8) return (20261126, NyseTime.DAY_CLOSED); // Thanksgiving Day
        if (index == 9) return (20261225, NyseTime.DAY_CLOSED); // Christmas Day
        if (index == 10) return (20261127, NyseTime.DAY_EARLY); // Day after Thanksgiving
        if (index == 11) return (20261224, NyseTime.DAY_EARLY); // Christmas Eve
        if (index == 12) return (20270101, NyseTime.DAY_CLOSED); // New Year's Day
        if (index == 13) return (20270118, NyseTime.DAY_CLOSED); // Martin Luther King Jr. Day
        if (index == 14) return (20270215, NyseTime.DAY_CLOSED); // Washington's Birthday
        if (index == 15) return (20270326, NyseTime.DAY_CLOSED); // Good Friday
        if (index == 16) return (20270531, NyseTime.DAY_CLOSED); // Memorial Day
        if (index == 17) return (20270618, NyseTime.DAY_CLOSED); // Juneteenth observed
        if (index == 18) return (20270705, NyseTime.DAY_CLOSED); // Independence Day observed
        if (index == 19) return (20270906, NyseTime.DAY_CLOSED); // Labor Day
        if (index == 20) return (20271125, NyseTime.DAY_CLOSED); // Thanksgiving Day
        if (index == 21) return (20271224, NyseTime.DAY_CLOSED); // Christmas observed
        if (index == 22) return (20271126, NyseTime.DAY_EARLY); // Day after Thanksgiving
        revert("NyseHolidaySeed: index");
    }
}
