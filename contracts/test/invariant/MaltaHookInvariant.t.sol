// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHookFixture} from "../utils/MaltaHookFixture.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolDonateTest} from "@uniswap/v4-core/src/test/PoolDonateTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

/// @notice Random actions on the hooked pool and its plain twin. Tracks the swap-only growth.
contract HookHandler is CommonBase, StdUtils {
    using StateLibrary for IPoolManager;

    IPoolManager internal immutable manager;
    PoolSwapTest internal immutable swapRouter;
    PoolModifyLiquidityTest internal immutable lpRouter;
    PoolDonateTest internal immutable donateRouter;
    PoolKey internal hooked;
    PoolKey internal plain;
    PoolId internal hookedId;

    uint256 public swapGrowth0; // sum of fee growth that came from swaps only
    uint256 public swapGrowth1;
    uint256 public swaps;
    uint256 public mismatches; // hooked swap result differed from the plain twin

    constructor(
        IPoolManager manager_,
        PoolSwapTest swapRouter_,
        PoolModifyLiquidityTest lpRouter_,
        PoolDonateTest donateRouter_,
        PoolKey memory hooked_,
        PoolKey memory plain_,
        PoolId hookedId_
    ) {
        manager = manager_;
        swapRouter = swapRouter_;
        lpRouter = lpRouter_;
        donateRouter = donateRouter_;
        hooked = hooked_;
        plain = plain_;
        hookedId = hookedId_;
    }

    function swap(bool zeroForOne, bool exactIn, uint256 amount) external {
        (, int24 tick,,) = manager.getSlot0(hookedId);
        // Keep the price inside the background range so every bucket stays in [-100, 99].
        if (zeroForOne && tick < -4000) zeroForOne = false;
        if (!zeroForOne && tick > 4000) zeroForOne = true;
        amount = bound(amount, 1, 3e19);
        SwapParams memory sp = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: exactIn ? -int256(amount) : int256(amount),
            sqrtPriceLimitX96: zeroForOne
                ? 4_295_128_740
                : 1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341
        });
        PoolSwapTest.TestSettings memory ts = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        (uint256 g0b, uint256 g1b) = manager.getFeeGrowthGlobals(hookedId);
        BalanceDelta a = swapRouter.swap(hooked, sp, ts, "");
        (uint256 g0a, uint256 g1a) = manager.getFeeGrowthGlobals(hookedId);
        BalanceDelta b = swapRouter.swap(plain, sp, ts, "");
        swapGrowth0 += g0a - g0b;
        swapGrowth1 += g1a - g1b;
        if (BalanceDelta.unwrap(a) != BalanceDelta.unwrap(b)) ++mismatches;
        ++swaps;
    }

    function donate(uint256 amount0, uint256 amount1) external {
        donateRouter.donate(hooked, bound(amount0, 0, 1e18), bound(amount1, 0, 1e18), "");
        donateRouter.donate(plain, bound(amount0, 0, 1e18), bound(amount1, 0, 1e18), "");
    }

    function addLiquidity(uint256 seed, uint128 liquidity) external {
        int24 lower = int24(int256(bound(seed, 0, 80)) * 60 - 4800);
        int24 upper = lower + int24(int256(bound(seed >> 16, 1, 80)) * 60);
        ModifyLiquidityParams memory p = ModifyLiquidityParams({
            tickLower: lower,
            tickUpper: upper,
            liquidityDelta: int256(bound(liquidity, 1e15, 1e20)),
            salt: bytes32(seed)
        });
        lpRouter.modifyLiquidity(hooked, p, "");
        lpRouter.modifyLiquidity(plain, p, "");
    }

    function warp(uint256 secondsAhead) external {
        vm.warp(vm.getBlockTimestamp() + bound(secondsAhead, 0, 3600));
    }
}

/// @notice Gate 1 invariants (AUD 9.3): the heatmap conserves swap growth exactly, ignores
///         donations, and the hook never changes a swap's result.
contract MaltaHookInvariantTest is MaltaHookFixture {
    HookHandler internal handler;
    uint256 internal startGrowth0;
    uint256 internal startGrowth1;

    function setUp() public override {
        super.setUp();
        handler = new HookHandler(manager, swapRouter, modifyLiquidityRouter, donateRouter, hooked, plain, hookedId);

        // The handler pays for its own actions.
        _fund(address(handler));
        (,, startGrowth0, startGrowth1) = _sums(hookedId, -100, 99);

        targetContract(address(handler));
    }

    function invariant_heatmapGrowthEqualsSwapGrowth() public view {
        (,, uint256 g0, uint256 g1) = _sums(hookedId, -100, 99);
        assertEq(g0 - startGrowth0, handler.swapGrowth0(), "token0: heatmap != swap growth");
        assertEq(g1 - startGrowth1, handler.swapGrowth1(), "token1: heatmap != swap growth");
    }

    function invariant_hookNeverChangesSwaps() public view {
        assertEq(handler.mismatches(), 0);
    }

    function invariant_hookHoldsNoTokens() public view {
        assertEq(currency0.balanceOf(address(hook)), 0);
        assertEq(currency1.balanceOf(address(hook)), 0);
    }

    function _fund(address who) internal {
        address[3] memory spenders = [address(swapRouter), address(modifyLiquidityRouter), address(donateRouter)];
        for (uint256 c = 0; c < 2; ++c) {
            address token = Currency.unwrap(c == 0 ? currency0 : currency1);
            deal(token, who, 1e30);
            for (uint256 i = 0; i < 3; ++i) {
                vm.prank(who);
                IERC20Like(token).approve(spenders[i], type(uint256).max);
            }
        }
    }
}

interface IERC20Like {
    function approve(address spender, uint256 amount) external returns (bool);
}
