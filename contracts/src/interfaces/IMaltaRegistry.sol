// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IMaltaRegistry
/// @notice The part of MaltaRegistry the hook needs. Full registry is built in phase 4.
/// @dev Design: docs/design/contracts.md (MaltaRegistry), shadow-score.md (spam guard).
interface IMaltaRegistry {
    /// @notice True when `account` is a registered, bonded manager allowed to create ghosts.
    function isManager(address account) external view returns (bool);
}
