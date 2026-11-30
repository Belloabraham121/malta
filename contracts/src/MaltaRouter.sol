// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MaltaVault} from "./MaltaVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @title MaltaRouter
/// @notice Moves a depositor from one Malta vault to another in one transaction, without selling.
/// @dev Design: docs/design/contracts.md (MaltaRouter). Withdraws from `from` and deposits the
///      tokens into `to` (two vault unlocks in one transaction; each vault keeps its own checks).
///      Leftover tokens go back to the caller. The router holds nothing between calls.
contract MaltaRouter is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    event VaultSwitched(
        address indexed owner, address indexed from, address indexed to, uint256 sharesIn, uint256 sharesOut
    );

    error SameVault();
    error PairMismatch();
    error TooFewShares(uint256 shares, uint256 minShares);
    error Expired();

    /// @notice Burns `shares` of `from` (caller must approve this router) and mints shares of `to`.
    /// @param minShares Least `to` shares the caller accepts (slippage guard).
    function switchVault(MaltaVault from, MaltaVault to, uint256 shares, uint256 minShares, uint256 deadline)
        external
        nonReentrant
        returns (uint256 sharesOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (address(from) == address(to)) revert SameVault();
        Currency c0 = from.currency0();
        Currency c1 = from.currency1();
        if (
            Currency.unwrap(c0) != Currency.unwrap(to.currency0())
                || Currency.unwrap(c1) != Currency.unwrap(to.currency1())
        ) {
            revert PairMismatch();
        }
        IERC20 t0 = IERC20(Currency.unwrap(c0));
        IERC20 t1 = IERC20(Currency.unwrap(c1));

        IERC20(address(from)).safeTransferFrom(msg.sender, address(this), shares);
        (uint256 a0, uint256 a1) = from.withdraw(shares, 0, 0, deadline);

        sharesOut = to.previewShares(a0, a1);
        if (sharesOut < minShares || sharesOut == 0) revert TooFewShares(sharesOut, minShares);
        t0.forceApprove(address(to), a0);
        t1.forceApprove(address(to), a1);
        // Amounts used are implied: leftovers are measured from balances below and refunded.
        // slither-disable-next-line unused-return
        to.deposit(sharesOut, a0, a1, deadline);
        t0.forceApprove(address(to), 0);
        t1.forceApprove(address(to), 0);

        // First deposit into an empty vault locks dead shares, so send what the router actually got.
        uint256 got = IERC20(address(to)).balanceOf(address(this));
        IERC20(address(to)).safeTransfer(msg.sender, got);
        uint256 left0 = t0.balanceOf(address(this));
        uint256 left1 = t1.balanceOf(address(this));
        if (left0 > 0) t0.safeTransfer(msg.sender, left0);
        if (left1 > 0) t1.safeTransfer(msg.sender, left1);

        emit VaultSwitched(msg.sender, address(from), address(to), shares, got);
        return got;
    }
}
