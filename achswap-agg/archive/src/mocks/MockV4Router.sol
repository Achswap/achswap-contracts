// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract MockV4Router {
    using SafeERC20 for IERC20;

    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct ExactInputSingleParams {
        PoolKey key;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
        address recipient;
        uint256 deadline;
        bytes hookData;
    }

    uint256 public rateBps = 20000;
    uint256 public refundBps; // for native input: % of value refunded to caller (simulates partial fill)

    function setRateBps(uint256 _rateBps) external {
        rateBps = _rateBps;
    }

    function setRefundBps(uint256 _refundBps) external {
        refundBps = _refundBps;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external payable returns (uint256 amountOut)
    {
        require(params.deadline >= block.timestamp, "deadline");
        address tokenIn = params.zeroForOne ? params.key.currency0 : params.key.currency1;
        address tokenOut = params.zeroForOne ? params.key.currency1 : params.key.currency0;

        uint256 consumedInput = params.amountIn;
        if (tokenIn == address(0)) {
            require(msg.value == params.amountIn, "value");
        } else {
            require(msg.value == 0, "value");
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
            if (refundBps > 0) {
                uint256 refund = uint256(params.amountIn) * refundBps / 10000;
                IERC20(tokenIn).safeTransfer(msg.sender, refund);
                consumedInput -= refund;
            }
        }

        if (tokenIn == address(0) && refundBps > 0) {
            consumedInput -= msg.value * refundBps / 10000;
        }
        amountOut = consumedInput * rateBps / 10000;
        require(amountOut >= params.amountOutMinimum, "min");
        if (tokenOut == address(0)) {
            (bool sent,) = params.recipient.call{value: amountOut}("");
            require(sent, "native out");
        } else {
            IERC20(tokenOut).safeTransfer(params.recipient, amountOut);
        }

        if (tokenIn == address(0) && refundBps > 0) {
            uint256 refund = msg.value * refundBps / 10000;
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "refund");
        }
    }

    receive() external payable {}
}
