// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaRouter} from "../../src/MaltaRouter.sol";
import {MaltaVault} from "../../src/MaltaVault.sol";
import {RuleBox} from "../../src/libraries/RuleBox.sol";
import {MaltaHookFixture} from "../utils/MaltaHookFixture.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

contract RouterHandler is CommonBase, StdUtils {
    MaltaRouter internal immutable router;
    MaltaVault internal immutable a;
    MaltaVault internal immutable b;
    address internal immutable user;

    constructor(MaltaRouter r, MaltaVault a_, MaltaVault b_, address u) {
        router = r;
        a = a_;
        b = b_;
        user = u;
    }

    function deposit(bool intoA, uint256 shares) external {
        MaltaVault v = intoA ? a : b;
        vm.prank(user);
        try v.deposit(bound(shares, 1e12, 1e18), type(uint256).max, type(uint256).max, vm.getBlockTimestamp()) {}
            catch {}
    }

    function switchVault(bool fromA, uint256 fraction) external {
        MaltaVault from = fromA ? a : b;
        MaltaVault to = fromA ? b : a;
        uint256 bal = from.balanceOf(user);
        if (bal == 0) return;
        uint256 s = bound(fraction, 1, bal);
        vm.startPrank(user);
        IERC20(address(from)).approve(address(router), s);
        try router.switchVault(from, to, s, 0, vm.getBlockTimestamp()) {} catch {}
        vm.stopPrank();
    }
}

/// @notice Gate 3: the router never keeps tokens or shares between calls.
contract MaltaRouterInvariantTest is MaltaHookFixture {
    MaltaRouter internal router;
    MaltaVault internal a;
    MaltaVault internal b;
    RouterHandler internal handler;
    address internal user = makeAddr("user");

    function setUp() public override {
        super.setUp();
        vm.warp(vm.getBlockTimestamp() + hook.TWAP_WINDOW());
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = hooked;
        a = new MaltaVault("a", "a", manager, hook, keys, RuleBox.aggressive(true), address(1), address(0), -900, 900);
        b = new MaltaVault("b", "b", manager, hook, keys, RuleBox.aggressive(true), address(1), address(0), -600, 1200);
        router = new MaltaRouter();
        deal(Currency.unwrap(currency0), user, 1e30);
        deal(Currency.unwrap(currency1), user, 1e30);
        vm.startPrank(user);
        IERC20(Currency.unwrap(currency0)).approve(address(a), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(a), type(uint256).max);
        IERC20(Currency.unwrap(currency0)).approve(address(b), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(b), type(uint256).max);
        a.deposit(1e18, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
        vm.stopPrank();
        handler = new RouterHandler(router, a, b, user);
        targetContract(address(handler));
    }

    function invariant_routerHoldsNothing() public view {
        assertEq(IERC20(Currency.unwrap(currency0)).balanceOf(address(router)), 0);
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(address(router)), 0);
        assertEq(a.balanceOf(address(router)), 0);
        assertEq(b.balanceOf(address(router)), 0);
    }
}
