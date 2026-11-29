// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Heatmap} from "../../src/libraries/Heatmap.sol";
import {Test} from "forge-std/Test.sol";

contract HeatmapHarness {
    mapping(int24 => Heatmap.Bucket) internal buckets;

    function split(int24 tickBefore, int24 tickAfter, int24 width, bool feeInToken0, uint256 fee, uint256 growth)
        external
        returns (Heatmap.SplitResult memory)
    {
        return Heatmap.split(
            buckets,
            Heatmap.SwapInput({
                tickBefore: tickBefore,
                tickAfter: tickAfter,
                width: width,
                feeInToken0: feeInToken0,
                fee: fee,
                growthX128: growth
            })
        );
    }

    function bucket(int24 b) external view returns (Heatmap.Bucket memory) {
        return buckets[b];
    }

    function bucketOf(int24 tick, int24 width) external pure returns (int24) {
        return Heatmap.bucketOf(tick, width);
    }

    function prewarm(int24 center, uint256 radius) external {
        Heatmap.prewarm(buckets, center, radius);
    }
}

/// @notice Plan 1A.2 and 1A.3. Design: docs/design/shadow-score.md ("The fee heatmap").
contract HeatmapTest is Test {
    int24 internal constant MIN_TICK = -887_272;
    int24 internal constant MAX_TICK = 887_272;

    HeatmapHarness internal h;

    function setUp() public {
        h = new HeatmapHarness();
    }

    function test_bucketOf() public view {
        assertEq(h.bucketOf(0, 10), 0);
        assertEq(h.bucketOf(9, 10), 0);
        assertEq(h.bucketOf(10, 10), 1);
        assertEq(h.bucketOf(-1, 10), -1);
        assertEq(h.bucketOf(-10, 10), -1);
        assertEq(h.bucketOf(-11, 10), -2);
        assertEq(h.bucketOf(MIN_TICK, 600), -1479); // floor(-887272 / 600)
        assertEq(h.bucketOf(MAX_TICK, 600), 1478);
    }

    function test_bucketOfRejectsBadWidth() public {
        vm.expectRevert(abi.encodeWithSelector(Heatmap.InvalidBucketWidth.selector, int24(0)));
        h.bucketOf(5, 0);
        vm.expectRevert(abi.encodeWithSelector(Heatmap.InvalidBucketWidth.selector, int24(-10)));
        h.bucketOf(5, -10);
    }

    function test_noTickMoveGoesToOneBucket() public {
        Heatmap.SplitResult memory r = h.split(15, 15, 10, true, 1000, 7 << 128);
        assertEq(r.touched, 1);
        assertEq(h.bucket(1).feeAmount0, 1000);
        assertEq(h.bucket(1).growth0X128, 7 << 128);
        assertEq(h.bucket(1).feeAmount1, 0);
        assertEq(h.bucket(1).growth1X128, 0);
    }

    function test_proportionalSplit() public {
        // Path [5, 25): 5 ticks in bucket 0, 10 in bucket 1, 5 in bucket 2.
        h.split(5, 25, 10, false, 100, 400);
        assertEq(h.bucket(0).feeAmount1, 25);
        assertEq(h.bucket(1).feeAmount1, 50);
        assertEq(h.bucket(2).feeAmount1, 25);
        assertEq(h.bucket(0).growth1X128, 100);
        assertEq(h.bucket(1).growth1X128, 200);
        assertEq(h.bucket(2).growth1X128, 100);
        assertEq(h.bucket(0).feeAmount0, 0, "wrong token written");
    }

    function test_directionDoesNotMatter() public {
        HeatmapHarness other = new HeatmapHarness();
        h.split(5, 25, 10, true, 100, 400);
        other.split(25, 5, 10, true, 100, 400);
        for (int24 b = 0; b <= 2; ++b) {
            assertEq(h.bucket(b).feeAmount0, other.bucket(b).feeAmount0);
        }
    }

    function test_pathEndingOnBoundaryStopsBeforeIt() public {
        Heatmap.SplitResult memory r = h.split(0, 10, 10, true, 100, 0);
        assertEq(r.touched, 1);
        assertEq(h.bucket(0).feeAmount0, 100);
        assertEq(h.bucket(1).feeAmount0, 0);
    }

    function test_negativeTicks() public {
        // Path [-15, 5): 5 ticks in bucket -2, 10 in bucket -1, 5 in bucket 0.
        h.split(-15, 5, 10, true, 100, 0);
        assertEq(h.bucket(-2).feeAmount0, 25);
        assertEq(h.bucket(-1).feeAmount0, 50);
        assertEq(h.bucket(0).feeAmount0, 25);
    }

    function test_exactly32BucketsIsNotCoarse() public {
        Heatmap.SplitResult memory r = h.split(0, 320, 10, true, 3200, 0);
        assertFalse(r.coarse);
        assertEq(r.touched, 32);
        assertEq(h.bucket(31).feeAmount0, 100);
    }

    function test_33BucketsIsCoarseAndRemainderGoesToLastProcessed() public {
        Heatmap.SplitResult memory r = h.split(0, 330, 10, true, 3300, 0);
        assertTrue(r.coarse);
        assertEq(r.touched, 32);
        assertEq(r.lastBucket, 31);
        assertEq(h.bucket(31).feeAmount0, 200); // own 100 + the unprocessed bucket's 100
        assertEq(h.bucket(32).feeAmount0, 0);
    }

    function test_fullTickRangeSwapIsBounded() public {
        uint256 gasBefore = gasleft();
        Heatmap.SplitResult memory r = h.split(MIN_TICK, MAX_TICK, 1, true, type(uint128).max, type(uint256).max);
        uint256 used = gasBefore - gasleft();
        assertTrue(r.coarse);
        assertEq(r.touched, 32);
        assertLt(used, 1_500_000, "worst case split too expensive");
    }

    function test_gasProfile() public {
        uint256 g = gasleft();
        h.split(5, 5, 100, true, 1000, 1 << 128); // 1 fresh bucket
        emit log_named_uint("1 fresh bucket", g - gasleft());
        g = gasleft();
        h.split(6, 6, 100, true, 1000, 1 << 128); // same bucket again (warm slot, non-zero)
        emit log_named_uint("1 used bucket", g - gasleft());
        g = gasleft();
        h.split(1000, 1150, 100, true, 1000, 1 << 128); // 2 fresh buckets
        emit log_named_uint("2 fresh buckets", g - gasleft());
        g = gasleft();
        h.split(2000, 2399, 100, true, 1000, 1 << 128); // 4 fresh buckets
        emit log_named_uint("4 fresh buckets", g - gasleft());
    }

    function test_prewarmSetsOnesInRadiusOnly() public {
        h.prewarm(-3, 2);
        for (int24 b = -5; b <= -1; ++b) {
            Heatmap.Bucket memory k = h.bucket(b);
            assertEq(k.feeAmount0, 1);
            assertEq(k.feeAmount1, 1);
            assertEq(k.growth0X128, 1);
            assertEq(k.growth1X128, 1);
        }
        assertEq(h.bucket(-6).feeAmount0, 0);
        assertEq(h.bucket(0).growth1X128, 0);
    }

    function test_prewarmKeepsExistingTotals() public {
        h.split(5, 5, 10, true, 1000, 7);
        h.prewarm(0, 1);
        assertEq(h.bucket(0).feeAmount0, 1000);
        assertEq(h.bucket(0).growth0X128, 7);
        assertEq(h.bucket(0).growth1X128, 1); // was zero, now warmed
    }

    function test_prewarmMakesFirstSplitCheap() public {
        HeatmapHarness cold = new HeatmapHarness();
        h.prewarm(0, 0);
        uint256 g = gasleft();
        cold.split(5, 5, 100, true, 1000, 1 << 128);
        uint256 coldGas = g - gasleft();
        g = gasleft();
        h.split(5, 5, 100, true, 1000, 1 << 128);
        uint256 warmGas = g - gasleft();
        emit log_named_uint("cold first split", coldGas);
        emit log_named_uint("warm first split", warmGas);
        assertLt(warmGas + 30_000, coldGas, "prewarm should save two zero-to-nonzero writes");
    }

    /// @dev Prewarm offsets totals by 1, which differences cancel.
    function testFuzz_prewarmChangesNoDelta(int24 tick, uint128 fee, uint256 growth) public {
        tick = int24(bound(tick, -1000, 1000));
        growth = bound(growth, 0, type(uint256).max >> 1);
        HeatmapHarness cold = new HeatmapHarness();
        h.prewarm(Heatmap.bucketOf(tick, 10), 3);

        int24 b = Heatmap.bucketOf(tick, 10);
        Heatmap.Bucket memory warmStart = h.bucket(b);
        h.split(tick, tick, 10, true, fee, growth);
        cold.split(tick, tick, 10, true, fee, growth);
        Heatmap.Bucket memory warmEnd = h.bucket(b);
        assertEq(Heatmap.delta128(warmEnd.feeAmount0, warmStart.feeAmount0), cold.bucket(b).feeAmount0);
        assertEq(Heatmap.delta256(warmEnd.growth0X128, warmStart.growth0X128), cold.bucket(b).growth0X128);
    }

    function test_totalsWrapInsteadOfReverting() public {
        h.split(0, 0, 10, true, type(uint128).max, type(uint256).max);
        h.split(0, 0, 10, true, 2, 2);
        assertEq(h.bucket(0).feeAmount0, 1);
        assertEq(h.bucket(0).growth0X128, 1);
    }

    function test_wrappingDelta() public pure {
        assertEq(Heatmap.delta128(uint128(1), type(uint128).max), 2);
        assertEq(Heatmap.delta256(uint256(1), type(uint256).max), 2);
        assertEq(Heatmap.delta128(uint128(10), uint128(3)), 7);
    }

    /// @dev Shares never create or lose fee or growth, for any path, width and amount.
    function testFuzz_conservation(
        int24 tickBefore,
        int24 tickAfter,
        int24 width,
        bool feeInToken0,
        uint128 fee,
        uint256 growth
    ) public {
        tickBefore = int24(bound(tickBefore, MIN_TICK, MAX_TICK));
        tickAfter = int24(bound(tickAfter, MIN_TICK, MAX_TICK));
        width = int24(bound(width, 1, 20_000));
        growth = bound(growth, 0, type(uint256).max >> 1); // one swap's growth; no wrap in a fresh map

        Heatmap.SplitResult memory r = h.split(tickBefore, tickAfter, width, feeInToken0, fee, growth);

        uint256 feeSum;
        uint256 growthSum;
        for (int24 b = r.firstBucket; b <= r.lastBucket; ++b) {
            Heatmap.Bucket memory k = h.bucket(b);
            feeSum += feeInToken0 ? k.feeAmount0 : k.feeAmount1;
            growthSum += feeInToken0 ? k.growth0X128 : k.growth1X128;
            assertEq(feeInToken0 ? k.feeAmount1 : k.feeAmount0, 0, "other token written");
        }
        assertEq(feeSum, fee, "fee not conserved");
        assertEq(growthSum, growth, "growth not conserved");
        assertLe(r.touched, Heatmap.MAX_BUCKETS_PER_SWAP);
        assertEq(uint256(int256(r.lastBucket) - int256(r.firstBucket)) + 1, r.touched);
    }
}
