// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";
import {IV2Factory, IV2Router} from "../interfaces/IShared.sol";

/// @notice Standard V2 execution. Payload: abi.encode(address[] path).
contract AchV2ExecutionAdapter is ExecutionAdapterBase {
    using SafeERC20 for IERC20;
    address public immutable router;
    address public immutable factory;

    constructor(address executor_, address router_, address factory_) ExecutionAdapterBase(executor_) {
        require(router_.code.length != 0 && factory_.code.length != 0, "dependency");
        router = router_;
        factory = factory_;
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable onlyExecutor nonReentrant returns (uint256 amountOut)
    {
        _validate(tokenIn, tokenOut, amountIn, recipient);
        _validateERC20(tokenIn, tokenOut);
        address[] memory path = abi.decode(data, (address[]));
        require(path.length >= 2 && path.length <= 5, "path length");
        require(path[0] == tokenIn && path[path.length - 1] == tokenOut, "endpoints");
        for (uint256 i; i < path.length; ++i) {
            require(path[i].code.length != 0, "token");
            for (uint256 j; j < i; ++j) require(path[i] != path[j], "cycle");
            if (i != 0) require(IV2Factory(factory).getPair(path[i - 1], path[i]) != address(0), "pool");
        }
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = IERC20(tokenOut).balanceOf(recipient);
        IERC20(tokenIn).forceApprove(router, amountIn);
        IV2Router(router).swapExactTokensForTokens(amountIn, 0, path, recipient, block.timestamp);
        IERC20(tokenIn).forceApprove(router, 0);
        _requireConsumed(tokenIn, beforeIn, amountIn);
        amountOut = IERC20(tokenOut).balanceOf(recipient) - beforeOut;
        require(amountOut != 0, "zero output");
    }
}
