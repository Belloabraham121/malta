// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Deploy} from "../../script/Deploy.s.sol";
import {MaltaHook} from "../../src/MaltaHook.sol";
import {MaltaRegistry} from "../../src/MaltaRegistry.sol";
import {MaltaVault} from "../../src/MaltaVault.sol";
import {RuleBox} from "../../src/libraries/RuleBox.sol";
import {ForkBase} from "./ForkBase.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Plan 5.1 and 5.2: deploy with the real script on a mainnet fork, then run the whole
///         Malta story on 175 real ETH/USDC swaps. Design: docs/design/overview.md ("The full flow").
contract EndToEndForkTest is ForkBase {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    Deploy.Deployment internal d;
    PoolId internal id05;
    PoolId internal id30;
    address internal owner = makeAddr("owner");
    address internal mgr = makeAddr("manager");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public override {
        super.setUp();
        Deploy script = new Deploy();
        (uint160 realSqrt,,,) = MANAGER.getSlot0(REAL_ETH_USDC);
        d = script.deploy(MANAGER, IERC20(USDC), WETH, owner, _invert(realSqrt), address(script), address(script));
        id05 = d.pool05.toId();
        id30 = d.pool30.toId();
        _seedLikeReal(d.pool05, 3000, 100);
        _seedLikeReal(d.pool30, 3000, 600);
        vm.warp(vm.getBlockTimestamp() + 1 hours);

        deal(USDC, mgr, 1e12);
        for (uint256 i = 0; i < 2; ++i) {
            address u = i == 0 ? alice : bob;
            deal(USDC, u, 1e13);
            deal(WETH, u, 1e22);
        }
    }

    function test_fork_deployScriptWiring() public view {
        assertEq(
            uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK,
            uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG)
        );
        assertEq(address(d.hook.registry()), address(d.registry));
        assertEq(address(d.registry.hook()), address(d.hook));
        assertEq(d.registry.owner(), owner);
        assertEq(d.registry.VAULT_CODE_HASH(), keccak256(type(MaltaVault).creationCode));
        (bool r05,) = d.hook.poolConfig(id05);
        (bool r30,) = d.hook.poolConfig(id30);
        assertTrue(r05 && r30);
    }

    /// @dev Register -> bond -> ghosts on real flow -> qualify -> open vault -> deposits -> real flow ->
    ///      shift -> migrate -> epoch -> switch vaults -> everyone withdraws.
    function test_fork_fullStoryOnRealSwaps() public {
        int24 t = _floor(_tick(id05), 100);

        // 1. Manager signs up and bonds 10k USDC.
        vm.startPrank(mgr);
        IERC20(USDC).approve(address(d.registry), type(uint256).max);
        d.registry.register("ipfs://alpha");
        d.registry.bond(10_000e6);
        // 2. Ghosts (Shadow Score) on the 0.05% pool.
        uint256 g = d.hook.createGhost(d.pool05, t - 200, t + 300, realLiquidity / 4);
        vm.stopPrank();
        MaltaHook.BucketTotals[] memory gStart = d.hook.bucketTotals(id05, (t - 200) / 100, (t + 300) / 100 - 1);

        // 3. Real order flow, price back to start, 3 days pass.
        _flow(d.pool05, 175);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        int256 ghostScore = d.hook.ghostScore(g, gStart).score;
        emit log_named_int("1. ghost score after real flow (WAD)", ghostScore);

        uint256[] memory ids = new uint256[](1);
        ids[0] = g;
        MaltaHook.BucketTotals[][] memory starts = new MaltaHook.BucketTotals[][](1);
        starts[0] = gStart;
        d.registry.qualify(mgr, ids, starts);

        // 4. Two vaults over both pools (ranges fit both tick spacings).
        t = _floor(t, 600);
        MaltaVault a = _open(t - 1200, t + 1200);
        MaltaVault b = _open(t - 1800, t + 1800);
        _approve(alice, a);
        _approve(alice, b);
        _approve(bob, a);
        vm.prank(alice);
        a.deposit(1e15, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
        vm.prank(bob);
        a.deposit(5e14, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
        vm.prank(alice);
        b.deposit(1e15, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());

        // 5. Real flow, manager shifts, more flow, manager migrates to the 0.30% pool.
        _flow(d.pool05, 90);
        RuleBox.Move memory shift;
        shift.kind = RuleBox.Kind.Shift;
        shift.tickLower = t - 600;
        shift.tickUpper = t + 1200;
        vm.prank(mgr);
        a.propose(shift);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        RuleBox.Move memory mig;
        mig.kind = RuleBox.Kind.Migrate;
        mig.targetPool = 1;
        mig.tickLower = t - 1200;
        mig.tickUpper = t + 1200;
        vm.prank(mgr);
        a.propose(mig);
        _flow(d.pool30, 175);

        // 6. Epoch closes after 7 days.
        vm.warp(a.epochStart() + 7 days);
        (uint256 nav, uint256 hold) = a.navAndHold();
        emit log_named_uint("2. vault A NAV (WETH units)", nav);
        emit log_named_uint("2. vault A hold (WETH units)", hold);
        d.registry.closeEpoch(a);
        emit log_named_uint("3. manager fee shares", a.balanceOf(mgr));
        (, uint256 bondLeft,,) = d.registry.managerOf(mgr);
        emit log_named_uint("3. manager bond left (USDC)", bondLeft);

        // 7. Alice switches her A shares into B with the router.
        uint256 sa = a.balanceOf(alice);
        vm.startPrank(alice);
        IERC20(address(a)).approve(address(d.router), sa);
        uint256 got = d.router.switchVault(a, b, sa, 1, vm.getBlockTimestamp());
        vm.stopPrank();
        emit log_named_uint("4. alice B shares from switch", got);

        // 8. Everyone can leave with everything.
        _exitAll(a, bob);
        _exitAll(b, alice);
        if (a.balanceOf(mgr) > 0) _exitAll(a, mgr);
        assertEq(a.totalSupply(), a.DEAD_SHARES());
        assertEq(b.totalSupply(), b.DEAD_SHARES());
        assertEq(IERC20(USDC).balanceOf(address(d.router)), 0);
        assertEq(IERC20(WETH).balanceOf(address(d.router)), 0);
    }

    function _open(int24 lo, int24 up) internal returns (MaltaVault v) {
        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = d.pool05;
        keys[1] = d.pool30;
        vm.prank(mgr);
        v = d.registry
            .openVault(
                type(MaltaVault).creationCode,
                MaltaRegistry.OpenParams({
                    name: "Malta",
                    symbol: "mM",
                    pools: keys,
                    rules: RuleBox.balanced(true),
                    tickLower: lo,
                    tickUpper: up,
                    perfFeeBps: 1000
                })
            );
    }

    function _approve(address who, MaltaVault v) internal {
        vm.startPrank(who);
        IERC20(USDC).approve(address(v), type(uint256).max);
        IERC20(WETH).approve(address(v), type(uint256).max);
        vm.stopPrank();
    }

    function _exitAll(MaltaVault v, address who) internal {
        uint256 s = v.balanceOf(who);
        vm.prank(who);
        v.withdraw(s, 0, 0, vm.getBlockTimestamp());
    }

    /// @dev `n` real swaps by amount, then the price goes back to where it started, then a TWAP window.
    function _flow(PoolKey memory k, uint256 n) internal {
        uint160 start = _price(k.toId());
        for (uint256 i = 0; i < n; ++i) {
            _replayAmount(k, realSwaps[i]);
            vm.warp(vm.getBlockTimestamp() + 12);
        }
        _replayPrice(k, RealSwap({blockNumber: 0, zeroForOne: false, amountIn: 0, sqrtPriceX96: start}));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }
}
