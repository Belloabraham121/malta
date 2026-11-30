// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../../src/MaltaHook.sol";
import {MaltaRegistry} from "../../src/MaltaRegistry.sol";
import {MaltaVault} from "../../src/MaltaVault.sol";
import {RuleBox} from "../../src/libraries/RuleBox.sol";
import {ForkBase} from "./ForkBase.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Plan phase 4 on the mainnet fork: real USDC bonds, ghosts scored on real swaps,
///         qualification, vault creation, epoch pay and slash. Design: docs/design/contracts.md.
contract MaltaRegistryForkTest is ForkBase {
    uint256 internal constant MIN_BOND = 10_000e6; // 10k USDC
    uint256 internal constant SHARES = 1e15;

    MaltaRegistry internal reg;
    MaltaHook internal rhook; // hook wired to the real registry
    PoolKey internal pool;
    PoolId internal pid;
    int24 internal width;
    int24 internal t;

    address internal owner = makeAddr("owner");
    address internal mgr = makeAddr("manager");
    address internal alice = makeAddr("alice");
    address internal anyone = makeAddr("anyone");

    function setUp() public override {
        super.setUp();
        uint160 flags = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        address hookAddr = address(flags ^ (uint160(0x6666) << 144));
        reg = new MaltaRegistry(
            MANAGER,
            MaltaHook(hookAddr),
            IERC20(USDC),
            keccak256(type(MaltaVault).creationCode),
            MaltaRegistry.Limits({minBond: MIN_BOND, minShadowScore: 0, minShadowDays: 1 days, maxSlashBps: 5000}),
            owner
        );
        deployCodeTo("MaltaHook.sol:MaltaHook", abi.encode(MANAGER, reg), hookAddr);
        rhook = MaltaHook(hookAddr);

        (pool, pid) = _initAtRealPrice(IHooks(address(rhook)));
        (, width) = rhook.poolConfig(pid);
        _seedLikeReal(pool, 3000, width);
        vm.warp(vm.getBlockTimestamp() + rhook.TWAP_WINDOW());
        t = _floor(_tick(pid), width);

        deal(USDC, mgr, 1e12);
        deal(USDC, alice, 1e13);
        deal(WETH, alice, 1e22);
        vm.prank(mgr);
        IERC20(USDC).approve(address(reg), type(uint256).max);
    }

    // ---------- register, bond, isManager ----------

    function test_fork_registerAndBond() public {
        assertFalse(reg.isManager(mgr));
        vm.prank(mgr);
        reg.register("ipfs://manager");
        assertFalse(reg.isManager(mgr), "no bond yet");
        vm.prank(mgr);
        reg.bond(MIN_BOND);
        assertTrue(reg.isManager(mgr));
        (MaltaRegistry.ManagerState s, uint256 b,,) = reg.managerOf(mgr);
        assertEq(uint8(s), uint8(MaltaRegistry.ManagerState.Shadow));
        assertEq(b, MIN_BOND);

        vm.prank(mgr);
        vm.expectRevert(MaltaRegistry.AlreadyRegistered.selector);
        reg.register("again");
        vm.prank(anyone);
        vm.expectRevert(MaltaRegistry.NotRegistered.selector);
        reg.bond(1);
    }

    function test_fork_hookGhostNeedsBondedManager() public {
        vm.prank(mgr);
        reg.register("x");
        vm.prank(mgr);
        vm.expectRevert(abi.encodeWithSelector(MaltaHook.NotManager.selector, mgr));
        rhook.createGhost(pool, t - width, t + 2 * width, 1e15);
        vm.prank(mgr);
        reg.bond(MIN_BOND);
        vm.prank(mgr);
        rhook.createGhost(pool, t - width, t + 2 * width, 1e15);
    }

    // ---------- qualify on real flow ----------

    function test_fork_qualifyOnRealFlow() public {
        (uint256[] memory ids, MaltaHook.BucketTotals[][] memory starts) = _shadow(2);
        _realFlowThenReturn();
        vm.warp(vm.getBlockTimestamp() + 1 days);

        int256 s0 = rhook.ghostScore(ids[0], starts[0]).score;
        emit log_named_int("ghost 0 score (WAD)", s0);
        vm.prank(anyone);
        reg.qualify(mgr, ids, starts);
        (MaltaRegistry.ManagerState s,,,) = reg.managerOf(mgr);
        assertEq(uint8(s), uint8(MaltaRegistry.ManagerState.Qualified));
    }

    function test_fork_qualifyRefusals() public {
        (uint256[] memory ids, MaltaHook.BucketTotals[][] memory starts) = _shadow(1);
        vm.expectRevert(abi.encodeWithSelector(MaltaRegistry.GhostTooYoung.selector, ids[0]));
        reg.qualify(mgr, ids, starts);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                MaltaRegistry.InvalidManagerTransition.selector,
                MaltaRegistry.ManagerState.None,
                MaltaRegistry.ManagerState.Qualified
            )
        );
        reg.qualify(anyone, ids, starts);

        // A different Shadow manager cannot qualify with mgr's ghosts.
        deal(USDC, anyone, MIN_BOND);
        vm.startPrank(anyone);
        IERC20(USDC).approve(address(reg), MIN_BOND);
        reg.register("eve");
        reg.bond(MIN_BOND);
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(MaltaRegistry.NotGhostOwner.selector, ids[0]));
        reg.qualify(anyone, ids, starts);

        uint256[] memory none = new uint256[](0);
        MaltaHook.BucketTotals[][] memory noneT = new MaltaHook.BucketTotals[][](0);
        vm.expectRevert(MaltaRegistry.TooManyGhosts.selector);
        reg.qualify(mgr, none, noneT);
    }

    function test_fork_qualifyRejectsLosingGhosts() public {
        (uint256[] memory ids, MaltaHook.BucketTotals[][] memory starts) = _shadow(1);
        _pushToTick(t + 3000); // price runs far away: ghost loses vs hold
        vm.warp(vm.getBlockTimestamp() + 1 days);
        int256 s = rhook.ghostScore(ids[0], starts[0]).score;
        assertLt(s, 0);
        vm.expectRevert(abi.encodeWithSelector(MaltaRegistry.ScoreTooLow.selector, s, int256(0)));
        reg.qualify(mgr, ids, starts);
    }

    // ---------- open vault ----------

    function test_fork_openVaultChecks() public {
        (uint256[] memory ids, MaltaHook.BucketTotals[][] memory starts) = _shadow(1);
        vm.prank(mgr);
        vm.expectRevert(
            abi.encodeWithSelector(
                MaltaRegistry.InvalidManagerTransition.selector,
                MaltaRegistry.ManagerState.Shadow,
                MaltaRegistry.ManagerState.Active
            )
        );
        reg.openVault(type(MaltaVault).creationCode, _params(1000));

        _realFlowThenReturn();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        reg.qualify(mgr, ids, starts);
        vm.prank(mgr);
        vm.expectRevert(MaltaRegistry.BadVaultCode.selector);
        reg.openVault(abi.encodePacked(type(MaltaVault).creationCode, hex"00"), _params(1000));
        vm.prank(mgr);
        vm.expectRevert(MaltaRegistry.PerfFeeTooHigh.selector);
        reg.openVault(type(MaltaVault).creationCode, _params(3001));
    }

    function test_fork_openVault() public {
        MaltaVault v = _openVault();
        (address m, uint16 fee) = reg.vaultInfo(address(v));
        assertEq(m, mgr);
        assertEq(fee, 1000);
        assertEq(v.registry(), address(reg));
        assertEq(v.manager(), mgr);
        (MaltaRegistry.ManagerState s,,, address[] memory vaults) = reg.managerOf(mgr);
        assertEq(uint8(s), uint8(MaltaRegistry.ManagerState.Active));
        assertEq(vaults.length, 1);
    }

    // ---------- epochs ----------

    function test_fork_epochNotOver() public {
        MaltaVault v = _openVault();
        vm.expectRevert();
        reg.closeEpoch(v);
        vm.expectRevert(MaltaRegistry.UnknownVault.selector);
        reg.closeEpoch(MaltaVault(anyone));
        vm.prank(anyone);
        vm.expectRevert(MaltaVault.NotRetirer.selector);
        v.closeEpoch(1000, anyone);
    }

    /// @dev Real fees, price back at the start: NAV > hold, so the manager is paid in shares
    ///      worth 10% of the fees earned, and no bond is touched.
    function test_fork_epochPaysManagerFromRealFees() public {
        MaltaVault v = _openVault();
        _depositInto(v, alice, SHARES);
        _realFlowThenReturn();
        vm.warp(vm.getBlockTimestamp() + 7 days);

        (, uint256 bondBefore,,) = reg.managerOf(mgr);
        vm.prank(anyone);
        reg.closeEpoch(v);
        uint256 feeShares = v.balanceOf(mgr);
        (, uint256 bondAfter,,) = reg.managerOf(mgr);
        emit log_named_uint("manager fee shares", feeShares);
        assertGt(feeShares, 0, "manager paid");
        assertEq(bondAfter, bondBefore, "no slash");

        // Fee value is ~10% of fees: tiny next to the vault.
        assertLt(feeShares * 1000, v.totalSupply(), "fee under 0.1% of supply here");
        // New epoch: fees reset, hold == current holdings.
        (uint256 f0, uint256 f1) = v.feesCollected();
        assertEq(f0 + f1, 0);
        (uint256 nav, uint256 holdValue) = v.navAndHold();
        assertApproxEqRel(nav, holdValue, 1e12);
    }

    /// @dev Sustained ETH move away from the range: NAV < hold. Real USDC is taken from the bond
    ///      (capped at 50%) and sent to the vault for depositors. Bond falls below the minimum, so
    ///      the manager is Slashed and the vault retired; depositors can still withdraw.
    function test_fork_epochSlashesBondToDepositors() public {
        MaltaVault v = _openVault();
        _depositInto(v, alice, SHARES);
        _pushToTick(t + 2500);
        vm.warp(vm.getBlockTimestamp() + 7 days);

        (uint256 nav, uint256 holdValue) = v.navAndHold();
        assertLt(nav, holdValue);
        uint256 vaultUsdcBefore = IERC20(USDC).balanceOf(address(v));
        reg.closeEpoch(v);
        uint256 slashed = IERC20(USDC).balanceOf(address(v)) - vaultUsdcBefore;
        emit log_named_uint("shortfall (WETH units)", holdValue - nav);
        emit log_named_uint("slashed USDC to vault", slashed);
        assertGt(slashed, 0);
        assertLe(slashed, MIN_BOND / 2, "cap 50% of bond");

        (MaltaRegistry.ManagerState s, uint256 b,,) = reg.managerOf(mgr);
        assertEq(b, MIN_BOND - slashed);
        if (b < MIN_BOND) {
            assertEq(uint8(s), uint8(MaltaRegistry.ManagerState.Slashed));
            assertEq(uint8(v.state()), uint8(RuleBox.State.Retired));
        }
        uint256 all = v.balanceOf(alice);
        vm.prank(alice);
        v.withdraw(all, 0, 0, vm.getBlockTimestamp());
        assertGt(IERC20(USDC).balanceOf(alice), 0);
    }

    function test_fork_slashedManagerTopsUpToQualified() public {
        MaltaVault v = _openVault();
        _depositInto(v, alice, SHARES);
        _pushToTick(t + 2500);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        reg.closeEpoch(v);
        (MaltaRegistry.ManagerState s, uint256 b,,) = reg.managerOf(mgr);
        assertEq(uint8(s), uint8(MaltaRegistry.ManagerState.Slashed));
        assertFalse(reg.isManager(mgr));
        vm.prank(mgr);
        reg.bond(MIN_BOND - b);
        (s,,,) = reg.managerOf(mgr);
        assertEq(uint8(s), uint8(MaltaRegistry.ManagerState.Qualified));
    }

    // ---------- unbond ----------

    function test_fork_unbondFlow() public {
        MaltaVault v = _openVault();
        vm.prank(mgr);
        vm.expectRevert(MaltaRegistry.VaultsStillOpen.selector);
        reg.requestUnbond();
        vm.prank(mgr);
        v.retire();
        vm.prank(mgr);
        reg.requestUnbond();
        vm.prank(mgr);
        vm.expectRevert();
        reg.unbond();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 before = IERC20(USDC).balanceOf(mgr);
        vm.prank(mgr);
        reg.unbond();
        assertEq(IERC20(USDC).balanceOf(mgr) - before, MIN_BOND);
        assertFalse(reg.isManager(mgr));
    }

    // ---------- admin ----------

    function test_fork_adminLimitsTimelocked() public {
        MaltaRegistry.Limits memory lim =
            MaltaRegistry.Limits({minBond: 1, minShadowScore: -1e18, minShadowDays: 0, maxSlashBps: 1});
        vm.prank(anyone);
        vm.expectRevert();
        reg.proposeLimits(lim);
        vm.prank(owner);
        reg.proposeLimits(lim);
        vm.prank(owner);
        vm.expectRevert();
        reg.applyLimits();
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.prank(owner);
        reg.applyLimits();
        assertEq(reg.getLimits().minBond, 1);
    }

    function test_fork_adminCannotTouchBondsOrVaults() public {
        MaltaVault v = _openVault();
        _depositInto(v, alice, SHARES);
        vm.startPrank(owner);
        vm.expectRevert(MaltaVault.NotRetirer.selector);
        v.retire();
        vm.expectRevert(MaltaVault.NotRetirer.selector);
        v.closeEpoch(3000, owner);
        vm.stopPrank();
        // Registry has no function that sends bond tokens to an arbitrary address: the only
        // transfers are to the vault (slash) and to the manager (unbond).
        assertEq(IERC20(USDC).balanceOf(address(reg)), MIN_BOND);
    }

    // ---------- helpers ----------

    function _shadow(uint256 n) internal returns (uint256[] memory ids, MaltaHook.BucketTotals[][] memory starts) {
        vm.startPrank(mgr);
        reg.register("ipfs://manager");
        reg.bond(MIN_BOND);
        ids = new uint256[](n);
        starts = new MaltaHook.BucketTotals[][](n);
        for (uint256 i = 0; i < n; ++i) {
            int24 lo = t - width * int24(int256(2 + i));
            int24 up = t + width * int24(int256(3 + i));
            ids[i] = rhook.createGhost(pool, lo, up, realLiquidity / 4);
            starts[i] = rhook.bucketTotals(pid, lo / width, up / width - 1);
        }
        vm.stopPrank();
    }

    function _qualify() internal {
        (uint256[] memory ids, MaltaHook.BucketTotals[][] memory starts) = _shadow(1);
        _realFlowThenReturn();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        reg.qualify(mgr, ids, starts);
    }

    function _openVault() internal returns (MaltaVault v) {
        _qualify();
        vm.prank(mgr);
        v = reg.openVault(type(MaltaVault).creationCode, _params(1000));
        vm.startPrank(alice);
        IERC20(USDC).approve(address(v), type(uint256).max);
        IERC20(WETH).approve(address(v), type(uint256).max);
        vm.stopPrank();
    }

    function _params(uint16 perf) internal view returns (MaltaRegistry.OpenParams memory p) {
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = pool;
        p = MaltaRegistry.OpenParams({
            name: "Malta Alpha",
            symbol: "mALPHA",
            pools: keys,
            rules: RuleBox.balanced(true),
            tickLower: t - 1000,
            tickUpper: t + 1000,
            perfFeeBps: perf
        });
    }

    function _depositInto(MaltaVault v, address who, uint256 shares) internal {
        vm.prank(who);
        v.deposit(shares, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
    }

    /// @dev All 175 real swaps by amount (real fees), then price back to the start and a full TWAP window.
    function _realFlowThenReturn() internal {
        uint160 start = _price(pid);
        for (uint256 i = 0; i < realSwaps.length; ++i) {
            _replayAmount(pool, realSwaps[i]);
            vm.warp(vm.getBlockTimestamp() + 12);
        }
        _replayPrice(pool, RealSwap({blockNumber: 0, zeroForOne: false, amountIn: 0, sqrtPriceX96: start}));
        vm.warp(vm.getBlockTimestamp() + 2 * rhook.TWAP_WINDOW());
    }

    function _pushToTick(int24 target) internal {
        _replayPrice(
            pool,
            RealSwap({
                blockNumber: 0, zeroForOne: false, amountIn: 0, sqrtPriceX96: TickMath.getSqrtPriceAtTick(target)
            })
        );
        vm.warp(vm.getBlockTimestamp() + 2 * rhook.TWAP_WINDOW());
    }
}
