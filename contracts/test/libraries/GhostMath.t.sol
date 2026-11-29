// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {GhostMath} from "../../src/libraries/GhostMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Plan 1A.4 and 1A.5. Design: docs/design/shadow-score.md ("Scoring a ghost", "Loss vs hold").
contract GhostMathTest is Test {
    uint256 internal constant Q128 = 1 << 128;
    uint256 internal constant Q96 = 1 << 96;

    // ---------- dilutedFee ----------

    function test_dilutedFeeZeroInputs() public pure {
        assertEq(GhostMath.dilutedFee(0, 1, 1), 0);
        assertEq(GhostMath.dilutedFee(1, 0, 1), 0);
        assertEq(GhostMath.dilutedFee(1, 1, 0), 0);
    }

    function test_dilutedFeeEqualLiquidityHalves() public pure {
        // Real liquidity 1e18 earned 1e6 fee. A ghost of the same size would have taken half.
        uint128 fee = 1e6;
        uint256 growth = FullMath.mulDiv(fee, Q128, 1e18);
        assertApproxEqAbs(GhostMath.dilutedFee(fee, growth, 1e18), 5e5, 1);
    }

    /// @dev With constant real liquidity A, the formula equals the brute-force sum
    ///      sum(f_i * L / (A + L)) up to rounding.
    function testFuzz_dilutedFeeMatchesBruteForceWhenLiquidityConstant(
        uint256 seed,
        uint8 swapsRaw,
        uint128 activeRaw,
        uint128 ghostRaw
    ) public pure {
        uint256 swaps = bound(swapsRaw, 1, 20);
        uint256 active = bound(activeRaw, 1e6, 1e30);
        uint128 ghost = uint128(bound(ghostRaw, 1, 1e30));

        uint256 dF;
        uint256 dG;
        uint256 expected;
        for (uint256 i = 0; i < swaps; ++i) {
            uint256 f = bound(uint256(keccak256(abi.encode(seed, i))), 1e6, 1e24);
            dF += f;
            dG += FullMath.mulDiv(f, Q128, active);
            expected += FullMath.mulDiv(f, ghost, active + ghost);
        }

        uint256 got = GhostMath.dilutedFee(uint128(dF), dG, ghost);
        // Rounding only: the reference floors once per swap (up to 1 unit each), the formula floors twice.
        // So allow swaps + 2 units, or 1e-6 relative, whichever is larger.
        uint256 tolerance = expected / 1e6 > swaps + 2 ? expected / 1e6 : swaps + 2;
        assertApproxEqAbs(got, expected, tolerance, "beyond rounding");
    }

    /// @dev When real liquidity varies by +-20%, the formula over-estimates slightly (Jensen) and
    ///      stays within 2%. This is the documented approximation in shadow-score.md.
    function test_dilutedFeeBoundedWhenLiquidityVaries() public pure {
        uint128 ghost = 5e17;
        uint256[5] memory actives = [uint256(8e17), 9e17, 1e18, 11e17, 12e17];
        uint256[5] memory fees = [uint256(3e15), 1e15, 4e15, 1e15, 5e15];
        uint256 dF;
        uint256 dG;
        uint256 truth;
        for (uint256 i = 0; i < 5; ++i) {
            dF += fees[i];
            dG += FullMath.mulDiv(fees[i], Q128, actives[i]);
            truth += FullMath.mulDiv(fees[i], ghost, actives[i] + ghost);
        }
        uint256 got = GhostMath.dilutedFee(uint128(dF), dG, ghost);
        assertGe(got + 1, truth, "should not under-estimate");
        assertLe(got, truth * 102 / 100, "error above 2%");
    }

    function testFuzz_dilutedFeeNeverExceedsBucketFee(uint128 dF, uint256 dG, uint128 ghost) public pure {
        assertLe(GhostMath.dilutedFee(dF, dG, ghost), dF);
    }

    // ---------- amounts ----------

    function test_amountsBelowRangeAreAllToken0() public pure {
        uint160 p = TickMath.getSqrtPriceAtTick(-200);
        (uint256 a0, uint256 a1) = GhostMath.amountsForLiquidity(p, -100, 100, 1e18);
        assertGt(a0, 0);
        assertEq(a1, 0);
    }

    function test_amountsAboveRangeAreAllToken1() public pure {
        uint160 p = TickMath.getSqrtPriceAtTick(200);
        (uint256 a0, uint256 a1) = GhostMath.amountsForLiquidity(p, -100, 100, 1e18);
        assertEq(a0, 0);
        assertGt(a1, 0);
    }

    function test_amountsInRangeAreBoth() public pure {
        (uint256 a0, uint256 a1) = GhostMath.amountsForLiquidity(uint160(Q96), -100, 100, 1e18);
        assertGt(a0, 0);
        assertGt(a1, 0);
        assertApproxEqRel(a0, a1, 1e15, "symmetric range at price 1");
    }

    /// @dev Cross-check against v4-core's reference implementation.
    function testFuzz_amountsMatchV4Reference(int24 lower, int24 width, int24 priceTick, uint128 liquidity)
        public
        pure
    {
        lower = int24(bound(lower, -800_000, 790_000));
        width = int24(bound(width, 1, 10_000));
        int24 upper = lower + width;
        priceTick = int24(bound(priceTick, lower - 5000, upper + 5000));
        liquidity = uint128(bound(liquidity, 1, 1e30));
        uint160 p = TickMath.getSqrtPriceAtTick(priceTick);

        (uint256 a0, uint256 a1) = GhostMath.amountsForLiquidity(p, lower, upper, liquidity);
        (uint256 r0, uint256 r1) = LiquidityAmounts.getAmountsForLiquidity(
            p, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), liquidity
        );
        assertApproxEqAbs(a0, r0, 1);
        assertApproxEqAbs(a1, r1, 1);
    }

    // ---------- value and score ----------

    function test_valueAtPriceOne() public pure {
        assertEq(GhostMath.valueInToken1(100, 50, uint160(Q96)), 150);
    }

    function test_valueAtPriceFour() public pure {
        // sqrt(4) = 2 -> price 4
        assertEq(GhostMath.valueInToken1(100, 50, uint160(2 * Q96)), 450);
    }

    function test_valueHighPriceBranch() public pure {
        uint160 p = TickMath.getSqrtPriceAtTick(800_000); // above 2^128, uses the Q128 branch
        assertGt(uint256(p), uint256(type(uint128).max));
        uint256 v = GhostMath.valueInToken1(1, 0, p);
        uint256 expected = FullMath.mulDiv(FullMath.mulDiv(p, p, 1 << 64), 1, Q128);
        assertEq(v, expected);
    }

    function test_scoreZeroWhenNothingChanged() public pure {
        GhostMath.ScoreInput memory s = GhostMath.ScoreInput({
            amount0Start: 1e18,
            amount1Start: 1e18,
            amount0Now: 1e18,
            amount1Now: 1e18,
            fee0: 0,
            fee1: 0,
            sqrtPriceX96: uint160(Q96)
        });
        assertEq(GhostMath.score(s), 0);
    }

    function test_scoreCountsFees() public pure {
        GhostMath.ScoreInput memory s = GhostMath.ScoreInput({
            amount0Start: 1e18,
            amount1Start: 1e18,
            amount0Now: 1e18,
            amount1Now: 1e18,
            fee0: 1e16,
            fee1: 1e16,
            sqrtPriceX96: uint160(Q96)
        });
        assertEq(GhostMath.score(s), 1e16); // +1%
    }

    function test_scoreNegativeWhenPriceRunsAway() public pure {
        // Start in range at price 1, price then rises past the range: the ghost sold its token0 too
        // cheaply, so it is worth less than holding.
        uint128 liquidity = 1e18;
        (uint256 s0, uint256 s1) = GhostMath.amountsForLiquidity(uint160(Q96), -1000, 1000, liquidity);
        uint160 later = TickMath.getSqrtPriceAtTick(2000);
        (uint256 n0, uint256 n1) = GhostMath.amountsForLiquidity(later, -1000, 1000, liquidity);
        GhostMath.ScoreInput memory s = GhostMath.ScoreInput({
            amount0Start: s0, amount1Start: s1, amount0Now: n0, amount1Now: n1, fee0: 0, fee1: 0, sqrtPriceX96: later
        });
        assertLt(GhostMath.score(s), 0);
    }

    function test_scoreZeroHold() public pure {
        GhostMath.ScoreInput memory s = GhostMath.ScoreInput({
            amount0Start: 0, amount1Start: 0, amount0Now: 5, amount1Now: 5, fee0: 5, fee1: 5, sqrtPriceX96: uint160(Q96)
        });
        assertEq(GhostMath.score(s), 0);
    }
}
