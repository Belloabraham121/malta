// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../../src/MaltaHook.sol";
import {ForkBase} from "./ForkBase.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice MaltaHook on the real mainnet PoolManager with 175 real ETH/USDC swaps (plan 5.2 early,
///         Gate 1 fork item). Design: docs/design/simulation.md, shadow-score.md.
contract MaltaHookForkTest is ForkBase {
    using StateLibrary for IPoolManager;

    PoolKey internal hooked;
    PoolId internal hookedId;
    int24 internal width; // 100 ticks for spacing 10

    function setUp() public override {
        super.setUp();
        (hooked, hookedId) = _initAtRealPrice(IHooks(address(hook)));
        (, width) = hook.poolConfig(hookedId);
        _seedLikeReal(hooked, 3000, width);
    }

    function test_fork_startsAtRealPrice() public view {
        // Ours is the inverse pair, so the tick is the negative of the real tick (within rounding).
        assertApproxEqAbs(int256(_tick(hookedId)), -int256(_realTick()), 1);
        assertGt(realSwaps.length, 100, "fixture should hold the real swap window");
    }

    /// @dev Replays every real swap by price. The heatmap must account for all swap fee growth exactly,
    ///      and our pool must follow the real price path tick for tick.
    function test_fork_replayRealPricePathConservesFees() public {
        (uint256 g0Start, uint256 g1Start) = MANAGER.getFeeGrowthGlobals(hookedId);
        (uint256 gr0Start, uint256 gr1Start) = _growthSums();

        uint256 swapped;
        for (uint256 i = 0; i < realSwaps.length; ++i) {
            _toBlock(realSwaps[i].blockNumber);
            if (_replayPrice(hooked, realSwaps[i])) ++swapped;
            assertEq(_price(hookedId), realSwaps[i].sqrtPriceX96, "lost the real price path");
        }

        (uint256 g0End, uint256 g1End) = MANAGER.getFeeGrowthGlobals(hookedId);
        (uint256 gr0End, uint256 gr1End) = _growthSums();
        assertEq(gr0End - gr0Start, g0End - g0Start, "token0 growth");
        assertEq(gr1End - gr1Start, g1End - g1Start, "token1 growth");
        emit log_named_uint("real swaps replayed", swapped);
        emit log_named_int("final tick (ours)", _tick(hookedId));

        // TWAP over the last 30 minutes of real trading sits inside the real tick range.
        int24 twap = hook.twapTick(hookedId);
        assertGe(twap, int24(202_379 - 5));
        assertLe(twap, int24(202_512 + 5));
    }

    /// @dev Ghost vs a real position on real order flow. Amount mode (real input amounts), because
    ///      ghost dilution assumes the same volume. Twin pool has the same background plus the real
    ///      position of the ghost's size and range.
    function test_fork_ghostMatchesRealPositionOnRealFlow() public {
        registry.setManager(address(this), true);
        // A hookless USDC/WETH 0.05% pool already exists on mainnet, so the twin uses a second
        // MaltaHook instance (proven in unit tests not to change swap results).
        (PoolKey memory twin, PoolId twinId) = _initAtRealPrice(IHooks(address(_deployHookAt(0x5555))));
        _seedLikeReal(twin, 3000, width);

        int24 t = _tick(hookedId);
        int24 lower = _floor(t, width) - 2 * width;
        int24 upper = _floor(t, width) + 3 * width;
        uint128 L = realLiquidity / 2;
        _addLiquidity(twin, lower, upper, L, bytes32(uint256(1)));

        vm.warp(vm.getBlockTimestamp() + hook.TWAP_WINDOW());
        uint256 ghostId = hook.createGhost(hooked, lower, upper, L);
        MaltaHook.BucketTotals[] memory start = hook.bucketTotals(hookedId, lower / width, upper / width - 1);
        (uint256 in0Before, uint256 in1Before) = MANAGER.getFeeGrowthInside(twinId, lower, upper);

        for (uint256 i = 0; i < realSwaps.length; ++i) {
            _replayAmount(hooked, realSwaps[i]);
            _replayAmount(twin, realSwaps[i]);
            vm.warp(vm.getBlockTimestamp() + 12);
        }
        // Both pools must still be inside the range for the comparison to be exact.
        assertGt(_tick(twinId), lower);
        assertLt(_tick(twinId), upper);

        (uint256 in0After, uint256 in1After) = MANAGER.getFeeGrowthInside(twinId, lower, upper);
        uint256 real0 = (in0After - in0Before) * L / Q128;
        uint256 real1 = (in1After - in1Before) * L / Q128;
        MaltaHook.GhostScore memory s = hook.ghostScore(ghostId, start);

        emit log_named_uint("real position fee USDC", real0);
        emit log_named_uint("ghost fee USDC", s.fee0);
        emit log_named_uint("real position fee WETH", real1);
        emit log_named_uint("ghost fee WETH", s.fee1);
        assertGt(real0 + real1, 0);
        assertApproxEqRel(s.fee0, real0, 5e15, "USDC fee off by more than 0.5%");
        assertApproxEqRel(s.fee1, real1, 5e15, "WETH fee off by more than 0.5%");
    }

    function _growthSums() internal view returns (uint256 g0, uint256 g1) {
        int24 center = _tick(hookedId) / width;
        MaltaHook.BucketTotals[] memory b = hook.bucketTotals(hookedId, center - 99, center + 100);
        for (uint256 i = 0; i < b.length; ++i) {
            g0 += b[i].growth0X128;
            g1 += b[i].growth1X128;
        }
    }
}
