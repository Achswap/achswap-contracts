// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";

interface IAeroExecutionFactory {
    function getPool(address tokenA, address tokenB, bool stable) external view returns (address);
}

interface IAeroExecutionRouter {
    struct Route { address from; address to; bool stable; address factory; }
    function swapExactTokensForTokens(uint256 amountIn, uint256 minOut, Route[] calldata routes, address to, uint256 deadline)
        external returns (uint256[] memory amounts);
}

/// @notice Isolated classic Aerodrome stable/volatile adapter; does not implement Slipstream.
/// @dev Payload: abi.encode(IAeroExecutionRouter.Route[]). No live deployment implied.
contract AchAerodromeExecutionAdapter is ExecutionAdapterBase {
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
        IAeroExecutionRouter.Route[] memory routes = abi.decode(data, (IAeroExecutionRouter.Route[]));
        require(routes.length != 0 && routes.length <= 4, "route length");
        require(routes[0].from == tokenIn && routes[routes.length - 1].to == tokenOut, "endpoints");
        for (uint256 i; i < routes.length; ++i) {
            IAeroExecutionRouter.Route memory r = routes[i];
            require(r.factory == factory && r.from.code.length != 0 && r.to.code.length != 0, "route");
            if (i != 0) require(routes[i - 1].to == r.from, "continuity");
            for (uint256 j; j <= i; ++j) require(routes[j].from != r.to, "cycle");
            require(IAeroExecutionFactory(factory).getPool(r.from, r.to, r.stable) != address(0), "pool");
        }
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = IERC20(tokenOut).balanceOf(recipient);
        IERC20(tokenIn).forceApprove(router, amountIn);
        IAeroExecutionRouter(router).swapExactTokensForTokens(amountIn, 0, routes, recipient, block.timestamp);
        IERC20(tokenIn).forceApprove(router, 0);
        _requireConsumed(tokenIn, beforeIn, amountIn);
        amountOut = IERC20(tokenOut).balanceOf(recipient) - beforeOut;
        require(amountOut != 0, "zero output");
    }
}
