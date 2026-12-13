// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Business-day slot calendar. Monday–Friday UTC. Epoch day 0 is Thursday.
/// @dev Slot k of a deposit is the k-th business day strictly after the deposit's calendar date,
///      at the same time of day as the deposit.
library SlotCalendar {
    uint256 internal constant DAY = 1 days;

    /// @dev Business days with calendar index strictly less than `day`.
    function businessDaysBefore(uint256 day) public pure returns (uint256) {
        uint256 weeks_ = day / 7;
        uint256 rem = day % 7;
        uint256 prefix = rem == 0 ? 0 : rem == 1 ? 1 : rem == 2 ? 2 : rem < 5 ? 2 : rem == 5 ? 3 : 4;
        return weeks_ * 5 + prefix;
    }

    /// @dev Calendar day of the `ordinal`-th business day since epoch day 0. `ordinal` is 1-based.
    function dayFromOrdinal(uint256 ordinal) public pure returns (uint256) {
        uint256 index = ordinal - 1;
        uint256 rem = index % 5;
        uint256 offset = rem == 0 ? 0 : rem == 1 ? 1 : rem == 2 ? 4 : rem == 3 ? 5 : 6;
        return (index / 5) * 7 + offset;
    }

    /// @notice How many slots are due by `nowTs`, capped by the term end `start + duration`.
    function slotsDue(uint256 start, uint256 duration, uint256 nowTs) public pure returns (uint256) {
        uint256 limit = start + duration;
        if (nowTs < limit) limit = nowTs;
        if (limit <= start) return 0;

        uint256 depositDay = start / DAY;
        uint256 tod = start % DAY;
        uint256 limitDay = limit / DAY;
        uint256 lastDay = (limit % DAY) >= tod ? limitDay : limitDay - 1;
        if (lastDay <= depositDay) return 0;

        uint256 firstOrd = businessDaysBefore(depositDay + 1);
        uint256 lastOrd = businessDaysBefore(lastDay + 1);
        return lastOrd > firstOrd ? lastOrd - firstOrd : 0;
    }

    function slotCount(uint256 start, uint256 duration) public pure returns (uint256) {
        return slotsDue(start, duration, start + duration);
    }

    /// @param k 1-based slot index.
    function slotDay(uint256 start, uint256 k) public pure returns (uint256) {
        return dayFromOrdinal(businessDaysBefore(start / DAY + 1) + k);
    }
}
