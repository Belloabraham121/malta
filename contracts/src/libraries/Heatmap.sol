// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @title Heatmap
/// @notice Per-bucket running totals of LP fees, split along each swap's tick path.
/// @dev Design: docs/design/shadow-score.md ("The fee heatmap"), contracts.md (bucket storage).
///      Totals wrap (mod 2^128 for amounts, mod 2^256 for growth) and are only read as differences,
///      so adding never reverts. This keeps the swap path safe: the heatmap cannot block trading.
///      Gas (test_gasProfile): ~3k to add to a bucket already in use, ~51k the first time a bucket is
///      touched (two zero-to-nonzero slots). Each bucket pays the first-touch cost only once.
library Heatmap {
    uint256 internal constant MAX_BUCKETS_PER_SWAP = 32;

    /// @dev Three slots: packed fee amounts (token units) and one Q128 growth slot per token, the
    ///      same unit as v4 fee growth. A swap pays fees in one token, so it writes two slots.
    ///      Fee amounts wrap mod 2^128 and growth wraps mod 2^256; both are read as differences.
    struct Bucket {
        uint128 feeAmount0;
        uint128 feeAmount1;
        uint256 growth0X128;
        uint256 growth1X128;
    }

    struct SplitResult {
        int24 firstBucket;
        int24 lastBucket;
        uint256 touched;
        bool coarse;
    }

    struct Path {
        int256 lo;
        int256 hi;
        int256 width;
        uint256 length;
        uint256 fee;
        uint256 growthX128;
        bool feeInToken0;
    }

    /// @param tickBefore Pool tick before the swap.
    /// @param tickAfter Pool tick after the swap.
    /// @param width Bucket width in ticks (tickSpacing * K). Must be > 0.
    /// @param feeInToken0 True when the fee was paid in token0 (the swap's input token).
    /// @param fee LP fee amount of the swap, in the input token.
    /// @param growthX128 Increase in v4 fee growth (Q128) of the input token during the swap.
    struct SwapInput {
        int24 tickBefore;
        int24 tickAfter;
        int24 width;
        bool feeInToken0;
        uint256 fee;
        uint256 growthX128;
    }

    error InvalidBucketWidth(int24 width);

    /// @notice Bucket index holding `tick` (floor division, also for negative ticks).
    function bucketOf(int24 tick, int24 width) internal pure returns (int24) {
        if (width <= 0) revert InvalidBucketWidth(width);
        int24 q = tick / width;
        if (tick < 0 && tick % width != 0) --q;
        return q;
    }

    /// @notice Adds one swap's fee and fee growth to the buckets its path crossed.
    /// @dev See SwapInput for fields. Share of a bucket = ticks of the path inside it / ticks of the
    ///      path. The last processed bucket takes the rounding remainder, so shares always sum to
    ///      exactly `fee` and growth. Paths over MAX_BUCKETS_PER_SWAP buckets put the rest on the
    ///      last processed bucket and report `coarse`.
    function split(mapping(int24 => Bucket) storage buckets, SwapInput memory s)
        internal
        returns (SplitResult memory r)
    {
        if (s.tickBefore == s.tickAfter) {
            int24 only = bucketOf(s.tickBefore, s.width);
            _add(buckets[only], s.feeInToken0, s.fee, s.growthX128);
            return SplitResult({firstBucket: only, lastBucket: only, touched: 1, coarse: false});
        }

        int256 lo = s.tickBefore < s.tickAfter ? int256(s.tickBefore) : int256(s.tickAfter);
        int256 hi = s.tickBefore < s.tickAfter ? int256(s.tickAfter) : int256(s.tickBefore);
        Path memory path = Path({
            lo: lo,
            hi: hi,
            width: int256(s.width),
            // hi > lo here, so the difference is positive.
            // forge-lint: disable-next-line(unsafe-typecast)
            length: uint256(hi - lo),
            fee: s.fee,
            growthX128: s.growthX128,
            feeInToken0: s.feeInToken0
        });

        // Path covers ticks [lo, hi). lo and hi - 1 are ticks of the swap (int24), so the casts are exact.
        // forge-lint: disable-next-line(unsafe-typecast)
        r.firstBucket = bucketOf(int24(path.lo), s.width);
        // forge-lint: disable-next-line(unsafe-typecast)
        int24 last = bucketOf(int24(path.hi - 1), s.width);
        // last >= first because hi - 1 >= lo and bucketOf is monotonic.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 count = uint256(int256(last) - int256(r.firstBucket)) + 1;
        r.coarse = count > MAX_BUCKETS_PER_SWAP;
        r.touched = r.coarse ? MAX_BUCKETS_PER_SWAP : count;
        r.lastBucket = _walk(buckets, path, r.firstBucket, r.touched);
    }

    /// @dev Adds each bucket's share; the last of `steps` buckets takes whatever is left.
    function _walk(mapping(int24 => Bucket) storage buckets, Path memory path, int24 first, uint256 steps)
        private
        returns (int24 b)
    {
        uint256 feeLeft = path.fee;
        uint256 growthLeft = path.growthX128;
        b = first;
        for (uint256 i = 0; i < steps; ++i) {
            if (i == steps - 1) {
                _add(buckets[b], path.feeInToken0, feeLeft, growthLeft);
                return b;
            }
            int256 start = int256(b) * path.width;
            int256 end = start + path.width;
            // The overlap of [start, end) with [lo, hi) is positive for every bucket on the path.
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 overlap = uint256((end < path.hi ? end : path.hi) - (start > path.lo ? start : path.lo));
            uint256 feeShare = path.fee * overlap / path.length;
            uint256 growthShare = FullMath.mulDiv(path.growthX128, overlap, path.length);
            feeLeft -= feeShare;
            growthLeft -= growthShare;
            _add(buckets[b], path.feeInToken0, feeShare, growthShare);
            unchecked {
                ++b;
            }
        }
    }

    /// @notice Pre-pays the first-touch cost of buckets [center - radius, center + radius].
    /// @dev Sets every zero field to 1. Totals are only read as differences, so a start value of 1
    ///      changes no result. Callers bound `radius`.
    function prewarm(mapping(int24 => Bucket) storage buckets, int24 center, uint256 radius) internal {
        // Callers pass a small constant radius, far below 2^255.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 from = int256(center) - int256(radius);
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 to = int256(center) + int256(radius);
        for (int256 i = from; i <= to; ++i) {
            // i is within radius of an int24 bucket index and radius is small, so it fits int24.
            // forge-lint: disable-next-line(unsafe-typecast)
            Bucket storage b = buckets[int24(i)];
            if (b.feeAmount0 == 0 && b.feeAmount1 == 0) {
                b.feeAmount0 = 1;
                b.feeAmount1 = 1;
            }
            if (b.growth0X128 == 0) b.growth0X128 = 1;
            if (b.growth1X128 == 0) b.growth1X128 = 1;
        }
    }

    /// @notice Difference of a mod-2^128 total between two reads (now - start).
    function delta128(uint128 nowValue, uint128 startValue) internal pure returns (uint128) {
        unchecked {
            return nowValue - startValue;
        }
    }

    /// @notice Difference of a mod-2^256 total between two reads (now - start).
    function delta256(uint256 nowValue, uint256 startValue) internal pure returns (uint256) {
        unchecked {
            return nowValue - startValue;
        }
    }

    function _add(Bucket storage bucket, bool feeInToken0, uint256 fee, uint256 growthX128) private {
        // Intentional wrapping: totals are only read as differences, and the swap path must not revert.
        unchecked {
            if (feeInToken0) {
                // A swap fee is at most |int128 amount| < 2^128; wrapping is intended anyway.
                // forge-lint: disable-next-line(unsafe-typecast)
                bucket.feeAmount0 += uint128(fee);
                bucket.growth0X128 += growthX128;
            } else {
                // forge-lint: disable-next-line(unsafe-typecast)
                bucket.feeAmount1 += uint128(fee);
                bucket.growth1X128 += growthX128;
            }
        }
    }
}
