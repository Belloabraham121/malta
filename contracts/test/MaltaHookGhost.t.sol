// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../src/MaltaHook.sol";
import {Twap} from "../src/libraries/Twap.sol";
import {MaltaHookFixture} from "./utils/MaltaHookFixture.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Plan 1B.7–1B.9. Design: docs/design/shadow-score.md ("Scoring a ghost", manager score),
///         contracts.md (ghost functions).
contract MaltaHookGhostTest is MaltaHookFixture {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address internal bob = makeAddr("bob");

    function setUp() public override {
        super.setUp();
        registry.setManager(alice, true);
        vm.warp(vm.getBlockTimestamp() + hook.TWAP_WINDOW()); // TWAP has a full window of history
    }

    // ---------- 1B.7 createGhost checks ----------

    function test_createRequiresManager() public {
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.NotManager.selector, bob));
        hook.createGhost(hooked, -600, 600, 1e18);
    }

    function test_createRequiresRegisteredPool() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.PoolNotRegistered.selector, plainId));
        hook.createGhost(plain, -600, 600, 1e18);
    }

    function test_createRejectsZeroLiquidity() public {
        vm.prank(alice);
        vm.expectRevert(MaltaHook.ZeroLiquidity.selector);
        hook.createGhost(hooked, -600, 600, 0);
    }

    function test_createRejectsEmptyOrInvertedRange() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.InvalidRange.selector, int24(600), int24(600)));
        hook.createGhost(hooked, 600, 600, 1e18);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.InvalidRange.selector, int24(600), int24(-600)));
        hook.createGhost(hooked, 600, -600, 1e18);
        vm.stopPrank();
    }

    function test_createRejectsTicksOutsideV4Bounds() public {
        int24 below = -887_400; // aligned to 600, below MIN_TICK
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.InvalidRange.selector, below, int24(600)));
        hook.createGhost(hooked, below, 600, 1e18);
    }

    function testFuzz_createRejectsUnalignedTicks(int24 lower, int24 width) public {
        lower = int24(bound(lower, -100_000, 100_000));
        width = int24(bound(width, 1, 10_000));
        int24 upper = lower + width;
        vm.assume(lower % WIDTH != 0 || upper % WIDTH != 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.RangeNotAligned.selector, lower, upper, WIDTH));
        hook.createGhost(hooked, lower, upper, 1e18);
    }

    function test_createRejectsTooWideRange() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.RangeTooWide.selector, uint256(201), uint256(200)));
        hook.createGhost(hooked, -600 * 101, 600 * 100, 1e18);
    }

    function test_createAtMaxWidthWorks() public {
        vm.prank(alice);
        uint256 g = gasleft();
        hook.createGhost(hooked, -600 * 100, 600 * 100, 1e18);
        emit log_named_uint("createGhost gas, 200 buckets", g - gasleft());
    }

    function test_createNeedsTwapHistory() public {
        (PoolKey memory fresh,) = _freshHookedPool();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                Twap.TwapWindowTooLong.selector, uint32(vm.getBlockTimestamp()), uint32(vm.getBlockTimestamp() - 1800)
            )
        );
        hook.createGhost(fresh, -100, 100, 1e18); // fresh pool: spacing 10, width 100
    }

    function test_fifthGhostReverts() public {
        vm.startPrank(alice);
        for (uint256 i = 0; i < 4; ++i) {
            hook.createGhost(hooked, -600, 600, 1e18);
        }
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.TooManyGhosts.selector, alice));
        hook.createGhost(hooked, -600, 600, 1e18);
        vm.stopPrank();
    }

    function test_createStoresAndEmits() public {
        MaltaHook.BucketTotals[] memory expectedTotals = hook.bucketTotals(hookedId, -1, 0);
        uint160 price = hook.twapSqrtPriceX96(hookedId);
        uint32 expiry = uint32(vm.getBlockTimestamp()) + hook.GHOST_LIFETIME();

        vm.expectEmit(true, true, true, true, address(hook));
        emit MaltaHook.GhostCreated(1, alice, hookedId, -600, 600, 1e18, price, expiry, expectedTotals);
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -600, 600, 1e18);

        assertEq(id, 1);
        MaltaHook.Ghost memory g = hook.getGhost(id);
        assertEq(g.owner, alice);
        assertEq(g.tickLower, -600);
        assertEq(g.tickUpper, 600);
        assertEq(g.liquidity, 1e18);
        assertEq(g.startSqrtPriceX96, price);
        assertEq(g.expiry, expiry);
        assertEq(PoolId.unwrap(g.poolId), PoolId.unwrap(hookedId));
        assertEq(g.startTotalsHash, keccak256(abi.encode(expectedTotals)));
        assertTrue(hook.isGhostActive(id));
        assertEq(hook.ghostIdsOf(alice).length, 1);
    }

    // ---------- 1B.8 close and expiry ----------

    function test_closeFreesSlotAndEmits() public {
        vm.startPrank(alice);
        uint256[4] memory ids;
        for (uint256 i = 0; i < 4; ++i) {
            ids[i] = hook.createGhost(hooked, -600, 600, 1e18);
        }
        vm.expectEmit(true, false, false, false, address(hook));
        emit MaltaHook.GhostClosed(ids[1]);
        hook.closeGhost(ids[1]);
        assertFalse(hook.isGhostActive(ids[1]));
        assertEq(hook.ghostIdsOf(alice).length, 3);
        hook.createGhost(hooked, -600, 600, 1e18); // slot is free again
        vm.stopPrank();
    }

    function test_closeChecks() public {
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -600, 600, 1e18);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.NotGhostOwner.selector, id, bob));
        hook.closeGhost(id);

        vm.startPrank(alice);
        hook.closeGhost(id);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.GhostAlreadyClosed.selector, id));
        hook.closeGhost(id);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.GhostNotFound.selector, uint256(99)));
        hook.closeGhost(99);
        vm.stopPrank();
    }

    function test_expiredGhostsArePrunedOnNextCreate() public {
        vm.startPrank(alice);
        uint256 first = hook.createGhost(hooked, -600, 600, 1e18);
        for (uint256 i = 0; i < 3; ++i) {
            hook.createGhost(hooked, -600, 600, 1e18);
        }
        vm.warp(vm.getBlockTimestamp() + hook.GHOST_LIFETIME());
        assertFalse(hook.isGhostActive(first), "expired at expiry time");
        hook.createGhost(hooked, -600, 600, 1e18); // all four expired, so this works
        assertEq(hook.ghostIdsOf(alice).length, 1);
        vm.stopPrank();
    }

    function test_unknownGhostIsInactive() public view {
        assertFalse(hook.isGhostActive(12_345));
    }

    // ---------- 1B.9 scoring ----------

    function test_scoreRejectsWrongStartTotals() public {
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -600, 600, 1e18);
        MaltaHook.BucketTotals[] memory start = _startTotals(id);
        start[0].fee0 += 1;
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.StartTotalsMismatch.selector, id));
        hook.ghostScore(id, start);
    }

    function test_scoreUnknownGhostReverts() public {
        MaltaHook.BucketTotals[] memory empty;
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.GhostNotFound.selector, uint256(7)));
        hook.ghostScore(7, empty);
    }

    function test_scoreIsZeroWhenNothingHappened() public {
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -600, 600, 1e18);
        MaltaHook.GhostScore memory s = hook.ghostScore(id, _startTotals(id));
        assertEq(s.fee0, 0);
        assertEq(s.fee1, 0);
        assertEq(s.score, 0);
        assertEq(s.lpValue, s.holdValue);
        assertTrue(s.active);
    }

    function test_ghostOutOfRangeEarnsNothing() public {
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, 3000, 4200, 1e18); // above the price
        MaltaHook.BucketTotals[] memory start = _startTotals(id);
        _swapsNearPrice(10, 1e18);
        MaltaHook.GhostScore memory s = hook.ghostScore(id, start);
        assertEq(s.fee0, 0);
        assertEq(s.fee1, 0);
    }

    /// @dev Brute-force reference: the ghost's fee must match what a REAL position of the same size
    ///      and range earns in an identical pool where it actually exists.
    ///      Hooked pool: background B. Twin plain pool: background B + real position L on [-600, 600).
    ///      Swaps stay inside [-600, 600), so the real share of every fee is exactly L / (B + L).
    function testFuzz_ghostFeeMatchesRealPosition(uint256 seed, uint128 ghostLiquidity) public {
        uint128 L = uint128(bound(ghostLiquidity, 1e17, 5e21));
        _addLiquidity(plain, -600, 600, L);
        (uint256 in0Before, uint256 in1Before) = manager.getFeeGrowthInside(plainId, -600, 600);

        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -600, 600, L);
        MaltaHook.BucketTotals[] memory start = _startTotals(id);

        for (uint256 i = 0; i < 12; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            bool zeroForOne = seed & 1 == 1;
            int256 amount = -int256(bound(seed >> 8, 1e15, 2e18)); // small: price stays in range
            _swap(hooked, zeroForOne, amount);
            _swap(plain, zeroForOne, amount);
            vm.warp(vm.getBlockTimestamp() + 13);
        }
        assertGt(_tick(plainId), -600);
        assertLt(_tick(plainId), 600);
        assertGt(_tick(hookedId), -600);
        assertLt(_tick(hookedId), 600);

        (uint256 in0After, uint256 in1After) = manager.getFeeGrowthInside(plainId, -600, 600);
        uint256 real0 = (in0After - in0Before) * L / Q128;
        uint256 real1 = (in1After - in1Before) * L / Q128;

        MaltaHook.GhostScore memory s = hook.ghostScore(id, start);
        assertGt(real0 + real1, 0, "reference earned nothing; test proves nothing");
        _assertClose(s.fee0, real0, "token0 ghost fee vs real position");
        _assertClose(s.fee1, real1, "token1 ghost fee vs real position");
    }

    function test_ghostFeeAccuracyExample() public {
        uint128 L = 1e21; // same size as the background: should take half the fees
        _addLiquidity(plain, -600, 600, L);
        (uint256 in0Before,) = manager.getFeeGrowthInside(plainId, -600, 600);
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -600, 600, L);
        MaltaHook.BucketTotals[] memory start = _startTotals(id);
        for (uint256 i = 0; i < 10; ++i) {
            _swap(hooked, true, -1e18);
            _swap(plain, true, -1e18);
        }
        (uint256 in0After,) = manager.getFeeGrowthInside(plainId, -600, 600);
        uint256 real0 = (in0After - in0Before) * L / Q128;
        uint256 ghost0 = hook.ghostScore(id, start).fee0;
        emit log_named_uint("real position fee0", real0);
        emit log_named_uint("ghost fee0", ghost0);
        emit log_named_uint("abs error (wei)", ghost0 > real0 ? ghost0 - real0 : real0 - ghost0);
        assertApproxEqRel(ghost0, real0, 1e12, "expected within 1e-6");
        assertApproxEqRel(real0, 10 * 1e18 * 3 / 1000 / 2, 1e15, "half of the 0.3% fee");
    }

    function test_scoreGoesNegativeWhenPriceRunsAway() public {
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -600, 600, 1e20);
        MaltaHook.BucketTotals[] memory start = _startTotals(id);
        _swap(hooked, false, -5e20); // push the price far above the range
        vm.warp(vm.getBlockTimestamp() + 2 * hook.TWAP_WINDOW());
        assertGt(hook.twapTick(hookedId), 600);
        MaltaHook.GhostScore memory s = hook.ghostScore(id, start);
        assertLt(s.score, 0, "range sold out below market: worse than holding");
        assertLt(s.lpValue, s.holdValue);
    }

    function test_scoreRangeChecks() public {
        MaltaHook.BucketTotals[] memory two = hook.bucketTotals(hookedId, -1, 0);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.PoolNotRegistered.selector, plainId));
        hook.scoreRange(plainId, -600, 600, 1e18, two, SQRT_PRICE_1_1);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.RangeNotAligned.selector, int24(-590), int24(600), WIDTH));
        hook.scoreRange(hookedId, -590, 600, 1e18, two, SQRT_PRICE_1_1);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.InvalidRange.selector, int24(-1200), int24(600)));
        hook.scoreRange(hookedId, -1200, 600, 1e18, two, SQRT_PRICE_1_1); // 3 buckets, 2 totals
    }

    function test_scoreRangeMatchesGhostScore() public {
        vm.prank(alice);
        uint256 id = hook.createGhost(hooked, -1200, 1200, 3e20);
        MaltaHook.BucketTotals[] memory start = _startTotals(id);
        _swapsNearPrice(8, 1e18);
        MaltaHook.Ghost memory g = hook.getGhost(id);
        MaltaHook.GhostScore memory a = hook.ghostScore(id, start);
        MaltaHook.GhostScore memory b = hook.scoreRange(hookedId, -1200, 1200, 3e20, start, g.startSqrtPriceX96);
        assertEq(a.fee0, b.fee0);
        assertEq(a.fee1, b.fee1);
        assertEq(a.score, b.score);
    }

    // ---------- helpers ----------

    function _swapsNearPrice(uint256 n, uint256 size) internal {
        for (uint256 i = 0; i < n; ++i) {
            _swap(hooked, i % 2 == 0, -int256(size));
            vm.warp(vm.getBlockTimestamp() + 13);
        }
    }

    function _assertClose(uint256 got, uint256 expected, string memory why) internal pure {
        // 0.5% (plan 1B.9) or a few wei for tiny fees.
        if (expected < 1e6) assertApproxEqAbs(got, expected, 20, why);
        else assertApproxEqRel(got, expected, 5e15, why);
    }

    function _freshHookedPool() internal returns (PoolKey memory k, PoolId id) {
        (k, id) = initPool(currency0, currency1, hook, 500, 10, SQRT_PRICE_1_1);
    }
}
