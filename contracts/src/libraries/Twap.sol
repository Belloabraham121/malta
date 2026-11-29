// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Twap
/// @notice Time-weighted average tick from a running accumulator plus a 64-slot ring of checkpoints.
/// @dev Design: docs/design/contracts.md (MaltaHook storage), shadow-score.md ("TWAP only").
///      The accumulator is exact: it is updated on every write. A ring checkpoint is saved at most
///      once per MIN_INTERVAL, so 64 slots cover at least 64 minutes even when every block has a
///      swap (found on the mainnet fork: one slot per 12 s block covered only 12.8 minutes).
///      Reads at the window start interpolate between checkpoints, so the start point can be off by
///      at most one interval of tick movement; the end point is always exact.
///      Accumulators wrap like Uniswap v3: differences stay correct while the true difference fits int56.
library Twap {
    uint256 internal constant CARDINALITY = 64;
    uint32 internal constant MIN_INTERVAL = 60;

    struct Observation {
        uint32 time;
        int56 tickCumulative;
    }

    /// @dev Header fits one slot: 8 + 8 + 24 + 32 + 56 bits.
    struct State {
        uint8 index; // slot of the newest checkpoint
        uint8 count; // number of written checkpoints, at most CARDINALITY
        int24 lastTick; // tick in force since lastTime
        uint32 lastTime; // time of the latest write
        int56 cumulative; // exact accumulator at lastTime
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
        self.lastTime = time;
        self.cumulative = 0;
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
    /// @return checkpointed True when a new ring checkpoint was saved.
    function write(State storage self, uint32 time, int24 tick) internal returns (bool checkpointed) {
        if (self.count == 0) revert TwapNotInitialized();
        uint32 lastTime = self.lastTime;

        // Same timestamp (same block) or a clock that went backwards: only the in-force tick changes.
        if (time <= lastTime) {
            self.lastTick = tick;
            return false;
        }

        int56 cumulative;
        unchecked {
            cumulative = self.cumulative + int56(self.lastTick) * int56(uint56(time - lastTime));
        }
        self.cumulative = cumulative;
        self.lastTime = time;
        self.lastTick = tick;

        uint8 index = self.index;
        if (time - self.obs[index].time < MIN_INTERVAL) return false;

        // Result is < CARDINALITY (64), so it fits uint8.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint8 next = uint8((uint256(index) + 1) % CARDINALITY);
        self.obs[next] = Observation({time: time, tickCumulative: cumulative});
        self.index = next;
        if (self.count < CARDINALITY) ++self.count;
        return true;
    }

    /// @notice Mean tick over [now - window, now], rounded toward negative infinity.
    /// @dev Reverts when the ring does not reach back far enough. Callers that act on money must treat
    ///      that as "no price yet" and refuse to act.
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

    /// @notice Number of ring checkpoints currently stored.
    function size(State storage self) internal view returns (uint256) {
        return self.count;
    }

    function _oldest(State storage self) private view returns (Observation memory) {
        if (self.count < CARDINALITY) return self.obs[0];
        return self.obs[(uint256(self.index) + 1) % CARDINALITY];
    }

    /// @dev Slot of the k-th checkpoint in time order (k = 0 is the oldest).
    function _slot(State storage self, uint256 k) private view returns (uint256) {
        uint256 oldestSlot = self.count < CARDINALITY ? 0 : (uint256(self.index) + 1) % CARDINALITY;
        return (oldestSlot + k) % CARDINALITY;
    }

    function _cumulativeAt(State storage self, uint32 target) private view returns (int56) {
        uint32 lastTime = self.lastTime;
        if (target >= lastTime) {
            unchecked {
                return self.cumulative + int56(self.lastTick) * int56(uint56(target - lastTime));
            }
        }

        Observation memory oldest = _oldest(self);
        if (target < oldest.time) revert TwapWindowTooLong(oldest.time, target);

        // The latest write acts as a virtual checkpoint after the newest ring entry.
        Observation memory newest = self.obs[self.index];
        if (target >= newest.time) {
            return _interpolate(newest, Observation({time: lastTime, tickCumulative: self.cumulative}), target);
        }

        // Binary search for the last checkpoint at or before target. It exists and is not the newest.
        uint256 lo = 0;
        uint256 hi = uint256(self.count) - 1;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (self.obs[_slot(self, mid)].time <= target) lo = mid;
            else hi = mid;
        }
        return _interpolate(self.obs[_slot(self, lo)], self.obs[_slot(self, hi)], target);
    }

    /// @dev Linear interpolation of the accumulator between two checkpoints with a.time <= target.
    ///      Multiply before dividing in int256 (|diff| < 2^56, elapsed < 2^32: no overflow).
    function _interpolate(Observation memory a, Observation memory b, uint32 target) private pure returns (int56) {
        if (target == a.time || b.time == a.time) return a.tickCumulative;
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
