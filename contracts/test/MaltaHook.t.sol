// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../src/MaltaHook.sol";
import {Twap} from "../src/libraries/Twap.sol";
import {MaltaHookFixture} from "./utils/MaltaHookFixture.sol";
import {MockRegistry} from "./utils/MockRegistry.sol";
import {MultiSwapper} from "./utils/MultiSwapper.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

/// @notice Plan 1B.1–1B.6, 1B.9 (pool views) and Gate 1 callback checks.
/// Design: docs/design/contracts.md (MaltaHook), shadow-score.md ("The fee heatmap").
contract MaltaHookTest is MaltaHookFixture {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    // ---------- 1B.1 permissions and deployment ----------

    function test_permissionsAreExactlyThree() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.afterInitialize);
        assertTrue(p.beforeSwap);
        assertTrue(p.afterSwap);
        assertFalse(p.beforeInitialize);
        assertFalse(p.beforeAddLiquidity);
        assertFalse(p.afterAddLiquidity);
        assertFalse(p.beforeRemoveLiquidity);
        assertFalse(p.afterRemoveLiquidity);
        assertFalse(p.beforeDonate);
        assertFalse(p.afterDonate);
        assertFalse(p.beforeSwapReturnDelta);
        assertFalse(p.afterSwapReturnDelta);
        assertFalse(p.afterAddLiquidityReturnDelta);
        assertFalse(p.afterRemoveLiquidityReturnDelta);
    }

    function test_addressBitsMatchPermissions() public view {
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, _flags());
    }

    function test_deployAtWrongAddressReverts() public {
        vm.expectRevert();
        new MaltaHook(manager, registry);
    }

    function test_deployWithZeroRegistryReverts() public {
        bytes memory args = abi.encode(manager, address(0));
        (, bytes32 salt) = HookMiner.find(address(this), _flags(), type(MaltaHook).creationCode, args);
        vm.expectRevert(MaltaHook.ZeroAddress.selector);
        new MaltaHook{salt: salt}(manager, MockRegistry(address(0)));
    }

    function test_deployWithMinedSalt() public {
        bytes memory args = abi.encode(manager, registry);
        (address expected, bytes32 salt) = HookMiner.find(address(this), _flags(), type(MaltaHook).creationCode, args);
        MaltaHook deployed = new MaltaHook{salt: salt}(manager, registry);
        assertEq(address(deployed), expected);
        assertEq(address(deployed.registry()), address(registry));
    }

    // ---------- 1B.2 afterInitialize ----------

    function test_initializeRegistersPool() public view {
        (bool registered, int24 width) = hook.poolConfig(hookedId);
        assertTrue(registered);
        assertEq(width, WIDTH);
        assertEq(hook.twapSize(hookedId), 1);
    }

    function test_initializeEmitsAndPrewarms() public {
        (Currency c0, Currency c1) = _newPair();
        PoolKey memory k = PoolKey(c0, c1, FEE, SPACING, IHooks(address(hook)));
        int24 startTick = 1234;
        vm.expectEmit(true, false, false, true, address(hook));
        emit MaltaHook.PoolRegistered(k.toId(), WIDTH, startTick);
        uint256 g = gasleft();
        manager.initialize(k, _sqrtAt(startTick));
        emit log_named_uint("initialize gas (with prewarm)", g - gasleft());

        // Start tick 1234 is in bucket 2; buckets -6..10 are warmed, 11 is not.
        MaltaHook.BucketTotals[] memory t = hook.bucketTotals(k.toId(), -6, 11);
        for (uint256 i = 0; i < 17; ++i) {
            assertEq(t[i].fee0, 1);
            assertEq(t[i].fee1, 1);
            assertEq(t[i].growth0X128, 1);
            assertEq(t[i].growth1X128, 1);
        }
        assertEq(t[17].fee0, 0, "bucket 11 should be cold");
    }

    function test_plainPoolIsNotRegistered() public view {
        (bool registered,) = hook.poolConfig(plainId);
        assertFalse(registered);
    }

    // ---------- Gate 1: only PoolManager can call callbacks ----------

    function test_callbacksRevertForAnyoneButPoolManager() public {
        SwapParams memory sp = SwapParams({zeroForOne: true, amountSpecified: -1, sqrtPriceLimitX96: MIN_PRICE_LIMIT});
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterInitialize(address(this), hooked, SQRT_PRICE_1_1, 0);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), hooked, sp, ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterSwap(address(this), hooked, sp, BalanceDelta.wrap(0), ZERO_BYTES);
    }

    function test_unimplementedCallbacksRevert() public {
        vm.prank(address(manager));
        vm.expectRevert(BaseHook.HookNotImplemented.selector);
        hook.beforeInitialize(address(this), hooked, SQRT_PRICE_1_1);
    }

    // ---------- 1B.3 beforeSwap is read-only ----------

    function testFuzz_beforeSwapAlwaysReturnsZero(bool zeroForOne, int256 amount, bool registeredPool) public {
        SwapParams memory sp = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: amount,
            sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
        });
        PoolKey memory k = registeredPool ? hooked : plain;
        vm.prank(address(manager));
        (bytes4 sel, BeforeSwapDelta d, uint24 feeOverride) = hook.beforeSwap(address(this), k, sp, ZERO_BYTES);
        assertEq(sel, IHooks.beforeSwap.selector);
        assertEq(BeforeSwapDelta.unwrap(d), BeforeSwapDelta.unwrap(BeforeSwapDeltaLibrary.ZERO_DELTA));
        assertEq(feeOverride, 0);
    }

    function test_beforeSwapGas() public {
        SwapParams memory sp = SwapParams({zeroForOne: true, amountSpecified: -1, sqrtPriceLimitX96: MIN_PRICE_LIMIT});
        vm.prank(address(manager));
        uint256 g = gasleft();
        hook.beforeSwap(address(this), hooked, sp, ZERO_BYTES);
        uint256 used = g - gasleft();
        emit log_named_uint("beforeSwap gas", used);
        assertLt(used, 50_000, "beforeSwap over the 50k ceiling");
    }

    // ---------- 1B.4 / 1B.5 fees match the PoolManager ----------

    function test_swapGrowthMatchesPoolExactly() public {
        (uint256 g0Before,) = manager.getFeeGrowthGlobals(hookedId);
        (uint256 f0Before, uint256 f1Before, uint256 gr0Before, uint256 gr1Before) = _sums(hookedId, -100, 99);

        _swap(hooked, true, -1e18);

        (uint256 g0After,) = manager.getFeeGrowthGlobals(hookedId);
        (uint256 f0After, uint256 f1After, uint256 gr0After, uint256 gr1After) = _sums(hookedId, -100, 99);
        assertEq(gr0After - gr0Before, g0After - g0Before, "bucket growth != pool growth");

        // One range of constant liquidity: real LP fee = growth * L / 2^128.
        uint256 realFee = (g0After - g0Before) * BACKGROUND / Q128;
        assertApproxEqAbs(f0After - f0Before, realFee, 2, "bucket fee != real LP fee");
        // Only the input token is written.
        assertEq(f1After, f1Before);
        assertEq(gr1After, gr1Before);
    }

    /// @dev All four swap kinds: the input token's growth is conserved exactly and its fee matches
    ///      the real LP fee; the other token's totals do not move.
    function testFuzz_swapDirections(bool zeroForOne, bool exactIn, uint256 amount) public {
        amount = bound(amount, 1e9, 2e19);
        (uint256 g0b, uint256 g1b) = manager.getFeeGrowthGlobals(hookedId);
        (uint256 f0b, uint256 f1b, uint256 gr0b, uint256 gr1b) = _sums(hookedId, -100, 99);

        _swap(hooked, zeroForOne, exactIn ? -int256(amount) : int256(amount));

        (uint256 g0a, uint256 g1a) = manager.getFeeGrowthGlobals(hookedId);
        (uint256 f0a, uint256 f1a, uint256 gr0a, uint256 gr1a) = _sums(hookedId, -100, 99);
        if (zeroForOne) {
            assertEq(gr0a - gr0b, g0a - g0b, "token0 growth");
            assertApproxEqAbs(f0a - f0b, (g0a - g0b) * BACKGROUND / Q128, 2, "token0 fee");
            assertEq(f1a, f1b);
            assertEq(gr1a, gr1b);
        } else {
            assertEq(gr1a - gr1b, g1a - g1b, "token1 growth");
            assertApproxEqAbs(f1a - f1b, (g1a - g1b) * BACKGROUND / Q128, 2, "token1 fee");
            assertEq(f0a, f0b);
            assertEq(gr0a, gr0b);
        }
    }

    function test_swapCrossingInitializedTicks() public {
        _addLiquidity(hooked, -1200, 1200, 5e20); // extra liquidity with edges the swap will cross
        (uint256 g0b,) = manager.getFeeGrowthGlobals(hookedId);
        (,, uint256 gr0b,) = _sums(hookedId, -100, 99);

        (uint256 f0b,,,) = _sums(hookedId, -100, 99);
        BalanceDelta d = _swap(hooked, true, -3e20);
        assertLt(_tick(hookedId), -1200, "swap should cross tick -1200");

        (uint256 g0a,) = manager.getFeeGrowthGlobals(hookedId);
        (uint256 f0a,, uint256 gr0a,) = _sums(hookedId, -100, 99);
        assertEq(gr0a - gr0b, g0a - g0b, "growth must be conserved across crossings");
        // Recorded fee = input * 0.30% (no protocol fee in this pool).
        uint256 amountIn = uint256(-int256(d.amount0()));
        assertApproxEqAbs(f0a - f0b, amountIn * FEE / 1e6, 1, "fee estimate off");
    }

    function test_donationIsNotCountedAsSwapFee() public {
        donateRouter.donate(hooked, 1e18, 1e18, ZERO_BYTES);
        (uint256 g0AfterDonate,) = manager.getFeeGrowthGlobals(hookedId);
        (,, uint256 gr0b,) = _sums(hookedId, -100, 99);

        _swap(hooked, true, -1e18);

        (uint256 g0a,) = manager.getFeeGrowthGlobals(hookedId);
        (,, uint256 gr0a,) = _sums(hookedId, -100, 99);
        assertEq(gr0a - gr0b, g0a - g0AfterDonate, "donation leaked into the heatmap");
    }

    // ---------- 1B.6 several swaps in one unlock ----------

    function test_multipleSwapsInOneUnlockEqualSeparateSwaps() public {
        SwapParams[] memory swaps = new SwapParams[](3);
        swaps[0] = SwapParams({zeroForOne: true, amountSpecified: -2e18, sqrtPriceLimitX96: MIN_PRICE_LIMIT});
        swaps[1] = SwapParams({zeroForOne: false, amountSpecified: -5e18, sqrtPriceLimitX96: MAX_PRICE_LIMIT});
        swaps[2] = SwapParams({zeroForOne: true, amountSpecified: 1e18, sqrtPriceLimitX96: MIN_PRICE_LIMIT});

        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < 3; ++i) {
            swapRouter.swap(hooked, swaps[i], _settings(), ZERO_BYTES);
        }
        bytes memory separate = abi.encode(hook.bucketTotals(hookedId, -20, 19));
        vm.revertToState(snap);

        MultiSwapper multi = new MultiSwapper(manager);
        MockERC20(Currency.unwrap(currency0)).approve(address(multi), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(multi), type(uint256).max);
        multi.swapMany(hooked, swaps);
        bytes memory oneUnlock = abi.encode(hook.bucketTotals(hookedId, -20, 19));

        assertEq(keccak256(oneUnlock), keccak256(separate));
    }

    // ---------- TWAP ----------

    function test_twapWritesOncePerTimestamp() public {
        _swap(hooked, true, -1e15);
        _swap(hooked, false, -1e15);
        assertEq(hook.twapSize(hookedId), 1, "same block as initialize: no new slot");
        vm.warp(vm.getBlockTimestamp() + 12);
        _swap(hooked, true, -1e15);
        assertEq(hook.twapSize(hookedId), 1, "12 s later: under the 60 s checkpoint interval");
        vm.warp(vm.getBlockTimestamp() + 60);
        _swap(hooked, true, -1e15);
        _swap(hooked, true, -1e15);
        assertEq(hook.twapSize(hookedId), 2);
    }

    function test_twapRevertsUntilWindowOfHistory() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                Twap.TwapWindowTooLong.selector, uint32(vm.getBlockTimestamp()), uint32(vm.getBlockTimestamp() - 1800)
            )
        );
        hook.twapTick(hookedId);
        vm.warp(vm.getBlockTimestamp() + 1800);
        assertEq(hook.twapTick(hookedId), 0);
    }

    function test_twapFollowsPriceAndResistsOneBlockSpike() public {
        vm.warp(vm.getBlockTimestamp() + 3600);
        _swap(hooked, true, -2e20); // move the price down
        int24 moved = _tick(hookedId);
        vm.warp(vm.getBlockTimestamp() + 3600);
        assertApproxEqAbs(int256(hook.twapTick(hookedId)), int256(moved), 1);

        // A spike inside one block does not move the TWAP at all.
        _swap(hooked, false, -4e20);
        assertApproxEqAbs(int256(hook.twapTick(hookedId)), int256(moved), 1);
    }

    function test_twapUnknownPoolReverts() public {
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.PoolNotRegistered.selector, plainId));
        hook.twapTick(plainId);
    }

    // ---------- coarse swaps and bounds ----------

    function test_hugeSwapIsCoarseButConserved() public {
        _addLiquidity(hooked, -887_220, 887_220, 1e15); // thin full-range liquidity
        (uint256 g0b,) = manager.getFeeGrowthGlobals(hookedId);
        vm.recordLogs();
        _swap(hooked, true, -1e24); // walks far past the background range
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 g0a,) = manager.getFeeGrowthGlobals(hookedId);

        bool found;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] == MaltaHook.BucketsUpdated.selector) {
                bytes memory data = logs[i].data;
                (int24 first, int24 last,,, bool coarse) = abi.decode(data, (int24, int24, bool, uint256, bool));
                assertTrue(coarse, "expected coarse");
                // Sum over the touched buckets (32 at most) equals the pool's growth.
                (,, uint256 grA,) = _sums(hookedId, first, last);
                // Warmed buckets started at 1; subtract their start values.
                uint256 warmed;
                for (int24 b = first; b <= last; ++b) {
                    if (b >= -8 && b <= 8) ++warmed;
                }
                assertEq(grA - warmed, g0a - g0b, "coarse swap lost growth");
                found = true;
            }
        }
        assertTrue(found);
    }

    // ---------- swaps are never blocked or changed by the hook ----------

    /// @dev For any sequence of swaps the plain pool accepts, the hooked pool accepts the same swaps
    ///      and returns the same deltas. The hook observes; it never changes pricing.
    function testFuzz_hookNeverBlocksOrChangesSwaps(uint256 seed) public {
        for (uint256 i = 0; i < 6; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            bool zeroForOne = seed & 1 == 1;
            bool exactIn = seed & 2 == 2;
            uint256 amount = bound(seed >> 8, 1, 5e21);
            int256 spec = exactIn ? -int256(amount) : int256(amount);
            SwapParams memory sp = SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: spec,
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
            });
            try swapRouter.swap(plain, sp, _settings(), ZERO_BYTES) returns (BalanceDelta plainDelta) {
                BalanceDelta hookedDelta = swapRouter.swap(hooked, sp, _settings(), ZERO_BYTES);
                assertEq(BalanceDelta.unwrap(hookedDelta), BalanceDelta.unwrap(plainDelta), "hook changed a swap");
            } catch {
                // The plain pool refused too; nothing to compare.
            }
            vm.warp(vm.getBlockTimestamp() + (seed >> 200) % 600);
        }
        (uint160 p1,,,) = manager.getSlot0(plainId);
        (uint160 p2,,,) = manager.getSlot0(hookedId);
        assertEq(p1, p2);
    }

    // ---------- gas ----------

    function test_swapGasOverhead() public {
        vm.warp(vm.getBlockTimestamp() + 12);
        _swap(hooked, true, -1e15); // warm the TWAP state slot and this block's observation
        _swap(plain, true, -1e15);
        vm.warp(vm.getBlockTimestamp() + 12);

        uint256 g = gasleft();
        _swap(plain, true, -1e15);
        uint256 plainGas = g - gasleft();
        g = gasleft();
        _swap(hooked, true, -1e15);
        uint256 hookedGas = g - gasleft();
        emit log_named_uint("plain swap", plainGas);
        emit log_named_uint("hooked swap", hookedGas);
        emit log_named_uint("hook overhead (new block, warm bucket)", hookedGas - plainGas);
        assertLt(hookedGas - plainGas, 60_000, "hook overhead too high");
    }

    function test_worstCaseColdSwapGas() public {
        _addLiquidity(hooked, -887_220, 887_220, 1e15);
        _addLiquidity(plain, -887_220, 887_220, 1e15);
        uint256 g = gasleft();
        _swap(plain, true, -1e24);
        uint256 plainGas = g - gasleft();
        g = gasleft();
        _swap(hooked, true, -1e24);
        uint256 hookedGas = g - gasleft();
        emit log_named_uint("worst case: hook overhead, 32 buckets, mostly cold", hookedGas - plainGas);
        assertLt(hookedGas - plainGas, 1_500_000);
    }

    // ---------- views ----------

    function test_bucketTotalsBounds() public {
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.InvalidRange.selector, int24(5), int24(4)));
        hook.bucketTotals(hookedId, 5, 4);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.RangeTooWide.selector, uint256(201), uint256(200)));
        hook.bucketTotals(hookedId, -100, 100);
        assertEq(hook.bucketTotals(hookedId, -100, 99).length, 200);
    }

    // ---------- helpers ----------

    function _settings() internal pure returns (PoolSwapTest.TestSettings memory) {
        return PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
    }

    function _newPair() internal returns (Currency c0, Currency c1) {
        MockERC20 a = new MockERC20("A", "A", 18);
        MockERC20 b = new MockERC20("B", "B", 18);
        (c0, c1) = address(a) < address(b)
            ? (Currency.wrap(address(a)), Currency.wrap(address(b)))
            : (Currency.wrap(address(b)), Currency.wrap(address(a)));
    }

    function _sqrtAt(int24 tick) internal pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(tick);
    }
}
