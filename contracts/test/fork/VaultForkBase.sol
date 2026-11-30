// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaVault} from "../../src/MaltaVault.sol";
import {RuleBox} from "../../src/libraries/RuleBox.sol";
import {ForkBase} from "./ForkBase.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Fork base for vault tests: a Malta USDC/WETH pool at the real price with real-sized
///         background liquidity, its TWAP warmed up, and a vault on the "balanced" rules.
abstract contract VaultForkBase is ForkBase {
    PoolKey internal pool;
    PoolId internal poolId;
    MaltaVault internal vault;

    address internal mgr = makeAddr("manager");
    address internal agentKey = makeAddr("agent");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    int24 internal startLower;
    int24 internal startUpper;

    function setUp() public virtual override {
        super.setUp();
        (pool, poolId) = _initAtRealPrice(IHooks(address(hook)));
        _seedLikeReal(pool, 3000, 100);
        // Give the TWAP a full window of history at the start price.
        vm.warp(vm.getBlockTimestamp() + hook.TWAP_WINDOW());

        int24 t = _floor(_tick(poolId), SPACING);
        startLower = t - 1000;
        startUpper = t + 1000;
        vault = _newVault(RuleBox.balanced(true));

        _fundUser(alice);
        _fundUser(bob);
    }

    function _newVault(RuleBox.Rules memory r) internal returns (MaltaVault) {
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = pool;
        return new MaltaVault("Malta Alpha", "mALPHA", MANAGER, hook, keys, r, mgr, address(0), startLower, startUpper);
    }

    function _fundUser(address who) internal {
        deal(USDC, who, 1e13); // 10M USDC
        deal(WETH, who, 1e22); // 10k WETH
        vm.startPrank(who);
        IERC20(USDC).approve(address(vault), type(uint256).max);
        IERC20(WETH).approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(address who, uint256 shares) internal returns (uint256 a0, uint256 a1) {
        vm.prank(who);
        (a0, a1) = vault.deposit(shares, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());
    }

    function _withdraw(address who, uint256 shares) internal returns (uint256 a0, uint256 a1) {
        vm.prank(who);
        (a0, a1) = vault.withdraw(shares, 0, 0, vm.getBlockTimestamp());
    }

    function _move(RuleBox.Kind kind) internal pure returns (RuleBox.Move memory m) {
        m.kind = kind;
    }

    function _shift(int24 lower, int24 upper) internal pure returns (RuleBox.Move memory m) {
        m.kind = RuleBox.Kind.Shift;
        m.tickLower = lower;
        m.tickUpper = upper;
    }

    function _resize(int16 bps) internal pure returns (RuleBox.Move memory m) {
        m.kind = RuleBox.Kind.Resize;
        m.resizeBps = bps;
    }

    function _bal(address who) internal view returns (uint256 usdc, uint256 weth) {
        return (IERC20(USDC).balanceOf(who), IERC20(WETH).balanceOf(who));
    }

    /// @dev Replays the first `n` real swaps by amount (real order flow), 12 s apart.
    function _realFlow(uint256 n) internal {
        if (n > realSwaps.length) n = realSwaps.length;
        for (uint256 i = 0; i < n; ++i) {
            _replayAmount(pool, realSwaps[i]);
            vm.warp(vm.getBlockTimestamp() + 12);
        }
    }

    /// @dev Replays real swaps by price (real price path).
    function _realPricePath(uint256 n) internal {
        if (n > realSwaps.length) n = realSwaps.length;
        for (uint256 i = 0; i < n; ++i) {
            _replayPrice(pool, realSwaps[i]);
            vm.warp(vm.getBlockTimestamp() + 12);
        }
    }
}
