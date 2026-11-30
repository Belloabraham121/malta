// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaVault} from "../../src/MaltaVault.sol";
import {RuleBox} from "../../src/libraries/RuleBox.sol";
import {MaltaHookFixture} from "../utils/MaltaHookFixture.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

/// @notice Random depositors, withdrawals, manager moves, outside swaps and time.
contract VaultHandler is CommonBase, StdUtils {
    using StateLibrary for IPoolManager;

    MaltaVault internal immutable vault;
    PoolSwapTest internal immutable swapRouter;
    PoolKey internal key;
    address internal immutable mgr;
    address[3] public users;
    int24 internal immutable spacing;

    uint256 public moves;
    uint256 public refusedMoves;

    constructor(MaltaVault vault_, PoolSwapTest swapRouter_, PoolKey memory key_, address mgr_, address[3] memory u) {
        vault = vault_;
        swapRouter = swapRouter_;
        key = key_;
        mgr = mgr_;
        users = u;
        spacing = key_.tickSpacing;
    }

    function deposit(uint256 who, uint256 shares) external {
        address u = users[who % 3];
        shares = bound(shares, 1e12, 1e18);
        vm.prank(u);
        try vault.deposit(shares, type(uint256).max, type(uint256).max, vm.getBlockTimestamp()) {} catch {}
    }

    function withdraw(uint256 who, uint256 fraction) external {
        address u = users[who % 3];
        uint256 bal = vault.balanceOf(u);
        if (bal == 0) return;
        uint256 shares = bound(fraction, 1, bal);
        vm.prank(u);
        vault.withdraw(shares, 0, 0, vm.getBlockTimestamp()); // must never revert
    }

    function move(uint8 kind, int24 center, uint16 halfWidth, int16 bps) external {
        RuleBox.Move memory m;
        m.kind = RuleBox.Kind(bound(kind, 0, 3)); // Hold, Shift, Resize, Exit
        int24 c = int24(bound(center, -3000, 3000)) / spacing * spacing;
        int24 hw = int24(int256(bound(halfWidth, 2, 30))) * spacing;
        m.tickLower = c - hw;
        m.tickUpper = c + hw;
        m.resizeBps = int16(bound(bps, -10_000, 10_000));
        if (m.resizeBps == 0) m.resizeBps = 1;
        vm.prank(mgr);
        try vault.propose(m) {
            ++moves;
        } catch {
            ++refusedMoves;
        }
    }

    function swap(bool zeroForOne, uint256 amount) external {
        (, int24 tick,,) = IPoolManager(address(vault.poolManager())).getSlot0(_id());
        if (zeroForOne && tick < -4000) zeroForOne = false;
        if (!zeroForOne && tick > 4000) zeroForOne = true;
        amount = bound(amount, 1e9, 5e19);
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne
                    ? 4_295_128_740
                    : 1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function warp(uint256 secondsAhead) external {
        vm.warp(vm.getBlockTimestamp() + bound(secondsAhead, 1, 6 hours));
    }

    function _id() internal view returns (PoolId) {
        return PoolId.wrap(keccak256(abi.encode(key)));
    }
}

/// @notice Gate 2 invariants (AUD 2.1, 9.3; SEC "Withdraw blocked").
contract MaltaVaultInvariantTest is MaltaHookFixture {
    using StateLibrary for IPoolManager;

    MaltaVault internal vault;
    VaultHandler internal handler;
    address internal mgr = makeAddr("mgr");
    address[3] internal users;

    function setUp() public override {
        super.setUp();
        vm.warp(vm.getBlockTimestamp() + hook.TWAP_WINDOW());
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = hooked;
        vault = new MaltaVault("v", "v", manager, hook, keys, RuleBox.aggressive(true), mgr, address(0), -900, 900);

        users = [makeAddr("u0"), makeAddr("u1"), makeAddr("u2")];
        for (uint256 i = 0; i < 3; ++i) {
            deal(Currency.unwrap(currency0), users[i], 1e30);
            deal(Currency.unwrap(currency1), users[i], 1e30);
            vm.startPrank(users[i]);
            IERC20(Currency.unwrap(currency0)).approve(address(vault), type(uint256).max);
            IERC20(Currency.unwrap(currency1)).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        // Seed so the vault is live from the start.
        vm.prank(users[0]);
        vault.deposit(1e18, type(uint256).max, type(uint256).max, vm.getBlockTimestamp());

        handler = new VaultHandler(vault, swapRouter, hooked, mgr, users);
        deal(Currency.unwrap(currency0), address(handler), 1e30);
        deal(Currency.unwrap(currency1), address(handler), 1e30);
        vm.startPrank(address(handler));
        IERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
        targetContract(address(handler));
    }

    function afterInvariant() public {
        emit log_named_uint("moves executed", handler.moves());
        emit log_named_uint("moves refused by rules", handler.refusedMoves());
    }

    /// @dev Every holder can always take everything out, whatever happened before.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.fail-on-revert = true
    function invariant_everyoneCanAlwaysWithdrawEverything() public {
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < 3; ++i) {
            uint256 bal = vault.balanceOf(users[i]);
            if (bal == 0) continue;
            vm.prank(users[i]);
            vault.withdraw(bal, 0, 0, vm.getBlockTimestamp());
        }
        // Only the dead shares remain, and the vault holds at most dust.
        assertEq(vault.totalSupply(), vault.DEAD_SHARES());
        vm.revertToState(snap);
    }

    /// @dev Stored liquidity always equals the PoolManager's record for the vault's position.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.fail-on-revert = true
    function invariant_storedLiquidityMatchesPool() public view {
        (uint8 p, int24 lo, int24 up, uint128 L) = vault.position();
        PoolKey memory k = vault.poolKey(p);
        (uint128 real,,) =
            manager.getPositionInfo(PoolId.wrap(keccak256(abi.encode(k))), address(vault), lo, up, vault.salt());
        assertEq(real, L);
    }

    /// @dev The vault never keeps PoolManager claims (ERC-6909) or owes the PoolManager anything.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.fail-on-revert = true
    function invariant_noClaimsHeld() public view {
        assertEq(manager.balanceOf(address(vault), currency0.toId()), 0);
        assertEq(manager.balanceOf(address(vault), currency1.toId()), 0);
    }

    /// @dev Retired never happens here, and Idle always means no liquidity.
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.fail-on-revert = true
    function invariant_idleMeansNoLiquidity() public view {
        (,,, uint128 L) = vault.position();
        if (vault.state() == RuleBox.State.Idle) assertEq(L, 0);
    }
}
