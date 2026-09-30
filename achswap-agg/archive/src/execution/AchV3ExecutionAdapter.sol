// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";
import {IV3Factory, IV3Router, IV3Router02} from "../interfaces/IShared.sol";

/// @notice One V3 pool per step, preventing unaccounted intermediate router balances.
/// @dev Payload: abi.encode(uint24 fee). Model 1: legacy SwapRouter; 2: SwapRouter02.
contract AchV3ExecutionAdapter is ExecutionAdapterBase {
    using SafeERC20 for IERC20;
    address public immutable router;
    address public immutable factory;
    uint8 public immutable routerModel;

    constructor(address executor_, address router_, address factory_, uint8 model_) ExecutionAdapterBase(executor_) {
        require(router_.code.length != 0 && factory_.code.length != 0, "dependency");
        require(model_ == 1 || model_ == 2, "model");
        router = router_;
        factory = factory_;
        routerModel = model_;
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable onlyExecutor nonReentrant returns (uint256 amountOut)
    {
        _validate(tokenIn, tokenOut, amountIn, recipient);
        _validateERC20(tokenIn, tokenOut);
        require(data.length == 32, "payload");
        uint24 fee = abi.decode(data, (uint24));
        require(IV3Factory(factory).getPool(tokenIn, tokenOut, fee) != address(0), "pool");
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = IERC20(tokenOut).balanceOf(recipient);
        IERC20(tokenIn).forceApprove(router, amountIn);
        if (routerModel == 1) {
            IV3Router(router).exactInputSingle(IV3Router.ExactInputSingleParams(
                tokenIn, tokenOut, fee, recipient, block.timestamp, amountIn, 0, 0
            ));
        } else {
            IV3Router02(router).exactInputSingle(IV3Router02.ExactInputSingleParams(
                tokenIn, tokenOut, fee, recipient, amountIn, 0, 0
            ));
        }
        IERC20(tokenIn).forceApprove(router, 0);
        _requireConsumed(tokenIn, beforeIn, amountIn);
        amountOut = IERC20(tokenOut).balanceOf(recipient) - beforeOut;
        require(amountOut != 0, "zero output");
    }
}
