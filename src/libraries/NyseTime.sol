// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title NyseTime
/// @notice America/New_York civil time and the NYSE regular session, including US daylight saving time.
/// @dev DST follows the Energy Policy Act of 2005, in force since 2007: second Sunday in March at
///      02:00 America/New_York standard time, through the first Sunday in November at 02:00 daylight time.
///      The conversion was checked against the IANA America/New_York zone for every hour of 2026 and 2027.
///      Timestamps outside 1970-01-01 05:00 UTC .. 9999-12-31 23:59:59 UTC return a closed Sunday sentinel
///      so callers never revert.
library NyseTime {
    uint256 internal constant OPEN_SECONDS = 9 hours + 30 minutes;
    uint256 internal constant CLOSE_SECONDS = 16 hours;
    uint256 internal constant EARLY_CLOSE_SECONDS = 13 hours;

    /// @dev 9999-12-31 23:59:59 UTC. Beyond this, YYYYMMDD no longer fits the calendar key cleanly.
    uint256 internal constant MAX_SUPPORTED_TIMESTAMP = 253_402_300_799;

    uint8 internal constant DAY_NORMAL = 0;
    uint8 internal constant DAY_CLOSED = 1;
    uint8 internal constant DAY_EARLY = 2;

    struct NyStamp {
        uint32 yyyymmdd;
        uint8 weekday; // 0 = Sunday .. 6 = Saturday
        uint32 secondsSinceMidnight;
        bool isDst;
    }

    struct Session {
        bool tradingDay;
        bool marketOpen;
        /// @dev Always false. A ramp before the open would lower the fee while the print is still the prior close.
        bool inPreOpenRamp;
        bool inPostCloseRamp;
        bool earlyClose;
        uint32 openAt;
        uint32 closeAt;
    }

    /// @notice Convert a unix timestamp to America/New_York civil fields.
    /// @dev DST is decided from the UTC month. January, February, and December are standard time.
    ///      April through October are daylight time. Only March and November run the Sunday search.
    ///      The civil date is converted once, and again only when the UTC offset crosses midnight.
    function toNewYork(uint256 timestamp) internal pure returns (NyStamp memory ny) {
        if (timestamp < 5 hours || timestamp > MAX_SUPPORTED_TIMESTAMP) {
            ny.weekday = 0;
            ny.yyyymmdd = timestamp < 5 hours ? 19700101 : 99991231;
            return ny;
        }

        uint256 utcDays = timestamp / 1 days;
        (uint256 year, uint256 month, uint256 day) = _civilFromDays(utcDays);
        bool dst = _dstFromUtcMonth(timestamp, year, month);
        uint256 local = timestamp - (dst ? 4 hours : 5 hours);
        uint256 localDays = local / 1 days;
        if (localDays != utcDays) (year, month, day) = _civilFromDays(localDays);

        ny.yyyymmdd = uint32(year * 10_000 + month * 100 + day);
        ny.weekday = uint8((localDays + 4) % 7);
        ny.secondsSinceMidnight = uint32(local % 1 days);
        ny.isDst = dst;
    }

    /// @notice Regular-session status for an already converted New York stamp.
    /// @param dayKind `DAY_NORMAL`, `DAY_CLOSED`, or `DAY_EARLY`. Any other value is treated as closed.
    /// @param rampSeconds Width of the optional post-close linear ramp. Zero disables it. There is no pre-open ramp.
    function assess(NyStamp memory ny, uint8 dayKind, uint256 rampSeconds)
        internal
        pure
        returns (Session memory session)
    {
        session.openAt = uint32(OPEN_SECONDS);
        bool weekend = ny.weekday == 0 || ny.weekday == 6;
        bool holiday = dayKind != DAY_NORMAL && dayKind != DAY_EARLY;
        if (weekend || holiday) {
            session.closeAt = uint32(CLOSE_SECONDS);
            return session;
        }

        session.tradingDay = true;
        session.earlyClose = dayKind == DAY_EARLY;
        uint256 closeAt = session.earlyClose ? EARLY_CLOSE_SECONDS : CLOSE_SECONDS;
        session.closeAt = uint32(closeAt);

        uint256 sod = ny.secondsSinceMidnight;
        if (sod >= OPEN_SECONDS && sod < closeAt) {
            session.marketOpen = true;
            return session;
        }
        // Before the open the print is still the prior close. The ramp does not run there.
        if (rampSeconds != 0 && sod >= closeAt && sod - closeAt < rampSeconds) {
            session.inPostCloseRamp = true;
        }
    }

    /// @notice True when `timestamp` falls in US daylight saving time.
    function isDst(uint256 timestamp) internal pure returns (bool) {
        if (timestamp > MAX_SUPPORTED_TIMESTAMP) return false;
        (uint256 year, uint256 month,) = _civilFromDays(timestamp / 1 days);
        return _dstFromUtcMonth(timestamp, year, month);
    }

    /// @dev `month` is the UTC month. The Sunday boundaries are computed only in March and November.
    function _dstFromUtcMonth(uint256 timestamp, uint256 year, uint256 month) private pure returns (bool) {
        if (month < 3 || month == 12) return false;
        if (month > 3 && month < 11) return true;
        if (month == 3) return timestamp >= _dstStartUtc(year);
        return timestamp < _dstEndUtc(year);
    }

    function _dstStartUtc(uint256 year) private pure returns (uint256) {
        // Second Sunday of March, 02:00 EST = 07:00 UTC.
        uint256 day = _nthSunday(year, 3, 2);
        return _daysFromCivil(year, 3, day) * 1 days + 7 hours;
    }

    function _dstEndUtc(uint256 year) private pure returns (uint256) {
        // First Sunday of November, 02:00 EDT = 06:00 UTC.
        uint256 day = _nthSunday(year, 11, 1);
        return _daysFromCivil(year, 11, day) * 1 days + 6 hours;
    }

    function _nthSunday(uint256 year, uint256 month, uint256 n) private pure returns (uint256) {
        uint256 dow = (_daysFromCivil(year, month, 1) + 4) % 7;
        uint256 firstSunday = dow == 0 ? 1 : 8 - dow;
        return firstSunday + (n - 1) * 7;
    }

    /// @dev Howard Hinnant, public-domain civil-from-days. `z` is days since 1970-01-01.
    function _civilFromDays(uint256 z) private pure returns (uint256 year, uint256 month, uint256 day) {
        z += 719_468;
        uint256 era = z / 146_097;
        uint256 doe = z - era * 146_097;
        uint256 yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        uint256 y = yoe + era * 400;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        day = doy - (153 * mp + 2) / 5 + 1;
        month = mp < 10 ? mp + 3 : mp - 9;
        year = month <= 2 ? y + 1 : y;
    }

    /// @dev Inverse of `_civilFromDays`.
    function _daysFromCivil(uint256 year, uint256 month, uint256 day) private pure returns (uint256) {
        year -= month <= 2 ? 1 : 0;
        uint256 era = year / 400;
        uint256 yoe = year - era * 400;
        uint256 doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1;
        uint256 doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        return era * 146_097 + doe - 719_468;
    }
}
