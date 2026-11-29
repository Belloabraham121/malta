// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IMaltaRegistry} from "../../src/interfaces/IMaltaRegistry.sol";

/// @notice Stand-in for MaltaRegistry until phase 4 (plan 1B.7).
contract MockRegistry is IMaltaRegistry {
    mapping(address => bool) public managers;

    function setManager(address account, bool allowed) external {
        managers[account] = allowed;
    }

    function isManager(address account) external view returns (bool) {
        return managers[account];
    }
}
