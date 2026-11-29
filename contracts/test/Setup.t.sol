// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// This file only proves that every dependency path resolves, so some imports are intentionally unused.
// solhint-disable no-unused-import

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Phase 0 smoke test: every dependency Malta needs resolves and a v4 pool can be deployed.
contract SetupTest is Test, Deployers {
    function test_dependenciesResolveAndPoolManagerDeploys() public {
        deployFreshManagerAndRouters();
        assertTrue(address(manager) != address(0), "PoolManager not deployed");
    }

    function test_hookMinerFindsAddressWithFlags() public view {
        uint160 flags = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        (address hookAddress,) = HookMiner.find(address(this), flags, type(Empty).creationCode, "");
        assertEq(uint160(hookAddress) & Hooks.ALL_HOOK_MASK, flags, "mined address has wrong permission bits");
    }
}

contract Empty {}
