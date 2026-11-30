// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaHook} from "../../src/MaltaHook.sol";
import {MaltaRegistry} from "../../src/MaltaRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

contract RegistryHandler is CommonBase, StdUtils {
    MaltaRegistry internal immutable reg;
    MockERC20 internal immutable token;
    address[4] public actors;

    constructor(MaltaRegistry r, MockERC20 t, address[4] memory a) {
        reg = r;
        token = t;
        actors = a;
    }

    function register(uint256 i) external {
        vm.prank(actors[i % 4]);
        try reg.register("m") {} catch {}
    }

    function bond(uint256 i, uint256 amount) external {
        vm.prank(actors[i % 4]);
        try reg.bond(bound(amount, 1, 1e24)) {} catch {}
    }

    function requestUnbond(uint256 i) external {
        vm.prank(actors[i % 4]);
        try reg.requestUnbond() {} catch {}
    }

    function unbond(uint256 i) external {
        vm.prank(actors[i % 4]);
        try reg.unbond() {} catch {}
    }

    function warp(uint256 s) external {
        vm.warp(vm.getBlockTimestamp() + bound(s, 1, 8 days));
    }
}

/// @notice Gate 4: bonds held by the registry always equal the sum of every manager's bond.
contract MaltaRegistryInvariantTest is Test {
    MaltaRegistry internal reg;
    MockERC20 internal token;
    RegistryHandler internal handler;
    address[4] internal actors;

    function setUp() public {
        token = new MockERC20("USD", "USD", 6);
        reg = new MaltaRegistry(
            IPoolManager(address(1)),
            MaltaHook(address(2)),
            IERC20(address(token)),
            bytes32(0),
            MaltaRegistry.Limits({minBond: 1e9, minShadowScore: 0, minShadowDays: 1 days, maxSlashBps: 5000}),
            address(this)
        );
        actors = [makeAddr("a"), makeAddr("b"), makeAddr("c"), makeAddr("d")];
        for (uint256 i = 0; i < 4; ++i) {
            token.mint(actors[i], 1e30);
            vm.prank(actors[i]);
            token.approve(address(reg), type(uint256).max);
        }
        handler = new RegistryHandler(reg, token, actors);
        targetContract(address(handler));
    }

    function invariant_bondsHeldEqualSumOfBonds() public view {
        uint256 sum;
        for (uint256 i = 0; i < 4; ++i) {
            (, uint256 b,,) = reg.managerOf(actors[i]);
            sum += b;
        }
        assertEq(token.balanceOf(address(reg)), sum);
    }

    function invariant_retiredNeverManages() public view {
        for (uint256 i = 0; i < 4; ++i) {
            (MaltaRegistry.ManagerState s,,,) = reg.managerOf(actors[i]);
            if (s == MaltaRegistry.ManagerState.Retired) assertFalse(reg.isManager(actors[i]));
        }
    }
}
