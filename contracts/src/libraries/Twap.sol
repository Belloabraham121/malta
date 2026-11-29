// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Twap
/// @notice Time-weighted average tick from a 64-slot ring buffer of tick accumulators.
/// @dev Design: docs/design/contracts.md (MaltaHook storage), shadow-score.md ("TWAP only").
///      One observation is written per new timestamp, so many swaps in one block add one write at most.
///      Accumulators use wrapping arithmetic like Uniswap v3: differences stay correct while the true
///      difference fits in int56.
library Twap {
    uint256 internal constant CARDINALITY = 64;

    struct Observation {
        uint32 time;
        int56 tickCumulative;
    }

    struct State {
        uint8 index; // slot of the newest observation
        uint8 count; // number of written slots, at most CARDINALITY
        int24 lastTick; // tick in force since the newest observation
        Observation[64] obs;
    }

    error TwapAlreadyInitialized();
    error TwapNotInitialized();
    error TwapWindowZero();
    error TwapWindowTooLong(uint32 oldest, uint32 target);

    /// @notice Starts the buffer. Must be called exactly once, when the pool is initialized.
    function initialize(State storage self, uint32 time, int24 tick) internal {
        if (self.count != 0) revert TwapAlreadyInitialized();
        self.obs[0] = Observation({time: time, tickCumulative: 0});
        self.index = 0;
        self.count = 1;
        self.lastTick = tick;
    }

    /// @notice Pre-pays the first-write cost of every empty ring slot (zero to non-zero storage).
    /// @dev Writes a placeholder with time = 1 into slots the buffer has not used yet. Slots past
    ///      `count` are never read, so placeholders cannot change any result. Call after `initialize`.
    function prewarm(State storage self) internal {
        uint256 count = self.count;
        if (count == 0) revert TwapNotInitialized();
        for (uint256 i = count; i < CARDINALITY; ++i) {
            if (self.obs[i].time == 0) self.obs[i] = Observation({time: 1, tickCumulative: 0});
        }
    }

    /// @notice Records that `tick` is the current tick from `time` on.
    /// @dev Never reverts once initialized, so it is safe on the swap path.
    /// @return written True when a new observation slot was written.
    function write(State storage self, uint32 time, int24 tick) internal returns (bool written) {
        uint8 count = self.count;
        if (count == 0) revert TwapNotInitialized();
        uint8 index = self.index;
        Observation memory last = self.obs[index];

        // Same timestamp (same block) or a clock that went backwards: only the in-force tick changes.
        if (time <= last.time) {
            self.lastTick = tick;
            return false;
        }

        int56 cumulative;
        unchecked {
            cumulative = last.tickCumulative + int56(self.lastTick) * int56(uint56(time - last.time));
        }
        // Result is < CARDINALITY (64), so it fits uint8.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint8 next = uint8((uint256(index) + 1) % CARDINALITY);
        self.obs[next] = Observation({time: time, tickCumulative: cumulative});
        self.index = next;
        if (count < CARDINALITY) self.count = count + 1;
        self.lastTick = tick;
        return true;
    }

    /// @notice Mean tick over [now - window, now], rounded toward negative infinity.
    /// @dev Reverts when the buffer does not reach back far enough. Callers that act on money
    ///      must treat that as "no price yet" and refuse to act.
    function meanTick(State storage self, uint32 now_, uint32 window) internal view returns (int24) {
        if (window == 0) revert TwapWindowZero();
        if (self.count == 0) revert TwapNotInitialized();
        if (window > now_) revert TwapWindowTooLong(_oldest(self).time, 0);

        int56 cumNow = _cumulativeAt(self, now_);
        int56 cumThen = _cumulativeAt(self, now_ - window);
        int56 delta;
        unchecked {
            delta = cumNow - cumThen;
        }
        int56 w = int56(uint56(window));
        int56 mean = delta / w;
        if (delta < 0 && delta % w != 0) --mean;
        // A time-weighted mean of int24 ticks lies between the min and max tick, so it fits int24.
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(mean);
    }

    /// @notice Number of observations currently stored.
    function size(State storage self) internal view returns (uint256) {
        return self.count;
    }

    function _oldest(State storage self) private view returns (Observation memory) {
        uint8 count = self.count;
        if (count < CARDINALITY) return self.obs[0];
        return self.obs[(uint256(self.index) + 1) % CARDINALITY];
    }

    /// @dev Slot of the k-th observation in time order (k = 0 is the oldest).
    function _slot(State storage self, uint256 k) private view returns (uint256) {
        uint256 count = self.count;
        uint256 oldestSlot = count < CARDINALITY ? 0 : (uint256(self.index) + 1) % CARDINALITY;
        return (oldestSlot + k) % CARDINALITY;
    }

    function _cumulativeAt(State storage self, uint32 target) private view returns (int56) {
        Observation memory newest = self.obs[self.index];
        if (target >= newest.time) {
            unchecked {
                return newest.tickCumulative + int56(self.lastTick) * int56(uint56(target - newest.time));
            }
        }

        Observation memory oldest = _oldest(self);
        if (target < oldest.time) revert TwapWindowTooLong(oldest.time, target);

        // Binary search for the last observation at or before target. It exists and is not the newest.
        uint256 lo = 0;
        uint256 hi = uint256(self.count) - 1; // newest; its time is > target
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (self.obs[_slot(self, mid)].time <= target) lo = mid;
            else hi = mid;
        }
        Observation memory a = self.obs[_slot(self, lo)];
        Observation memory b = self.obs[_slot(self, hi)];
        if (target == a.time) return a.tickCumulative;

        // The tick is constant between two observations. Multiply before dividing in int256
        // (|diff| < 2^56 and elapsed < 2^32, so no overflow); the result is exact.
        int56 diff;
        unchecked {
            diff = b.tickCumulative - a.tickCumulative;
        }
        int256 part = int256(diff) * int256(uint256(target - a.time)) / int256(uint256(b.time - a.time));
        unchecked {
            // |part| <= |diff| < 2^55, so it fits int56.
            // forge-lint: disable-next-line(unsafe-typecast)
            return a.tickCumulative + int56(part);
        }
    }
}
