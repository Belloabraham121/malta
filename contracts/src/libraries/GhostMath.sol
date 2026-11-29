// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @title GhostMath
/// @notice Fee, value and score math for ghost (pretend) and real positions.
/// @dev Design: docs/design/shadow-score.md ("Scoring a ghost", "Loss vs hold").
library GhostMath {
    uint256 internal constant Q64 = 1 << 64;
    uint256 internal constant Q128 = 1 << 128;
    uint256 internal constant Q192 = 1 << 192;
    int256 internal constant WAD = 1e18;
    uint256 internal constant WAD_U = 1e18;

    struct ScoreInput {
        uint256 amount0Start; // ghost token0 at start
        uint256 amount1Start; // ghost token1 at start
        uint256 amount0Now; // same liquidity and range, at the current price
        uint256 amount1Now;
        uint256 fee0; // diluted ghost fees in token0
        uint256 fee1; // diluted ghost fees in token1
        uint160 sqrtPriceX96; // current price (from TWAP), used for every valuation
    }

    /// @notice Fee a ghost with liquidity `liquidity` would have earned in one bucket.
    /// @param feeDelta Bucket fee amount earned over the window (dF).
    /// @param growthDeltaX128 Bucket fee growth over the window, Q128 (dG).
    /// @dev activeL = dF / dG is the fee-weighted harmonic mean of real liquidity. The ghost would
    ///      have shared fees with it: fee = dF * L / (activeL + L). Exact when real liquidity was
    ///      constant; a small overestimate when it varied (Jensen), see shadow-score.md.
    ///      feeDelta is a uint128 difference, so activeL < 2^256 - 2^128 and activeL + L cannot overflow.
    function dilutedFee(uint128 feeDelta, uint256 growthDeltaX128, uint128 liquidity) internal pure returns (uint256) {
        if (feeDelta == 0 || growthDeltaX128 == 0 || liquidity == 0) return 0;
        uint256 activeLiquidity = FullMath.mulDiv(feeDelta, Q128, growthDeltaX128);
        return FullMath.mulDiv(feeDelta, liquidity, activeLiquidity + liquidity);
    }

    /// @notice Token amounts held by `liquidity` in [tickLower, tickUpper) at `sqrtPriceX96`.
    /// @dev Rounds down, like a withdrawal.
    function amountsForLiquidity(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(tickUpper);
        if (sqrtPriceX96 <= sqrtA) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtA, sqrtB, liquidity, false);
        } else if (sqrtPriceX96 < sqrtB) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtB, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtPriceX96, liquidity, false);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtB, liquidity, false);
        }
    }

    /// @notice Value of (amount0, amount1) in token1 at `sqrtPriceX96`.
    /// @dev Same overflow-safe split as Uniswap's OracleLibrary.getQuoteAtTick.
    function valueInToken1(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96) internal pure returns (uint256) {
        uint256 quote;
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * sqrtPriceX96;
            quote = FullMath.mulDiv(amount0, ratioX192, Q192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, Q64);
            quote = FullMath.mulDiv(amount0, ratioX128, Q128);
        }
        return quote + amount1;
    }

    /// @notice (lpValue + fees - holdValue) / holdValue, as a signed WAD (1e18 = +100%).
    /// @dev Returns 0 when the hold value is 0 (nothing to compare against).
    function score(ScoreInput memory s) internal pure returns (int256) {
        uint256 hold = valueInToken1(s.amount0Start, s.amount1Start, s.sqrtPriceX96);
        if (hold == 0) return 0;
        uint256 total =
            valueInToken1(s.amount0Now, s.amount1Now, s.sqrtPriceX96) + valueInToken1(s.fee0, s.fee1, s.sqrtPriceX96);
        uint256 ratio = FullMath.mulDiv(total, WAD_U, hold);
        return SafeCast.toInt256(ratio) - WAD;
    }
}
