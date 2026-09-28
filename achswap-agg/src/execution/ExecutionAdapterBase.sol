// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @notice Prefunded, exact-input execution only. Adapters never discover routes or charge fees.
abstract contract ExecutionAdapterBase is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    address public immutable executor;

    constructor(address executor_) {
        require(executor_ != address(0), "zero executor");
        executor = executor_;
    }

    modifier onlyExecutor() {
        require(msg.sender == executor, "not executor");
        _;
    }

    function _validate(address tokenIn, address tokenOut, uint256 amountIn, address recipient) internal view {
        require(tokenIn != tokenOut && amountIn != 0, "invalid swap");
        require(recipient == executor, "recipient");
    }

    function _validateERC20(address tokenIn, address tokenOut) internal view {
        require(msg.value == 0 && tokenIn.code.length != 0 && tokenOut.code.length != 0, "ERC20 only");
    }

    function _requireConsumed(address token, uint256 beforeBalance, uint256 amount) internal view {
        uint256 afterBalance = IERC20(token).balanceOf(address(this));
        require(beforeBalance >= amount && afterBalance == beforeBalance - amount, "partial input");
    }
}
