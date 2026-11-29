// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/utils/CurrencySettler.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @notice Runs several swaps inside one PoolManager unlock, then settles the net (plan 1B.6).
contract MultiSwapper is IUnlockCallback {
    using CurrencySettler for Currency;

    IPoolManager public immutable manager;
    address internal payer;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function swapMany(PoolKey calldata key, SwapParams[] calldata swaps) external {
        payer = msg.sender;
        manager.unlock(abi.encode(key, swaps));
        payer = address(0);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(manager), "only manager");
        (PoolKey memory key, SwapParams[] memory swaps) = abi.decode(data, (PoolKey, SwapParams[]));
        for (uint256 i = 0; i < swaps.length; ++i) {
            manager.swap(key, swaps[i], "");
        }
        _settle(key.currency0);
        _settle(key.currency1);
        return "";
    }

    function _settle(Currency currency) internal {
        int256 d = TransientStateLibrary.currencyDelta(manager, address(this), currency);
        if (d < 0) {
            uint256 owed = uint256(-d);
            // Pull from the payer first so CurrencySettler can pay from this contract.
            IERC20(Currency.unwrap(currency)).transferFrom(payer, address(this), owed);
            currency.settle(manager, address(this), owed, false);
        } else if (d > 0) {
            currency.take(manager, payer, uint256(d), false);
        }
    }
}
