// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Arc's native/USDC interface conversion. Not a wrapper; both interfaces
///         debit the same balance. Only deploy with a verified chain-native token.
contract AchNativeAliasAdapter {
    using SafeERC20 for IERC20;
    address public immutable executor;
    address public immutable nativeAlias;
    uint256 public immutable nativeScale;

    constructor(address executor_, address alias_, uint256 scale_) {
        require(executor_ != address(0) && alias_ != address(0) && scale_ > 0, "config");
        executor = executor_;
        nativeAlias = alias_;
        nativeScale = scale_;
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable returns (uint256 out)
    {
        require(msg.sender == executor && recipient == executor && data.length == 0, "executor");
        if (tokenIn == address(0) && tokenOut == nativeAlias) {
            require(msg.value == amountIn && amountIn % nativeScale == 0, "value");
            out = amountIn / nativeScale;
            uint256 beforeBalance = IERC20(nativeAlias).balanceOf(address(this));
            IERC20(nativeAlias).safeTransfer(recipient, out);
            require(IERC20(nativeAlias).balanceOf(address(this)) == beforeBalance - out, "debit");
        } else {
            require(tokenIn == nativeAlias && tokenOut == address(0) && msg.value == 0, "tokens");
            out = amountIn * nativeScale;
            (bool ok,) = recipient.call{value: out}("");
            require(ok, "native");
        }
    }
    receive() external payable {}
}
