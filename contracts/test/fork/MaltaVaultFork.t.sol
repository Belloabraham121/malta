// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaVault} from "../../src/MaltaVault.sol";
import {RuleBox} from "../../src/libraries/RuleBox.sol";
import {VaultForkBase} from "./VaultForkBase.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

library TickMathLite {
    function sqrtAt(int24 tick) internal pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(tick);
    }
}

/// @notice Plan 2B on the mainnet fork with real USDC/WETH and real swaps.
///         Design: docs/design/contracts.md (MaltaVault, RuleBox, vault state machine).
contract MaltaVaultForkTest is VaultForkBase {
    uint256 internal constant SHARES = 1e15; // ~ $40k of liquidity in a +-10% range here

    // ---------- 2B.1 roles ----------

    function test_fork_constructorRejectsBadConfig() public {
        PoolKey[] memory none = new PoolKey[](0);
        vm.expectRevert(MaltaVault.BadPools.selector);
        new MaltaVault("x", "x", MANAGER, hook, none, RuleBox.balanced(true), mgr, address(0), startLower, startUpper);

        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = _key(IHooks(address(0))); // not a Malta pool
        vm.expectRevert(MaltaVault.BadPools.selector);
        new MaltaVault("x", "x", MANAGER, hook, keys, RuleBox.balanced(true), mgr, address(0), startLower, startUpper);

        keys[0] = pool;
        vm.expectRevert(MaltaVault.BadInitialRange.selector);
        new MaltaVault(
            "x", "x", MANAGER, hook, keys, RuleBox.balanced(true), mgr, address(0), startLower + 1, startUpper
        );

        vm.expectRevert(MaltaVault.BadInitialRange.selector); // 20 ticks wide < balanced minWidth 200
        new MaltaVault(
            "x", "x", MANAGER, hook, keys, RuleBox.balanced(true), mgr, address(0), startLower, startLower + 20
        );
    }

    function test_fork_onlyManagerOrAgentProposes() public {
        _deposit(alice, SHARES);
        vm.prank(alice);
        vm.expectRevert(MaltaVault.NotManagerOrAgent.selector);
        vault.propose(_move(RuleBox.Kind.Hold));

        vm.prank(mgr);
        vault.setAgent(agentKey);
        vm.prank(agentKey);
        vault.propose(_move(RuleBox.Kind.Hold));
    }

    function test_fork_agentCannotManage() public {
        vm.prank(mgr);
        vault.setAgent(agentKey);
        vm.startPrank(agentKey);
        vm.expectRevert(MaltaVault.NotManager.selector);
        vault.setAgent(agentKey);
        vm.expectRevert(MaltaVault.NotManager.selector);
        vault.tightenRules(RuleBox.safe(true));
        vm.expectRevert(MaltaVault.NotRetirer.selector);
        vault.retire();
        vm.stopPrank();
    }

    // ---------- 2B.2 / 2B.3 deposit ----------

    function test_fork_firstDepositLocksDeadShares() public {
        (uint256 a0, uint256 a1) = _deposit(alice, SHARES);
        assertGt(a0, 0, "USDC in");
        assertGt(a1, 0, "WETH in");
        assertEq(vault.balanceOf(alice), SHARES - vault.DEAD_SHARES());
        assertEq(vault.balanceOf(vault.DEAD()), vault.DEAD_SHARES());
        (,,, uint128 L) = vault.position();
        assertEq(L, SHARES);
        emit log_named_uint("first deposit USDC (6 dp)", a0);
        emit log_named_uint("first deposit WETH (18 dp)", a1);
    }

    function test_fork_firstDepositTooSmallReverts() public {
        vm.prank(alice);
        vm.expectRevert(MaltaVault.ZeroShares.selector);
        vault.deposit(1000, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
    }

    function test_fork_depositMaxAndDeadline() public {
        vm.prank(alice);
        vm.expectRevert(); // TooMuchIn: max 0 for both tokens
        vault.deposit(SHARES, 0, 0, vm.getBlockTimestamp());
        vm.prank(alice);
        vm.expectRevert(MaltaVault.Expired.selector);
        vault.deposit(SHARES, type(uint256).max, type(uint256).max, vm.getBlockTimestamp() - 1);
    }

    /// @dev First-depositor attack: attacker mints the minimum, donates a lot to the vault, hoping
    ///      the next depositor's shares round to almost nothing. Shares here are minted exactly and
    ///      priced pro rata, so the victim pays for what they get and the attacker loses the donation.
    function test_fork_firstDepositorInflationFails() public {
        (uint256 bobStart,) = _bal(bob);
        _deposit(bob, 1001); // 1 share for bob, 1000 dead
        vm.prank(bob);
        IERC20(USDC).transfer(address(vault), 1e11); // donate 100k USDC

        // A victim asking for many shares is protected by max amounts: the deposit reverts.
        vm.prank(alice);
        vm.expectRevert(); // TooMuchIn
        vault.deposit(SHARES, 1e10, 1e19, vm.getBlockTimestamp());

        // A victim who pays the (now high) fair price gets exactly that value back.
        (uint256 in0, uint256 in1) = _deposit(alice, 100);
        (uint256 out0, uint256 out1) = _withdraw(alice, 100);
        assertLe(out0, in0, "alice must not gain USDC");
        assertLe(out1, in1, "alice must not gain WETH");
        assertApproxEqAbs(out0, in0, 2, "alice must not lose USDC");

        // The attacker owns 1/1001 of the donation and loses the rest to the dead shares.
        _withdraw(bob, 1);
        (uint256 bobEnd,) = _bal(bob);
        assertLt(bobEnd + 9e10, bobStart, "attacker loses ~99.9% of the donation");
    }

    function test_fork_depositRefusedWhileSpotFarFromTwap() public {
        _deposit(alice, SHARES);
        _swap(true, 5e11); // push price with 500k USDC in one block
        vm.prank(bob);
        vm.expectRevert(); // DepositPriceOff
        vault.deposit(SHARES, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
    }

    /// @dev Pro-rata deposits and withdrawals return what was put in (minus rounding) while no
    ///      price moves happen.
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_fork_depositWithdrawRoundTrip(uint96 sharesRaw) public {
        _deposit(alice, SHARES);
        uint256 shares = bound(sharesRaw, 1e6, 1e16);
        (uint256 in0, uint256 in1) = _deposit(bob, shares);
        (uint256 out0, uint256 out1) = _withdraw(bob, shares);
        assertLe(out0, in0);
        assertLe(out1, in1);
        assertApproxEqAbs(out0, in0, 3);
        assertApproxEqAbs(out1, in1, 3);
    }

    // ---------- 2B.4 withdraw is always open ----------

    function test_fork_withdrawWorksInEveryState() public {
        _deposit(alice, SHARES);
        uint256 part = (SHARES - 1000) / 5;

        _withdraw(alice, part); // Active
        vm.prank(mgr);
        vault.propose(_shift(startLower - 500, startUpper - 500));
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Cooling));
        _withdraw(alice, part); // Cooling

        vm.prank(mgr);
        vault.propose(_move(RuleBox.Kind.Exit));
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Idle));
        _withdraw(alice, part); // Idle

        vm.prank(mgr);
        vault.retire();
        _withdraw(alice, vault.balanceOf(alice)); // Retired
        assertEq(vault.balanceOf(alice), 0);
    }

    function test_fork_withdrawMinAndDeadline() public {
        _deposit(alice, SHARES);
        vm.startPrank(alice);
        vm.expectRevert(); // TooLittleOut
        vault.withdraw(1e9, type(uint256).max, 0, vm.getBlockTimestamp());
        vm.expectRevert(MaltaVault.Expired.selector);
        vault.withdraw(1e9, 0, 0, vm.getBlockTimestamp() - 1);
        vm.expectRevert(MaltaVault.ZeroShares.selector);
        vault.withdraw(0, 0, 0, vm.getBlockTimestamp());
        vm.stopPrank();
    }

    function test_fork_withdrawMoreThanOwnedReverts() public {
        _deposit(alice, SHARES);
        vm.prank(bob);
        vm.expectRevert(); // ERC20InsufficientBalance
        vault.withdraw(1, 0, 0, vm.getBlockTimestamp());
    }

    // ---------- 2B.5 callback guard ----------

    function test_fork_unlockCallbackGuards() public {
        vm.expectRevert(MaltaVault.NotPoolManager.selector);
        vault.unlockCallback("");
        vm.prank(address(MANAGER));
        vm.expectRevert(MaltaVault.NotSelfUnlock.selector);
        vault.unlockCallback(abi.encode(uint8(0)));
    }

    // ---------- 2B.7 / 2B.8 moves, preview == propose ----------

    function test_fork_shiftMovesTheRange() public {
        _deposit(alice, SHARES);
        (uint256 navBefore,) = vault.navAndHold();
        vm.prank(mgr);
        vault.propose(_shift(startLower - 500, startUpper - 500));
        (, int24 lo, int24 up, uint128 L) = vault.position();
        assertEq(lo, startLower - 500);
        assertEq(up, startUpper - 500);
        assertGt(L, 0);
        (uint256 navAfter,) = vault.navAndHold();
        assertApproxEqRel(navAfter, navBefore, 1e15, "shift must not lose value (0.1%)");
        assertEq(vault.movesInWindow(), 1);
    }

    function test_fork_shiftWithRebalanceSwapIsPriceLimited() public {
        _deposit(alice, SHARES);
        // Move the range fully above the price: everything must be token0. Ask to sell all WETH.
        (uint256 usdcIdle, uint256 wethTotal) = vault.totalAmounts();
        usdcIdle;
        RuleBox.Move memory m = _shift(startUpper + 100, startUpper + 1100);
        m.zeroForOne = false; // sell WETH (token1) for USDC (token0)
        m.swapAmount = uint128(wethTotal);
        vm.prank(mgr);
        vault.propose(m);
        // The swap stops at TWAP + maxSlippageTicks, so spot is still close to TWAP.
        int24 spot = _tick(poolId);
        int24 twap = hook.twapTick(poolId);
        assertLe(spot - twap, int24(RuleBox.balanced(true).maxSlippageTicks) + 1);
    }

    function test_fork_resizeDownAndUp() public {
        _deposit(alice, SHARES);
        vm.prank(mgr);
        vault.propose(_resize(-5000));
        (,,, uint128 half) = vault.position();
        assertApproxEqAbs(half, SHARES / 2, 1);

        vm.warp(vm.getBlockTimestamp() + 12 hours);
        vm.prank(mgr);
        vault.propose(_resize(10_000)); // grow back from idle tokens
        (,,, uint128 back) = vault.position();
        assertGt(back, half);
        assertApproxEqRel(back, SHARES, 1e15);
    }

    function test_fork_exitGoesIdleInSafeToken() public {
        _deposit(alice, SHARES);
        vm.prank(mgr);
        vault.propose(_move(RuleBox.Kind.Exit));
        (,,, uint128 L) = vault.position();
        assertEq(L, 0);
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Idle));
        (uint256 u, uint256 w) = _bal(address(vault));
        assertGt(u, 0);
        // WETH left only if the swap hit its price limit; the vault should hold mostly USDC.
        emit log_named_uint("idle USDC", u);
        emit log_named_uint("idle WETH", w);
    }

    function test_fork_previewMatchesProposeForEveryRefusal() public {
        _deposit(alice, SHARES);
        RuleBox.Move[6] memory moves = [
            _shift(startLower + 1, startUpper), // NotAligned
            _shift(startLower, startLower + 10), // WidthTooSmall
            _shift(startLower - 10_000, startUpper + 10_000), // WidthTooLarge
            _shift(startUpper, startLower), // BadParams
            _resize(0), // BadParams
            _move(RuleBox.Kind.Migrate) // PoolNotAllowed (single pool)
        ];
        for (uint256 i = 0; i < moves.length; ++i) {
            RuleBox.Reason expected = vault.preview(moves[i]);
            assertTrue(expected != RuleBox.Reason.Ok, "should be refused");
            vm.prank(mgr);
            vm.expectRevert(abi.encodeWithSelector(MaltaVault.Refused.selector, expected));
            vault.propose(moves[i]);
        }
    }

    // ---------- RuleBox on chain: cooldown, cap, deviation ----------

    function test_fork_cooldownAndDailyCap() public {
        _deposit(alice, SHARES);
        vm.startPrank(mgr);
        vault.propose(_shift(startLower - 100, startUpper - 100));
        assertEq(uint8(vault.preview(_shift(startLower, startUpper))), uint8(RuleBox.Reason.Cooldown));

        vm.warp(vm.getBlockTimestamp() + 12 hours);
        vault.propose(_shift(startLower, startUpper)); // 2nd move today (balanced: max 2)
        vm.warp(vm.getBlockTimestamp() + 12 hours - 1);
        // Cooldown passed? No: exactly 12 h needed. Then the 24 h window resets.
        assertEq(uint8(vault.preview(_shift(startLower - 100, startUpper - 100))), uint8(RuleBox.Reason.Cooldown));
        vm.warp(vm.getBlockTimestamp() + 1);
        assertEq(uint8(vault.preview(_shift(startLower - 100, startUpper - 100))), uint8(RuleBox.Reason.Ok));
        vm.stopPrank();
    }

    function test_fork_dailyCapBlocksThirdMove() public {
        vault = _newVault(_rulesWith(1 hours, 2));
        _fundUser(alice);
        _deposit(alice, SHARES);
        vm.startPrank(mgr);
        vault.propose(_shift(startLower - 100, startUpper - 100));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vault.propose(_shift(startLower, startUpper));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(MaltaVault.Refused.selector, RuleBox.Reason.TooManyMoves));
        vault.propose(_shift(startLower - 100, startUpper - 100));
        vm.stopPrank();
    }

    function test_fork_rangeMovesRefusedWhilePricePushed() public {
        _deposit(alice, SHARES);
        _swap(true, 5e11);
        assertEq(uint8(vault.preview(_shift(startLower - 100, startUpper - 100))), uint8(RuleBox.Reason.TwapDeviation));
        // Exit is still allowed: leaving is never blocked.
        assertEq(uint8(vault.preview(_move(RuleBox.Kind.Exit))), uint8(RuleBox.Reason.Ok));
        vm.prank(mgr);
        vault.propose(_move(RuleBox.Kind.Exit));
    }

    function test_fork_tightenOnly() public {
        RuleBox.Rules memory r = RuleBox.balanced(true);
        r.cooldown = 1 hours; // looser
        vm.prank(mgr);
        vm.expectRevert(RuleBox.RulesLoosened.selector);
        vault.tightenRules(r);

        // The "safe" preset allows wider ranges than "balanced", so it is not a tightening.
        vm.prank(mgr);
        vm.expectRevert(RuleBox.RulesLoosened.selector);
        vault.tightenRules(RuleBox.safe(true));

        RuleBox.Rules memory stricter = RuleBox.balanced(true);
        stricter.cooldown = 24 hours;
        stricter.maxMovesPerDay = 1;
        stricter.maxLossVsHoldBps = 300;
        vm.prank(mgr);
        vault.tightenRules(stricter);
        assertEq(vault.getRules().cooldown, 24 hours);

        vm.prank(mgr);
        vm.expectRevert(RuleBox.RulesLoosened.selector);
        vault.tightenRules(RuleBox.balanced(true));
    }

    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_fork_anyLooserFieldReverts(uint8 field) public {
        RuleBox.Rules memory r = RuleBox.balanced(true);
        field = uint8(bound(field, 0, 7));
        if (field == 0) r.cooldown -= 1;
        if (field == 1) r.maxMovesPerDay += 1;
        if (field == 2) r.minWidth -= 1;
        if (field == 3) r.maxWidth += 1;
        if (field == 4) r.maxSlippageTicks += 1;
        if (field == 5) r.maxTwapDeviation += 1;
        if (field == 6) r.maxLossVsHoldBps += 1;
        if (field == 7) r.safeIsToken0 = false;
        vm.prank(mgr);
        vm.expectRevert(RuleBox.RulesLoosened.selector);
        vault.tightenRules(r);
    }

    // ---------- 2B.9 / 2B.10 stopLoss with TWAP NAV vs hold ----------

    function test_fork_stopLossNotReached() public {
        _deposit(alice, SHARES);
        vm.prank(keeper);
        vm.expectRevert();
        vault.stopLoss();
    }

    /// @dev Sustained ETH crash of ~22% (our pool is WETH per USDC, so the tick rises), held for two
    ///      TWAP windows, still inside the seeded liquidity so the exit can sell. The range
    ///      [t-1000, t+1000] ends fully in WETH: loss vs hold > 5%.
    function test_fork_stopLossAfterSustainedCrash() public {
        _deposit(alice, SHARES);
        _pushToTick(_tick(poolId) + 2500);
        vm.warp(vm.getBlockTimestamp() + 2 * hook.TWAP_WINDOW());
        (uint256 nav, uint256 holdValue) = vault.navAndHold();
        emit log_named_uint("NAV (WETH units)", nav);
        emit log_named_uint("hold (WETH units)", holdValue);
        assertLt(nav * 10_000, holdValue * 9500, "scenario should breach the 5% loss rule");

        vm.prank(keeper);
        vault.stopLoss();
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Idle));
        (uint256 tipUsdc,) = _bal(keeper);
        assertGt(tipUsdc, 0, "keeper tip");
        // Depositors can still leave with everything that is left.
        _withdraw(alice, vault.balanceOf(alice));
    }

    /// @dev Regression: at extreme prices the exit swap limit was MAX_SQRT_PRICE itself, which v4
    ///      rejects, so the exit reverted. The limit now stays one tick inside the bounds.
    function test_fork_exitWorksAtExtremePrice() public {
        _deposit(alice, SHARES);
        _swap(false, 2e21); // walks past all liquidity to the top of the tick range
        vm.warp(vm.getBlockTimestamp() + 2 * hook.TWAP_WINDOW());
        vm.prank(mgr);
        vault.propose(_move(RuleBox.Kind.Exit));
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Idle));
    }

    function test_fork_oneBlockSpikeCannotTriggerStopLoss() public {
        _deposit(alice, SHARES);
        _swap(false, 5e21); // huge spike in this block only
        vm.expectRevert(); // TWAP has not moved
        vault.stopLoss();
    }

    // ---------- 2B.11 fees on real flow ----------

    function test_fork_vaultEarnsFeesOnRealFlow() public {
        _deposit(alice, SHARES);
        _realFlow(175);
        (uint256 u0, uint256 w0) = vault.totalAmounts(); // includes uncollected fees
        _withdraw(alice, 1); // any withdraw collects the position's fees first
        (uint256 f0, uint256 f1) = vault.feesCollected();
        assertGt(u0 + w0, 0);
        emit log_named_uint("fees USDC (6 dp) from 175 real swaps", f0);
        emit log_named_uint("fees WETH (18 dp) from 175 real swaps", f1);
        assertGt(f0 + f1, 0);
    }

    function test_fork_navTracksHoldOnRealPricePath() public {
        _deposit(alice, SHARES);
        _realPricePath(175);
        vm.warp(vm.getBlockTimestamp() + hook.TWAP_WINDOW());
        (uint256 nav, uint256 holdValue) = vault.navAndHold();
        emit log_named_uint("NAV after real window", nav);
        emit log_named_uint("hold after real window", holdValue);
        // Real ETH moved ~0.13% in the window: NAV must stay within 1% of hold.
        assertApproxEqRel(nav, holdValue, 1e16);
    }

    // ---------- 2B.12 state machine ----------

    function test_fork_stateMachineRefusals() public {
        _deposit(alice, SHARES);
        vm.startPrank(mgr);
        vault.propose(_move(RuleBox.Kind.Exit)); // -> Idle
        vm.expectRevert(abi.encodeWithSelector(MaltaVault.Refused.selector, RuleBox.Reason.BadState));
        vault.propose(_move(RuleBox.Kind.Exit)); // Idle cannot Exit
        vm.expectRevert(abi.encodeWithSelector(MaltaVault.Refused.selector, RuleBox.Reason.BadState));
        vault.propose(_resize(5000)); // Idle cannot Resize
        vault.propose(_shift(startLower, startUpper)); // Idle -> Cooling
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Cooling));
        vault.retire();
        vm.expectRevert(abi.encodeWithSelector(MaltaVault.Refused.selector, RuleBox.Reason.BadState));
        vault.propose(_move(RuleBox.Kind.Hold));
        vm.expectRevert(
            abi.encodeWithSelector(MaltaVault.InvalidTransition.selector, RuleBox.State.Retired, RuleBox.State.Retired)
        );
        vault.retire();
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(MaltaVault.Retired.selector);
        vault.deposit(SHARES, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
    }

    function test_fork_coolingEndsAfterCooldown() public {
        _deposit(alice, SHARES);
        vm.prank(mgr);
        vault.propose(_shift(startLower - 100, startUpper - 100));
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        vm.prank(mgr);
        vault.propose(_move(RuleBox.Kind.Hold));
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Active));
    }

    // ---------- helpers ----------

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        RealSwap memory s = RealSwap({blockNumber: 0, zeroForOne: zeroForOne, amountIn: amountIn, sqrtPriceX96: 0});
        _replayAmount(pool, s);
    }

    function _pushToTick(int24 target) internal {
        RealSwap memory s =
            RealSwap({blockNumber: 0, zeroForOne: false, amountIn: 0, sqrtPriceX96: TickMathLite.sqrtAt(target)});
        _replayPrice(pool, s);
    }

    function _rulesWith(uint32 cooldown, uint8 maxMoves) internal pure returns (RuleBox.Rules memory r) {
        r = RuleBox.balanced(true);
        r.cooldown = cooldown;
        r.maxMovesPerDay = maxMoves;
    }
}
