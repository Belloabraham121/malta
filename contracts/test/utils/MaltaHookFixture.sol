// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../../src/MaltaHook.sol";
import {MockRegistry} from "./MockRegistry.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Shared setup: a MaltaHook pool and an identical plain pool (no hook) for comparisons.
/// @dev Fee 0.30%, tick spacing 60, so bucket width = 600 ticks. Background liquidity covers
///      [-6000, 6000) in both pools.
abstract contract MaltaHookFixture is Test, Deployers {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint24 internal constant FEE = 3000;
    int24 internal constant SPACING = 60;
    int24 internal constant WIDTH = 600;
    uint128 internal constant BACKGROUND = 1e21;
    uint256 internal constant Q128 = 1 << 128;

    MaltaHook internal hook;
    MockRegistry internal registry;
    PoolKey internal hooked;
    PoolKey internal plain;
    PoolId internal hookedId;
    PoolId internal plainId;

    address internal alice = makeAddr("alice");

    function setUp() public virtual {
        vm.warp(1_000_000);
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        registry = new MockRegistry();
        hook = _deployHook(registry);

        (hooked, hookedId) = initPool(currency0, currency1, IHooks(address(hook)), FEE, SPACING, SQRT_PRICE_1_1);
        (plain, plainId) = initPool(currency0, currency1, IHooks(address(0)), FEE, SPACING, SQRT_PRICE_1_1);
        _addLiquidity(hooked, -6000, 6000, BACKGROUND);
        _addLiquidity(plain, -6000, 6000, BACKGROUND);
    }

    function _flags() internal pure returns (uint160) {
        return uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
    }

    function _deployHook(MockRegistry reg) internal returns (MaltaHook) {
        address target = address(_flags() ^ (uint160(0x4444) << 144));
        deployCodeTo("MaltaHook.sol:MaltaHook", abi.encode(manager, reg), target);
        return MaltaHook(target);
    }

    function _addLiquidity(PoolKey memory k, int24 lower, int24 upper, uint128 liquidity) internal {
        modifyLiquidityRouter.modifyLiquidity(
            k,
            ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: int256(uint256(liquidity)), salt: 0
            }),
            ZERO_BYTES
        );
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amountSpecified) internal returns (BalanceDelta) {
        return swapRouter.swap(
            k,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function _tick(PoolId id) internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(id);
    }

    /// @dev Sum of all bucket totals in [from, to] (at most 200 buckets).
    function _sums(PoolId id, int24 from, int24 to)
        internal
        view
        returns (uint256 fee0, uint256 fee1, uint256 growth0, uint256 growth1)
    {
        MaltaHook.BucketTotals[] memory t = hook.bucketTotals(id, from, to);
        for (uint256 i = 0; i < t.length; ++i) {
            fee0 += t[i].fee0;
            fee1 += t[i].fee1;
            growth0 += t[i].growth0X128;
            growth1 += t[i].growth1X128;
        }
    }

    function _startTotals(uint256 ghostId) internal view returns (MaltaHook.BucketTotals[] memory) {
        MaltaHook.Ghost memory g = hook.getGhost(ghostId);
        int24 width = WIDTH;
        return hook.bucketTotals(g.poolId, g.tickLower / width, g.tickUpper / width - 1);
    }
}
