// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaRouter} from "../../src/MaltaRouter.sol";
import {MaltaVault} from "../../src/MaltaVault.sol";
import {RuleBox} from "../../src/libraries/RuleBox.sol";
import {ForkBase} from "./ForkBase.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Plan phase 3 on the mainnet fork: Migrate between two real-priced Malta pools and
///         switching vaults with MaltaRouter. Design: docs/design/contracts.md (Move kinds, MaltaRouter).
contract MigrateRouterForkTest is ForkBase {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 internal constant SHARES = 1e15;

    PoolKey internal poolA; // 0.05%, spacing 10
    PoolKey internal poolB; // 0.30%, spacing 60
    PoolId internal idA;
    PoolId internal idB;
    MaltaVault internal vault;
    MaltaRouter internal router;

    address internal mgr = makeAddr("manager");
    address internal alice = makeAddr("alice");
    int24 internal t;

    function setUp() public override {
        super.setUp();
        (poolA, idA) = _initAtRealPrice(IHooks(address(hook)));
        poolB = PoolKey(Currency.wrap(USDC), Currency.wrap(WETH), 3000, 60, IHooks(address(hook)));
        idB = poolB.toId();
        (uint160 realSqrt,,,) = MANAGER.getSlot0(REAL_ETH_USDC);
        MANAGER.initialize(poolB, _invert(realSqrt));
        _seedLikeReal(poolA, 3000, 100);
        _seedLikeReal(poolB, 3000, 600);
        vm.warp(vm.getBlockTimestamp() + hook.TWAP_WINDOW());

        t = _floor(_tick(idA), 60);
        vault = _vault(_pools2(), t - 960, t + 960);
        router = new MaltaRouter();
        deal(USDC, alice, 1e13);
        deal(WETH, alice, 1e22);
        _approveAll(alice, address(vault));
    }

    // ---------- Migrate ----------

    function test_fork_migrateMovesLiquidityToOtherPool() public {
        _deposit(alice, vault, SHARES);
        (uint256 navBefore,) = vault.navAndHold();

        vm.prank(mgr);
        vault.propose(_migrate(1, t - 1200, t + 1200));

        (uint8 p, int24 lo, int24 up, uint128 L) = vault.position();
        assertEq(p, 1);
        assertEq(lo, t - 1200);
        assertEq(up, t + 1200);
        assertGt(L, 0);
        (uint128 oldL,,) = MANAGER.getPositionInfo(idA, address(vault), t - 960, t + 960, vault.salt());
        assertEq(oldL, 0, "old pool position must be empty");
        (uint128 newL,,) = MANAGER.getPositionInfo(idB, address(vault), lo, up, vault.salt());
        assertEq(newL, L);

        (uint256 navAfter,) = vault.navAndHold();
        emit log_named_uint("NAV before migrate", navBefore);
        emit log_named_uint("NAV after migrate", navAfter);
        assertApproxEqRel(navAfter, navBefore, 5e15, "migrate must not lose more than 0.5%");
        assertEq(uint8(vault.state()), uint8(RuleBox.State.Cooling));
    }

    function test_fork_migrateRefusals() public {
        _deposit(alice, vault, SHARES);
        assertEq(uint8(vault.preview(_migrate(0, t - 1200, t + 1200))), uint8(RuleBox.Reason.PoolNotAllowed));
        assertEq(uint8(vault.preview(_migrate(2, t - 1200, t + 1200))), uint8(RuleBox.Reason.PoolNotAllowed));
        // Pool B has spacing 60: a range aligned to 10 only is refused.
        assertEq(uint8(vault.preview(_migrate(1, t - 1210, t + 1200))), uint8(RuleBox.Reason.NotAligned));
        vm.prank(mgr);
        vm.expectRevert(abi.encodeWithSelector(MaltaVault.Refused.selector, RuleBox.Reason.PoolNotAllowed));
        vault.propose(_migrate(0, t - 1200, t + 1200));
    }

    function test_fork_migratedVaultEarnsOnRealFlowAndWithdraws() public {
        _deposit(alice, vault, SHARES);
        vm.prank(mgr);
        vault.propose(_migrate(1, t - 1200, t + 1200));
        for (uint256 i = 0; i < realSwaps.length; ++i) {
            _replayAmount(poolB, realSwaps[i]);
            vm.warp(vm.getBlockTimestamp() + 12);
        }
        (uint256 u0, uint256 w0) = _bal(alice);
        uint256 all = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(all, 0, 0, vm.getBlockTimestamp());
        (uint256 u1, uint256 w1) = _bal(alice);
        (uint256 f0, uint256 f1) = vault.feesCollected();
        emit log_named_uint("fees USDC in pool B", f0);
        emit log_named_uint("fees WETH in pool B", f1);
        assertGt(f0 + f1, 0);
        assertGt(u1 + w1, u0 + w0);
    }

    function test_fork_constructorRejectsMixedPairs() public {
        PoolKey[] memory keys = _pools2();
        keys[1].currency1 = Currency.wrap(address(0xdead));
        vm.expectRevert(MaltaVault.BadPools.selector);
        new MaltaVault("x", "x", MANAGER, hook, keys, RuleBox.balanced(true), mgr, address(0), t - 960, t + 960);
    }

    // ---------- Router ----------

    function test_fork_routerSwitchesVaults() public {
        MaltaVault other = _vault(_pools2(), t - 1800, t + 1800);
        _approveAll(alice, address(other));
        _deposit(alice, other, SHARES); // other already has a depositor
        _deposit(alice, vault, SHARES);
        uint256 sharesA = vault.balanceOf(alice);
        uint256 otherBefore = other.balanceOf(alice);
        (uint256 navA,) = vault.navAndHold();
        (uint256 navB0,) = other.navAndHold();

        vm.startPrank(alice);
        IERC20(address(vault)).approve(address(router), sharesA);
        uint256 out = router.switchVault(vault, other, sharesA, 1, vm.getBlockTimestamp());
        vm.stopPrank();

        assertEq(vault.balanceOf(alice), 0);
        assertEq(other.balanceOf(alice), otherBefore + out);
        _assertRouterEmpty(other);
        (uint256 navB1,) = other.navAndHold();
        // Value moved into B ~= alice's share of A (minus leftovers refunded).
        uint256 moved = navB1 - navB0;
        uint256 aliceA = navA * sharesA / (sharesA + vault.DEAD_SHARES());
        emit log_named_uint("value left A", aliceA);
        emit log_named_uint("value into B", moved);
        assertLe(moved, aliceA + 1e6);
        assertGe(moved, aliceA * 90 / 100, "most value should move; the rest is refunded");
    }

    function test_fork_routerIntoEmptyVault() public {
        MaltaVault empty = _vault(_pools2(), t - 960, t + 960);
        _deposit(alice, vault, SHARES);
        uint256 sharesA = vault.balanceOf(alice);
        vm.startPrank(alice);
        IERC20(address(vault)).approve(address(router), sharesA);
        uint256 out = router.switchVault(vault, empty, sharesA, 1, vm.getBlockTimestamp());
        vm.stopPrank();
        assertGt(out, 0);
        assertEq(empty.balanceOf(alice), out);
        assertEq(empty.balanceOf(empty.DEAD()), empty.DEAD_SHARES());
        _assertRouterEmpty(empty);
    }

    function test_fork_routerChecks() public {
        _deposit(alice, vault, SHARES);
        MaltaVault other = _vault(_pools2(), t - 960, t + 960);
        uint256 s = vault.balanceOf(alice);
        vm.startPrank(alice);
        IERC20(address(vault)).approve(address(router), s);
        vm.expectRevert(MaltaRouter.SameVault.selector);
        router.switchVault(vault, vault, s, 0, vm.getBlockTimestamp());
        vm.expectRevert(MaltaRouter.Expired.selector);
        router.switchVault(vault, other, s, 0, vm.getBlockTimestamp() - 1);
        vm.expectRevert(); // TooFewShares
        router.switchVault(vault, other, s, type(uint256).max, vm.getBlockTimestamp());
        vm.stopPrank();
        // Someone else cannot move alice's shares.
        vm.prank(makeAddr("eve"));
        vm.expectRevert();
        router.switchVault(vault, other, s, 0, vm.getBlockTimestamp());
    }

    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_fork_previewSharesNeverOverAsks(uint96 shares, uint64 amount) public {
        _deposit(alice, vault, SHARES);
        (uint256 t0, uint256 t1) = vault.totalAmounts();
        uint256 frac = bound(amount, 1, 1e18);
        uint256 a0 = t0 * frac / 1e18 + 1;
        uint256 a1 = t1 * frac / 1e18 + 1;
        shares;
        uint256 s = vault.previewShares(a0, a1);
        vm.assume(s > 0);
        vm.prank(alice);
        (uint256 in0, uint256 in1) = vault.deposit(s, a0, a1, vm.getBlockTimestamp()); // must not revert
        assertLe(in0, a0);
        assertLe(in1, a1);
    }

    // ---------- helpers ----------

    function _pools2() internal view returns (PoolKey[] memory keys) {
        keys = new PoolKey[](2);
        keys[0] = poolA;
        keys[1] = poolB;
    }

    function _vault(PoolKey[] memory keys, int24 lo, int24 up) internal returns (MaltaVault) {
        return new MaltaVault("Malta", "mM", MANAGER, hook, keys, RuleBox.balanced(true), mgr, address(0), lo, up);
    }

    function _migrate(uint256 target, int24 lo, int24 up) internal pure returns (RuleBox.Move memory m) {
        m.kind = RuleBox.Kind.Migrate;
        m.targetPool = target;
        m.tickLower = lo;
        m.tickUpper = up;
    }

    function _deposit(address who, MaltaVault v, uint256 shares) internal {
        vm.prank(who);
        v.deposit(shares, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
    }

    function _approveAll(address who, address spender) internal {
        vm.startPrank(who);
        IERC20(USDC).approve(spender, type(uint256).max);
        IERC20(WETH).approve(spender, type(uint256).max);
        vm.stopPrank();
    }

    function _bal(address who) internal view returns (uint256, uint256) {
        return (IERC20(USDC).balanceOf(who), IERC20(WETH).balanceOf(who));
    }

    function _assertRouterEmpty(MaltaVault to) internal view {
        assertEq(IERC20(USDC).balanceOf(address(router)), 0);
        assertEq(IERC20(WETH).balanceOf(address(router)), 0);
        assertEq(IERC20(address(vault)).balanceOf(address(router)), 0);
        assertEq(IERC20(address(to)).balanceOf(address(router)), 0);
    }
}
