// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./AchV3Adapter.sol";
import "./AchV3NativeTokenAdapter.sol";

/**
 * @notice V3 adapter for Uniswap SwapRouter02-compatible deployments. Router02
 *         omits the deadline member used by the original V3 SwapRouter structs.
 *         The outer AchExecutionRouter still enforces the user's deadline.
 */
contract AchV3Router02Adapter is AchV3Adapter {
    constructor(address _router, address _factory, address _quoter, address _wusdc)
        AchV3Adapter(_router, _factory, _quoter, _wusdc)
    {}

    function routerModel() external pure override returns (uint8) { return 2; }

    function _routerExactInputSingle(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        address recipient,
        uint256 amountIn
    ) internal override returns (uint256 amountOut) {
        amountOut = IV3Router02(router).exactInputSingle(IV3Router02.ExactInputSingleParams(
            tokenIn, tokenOut, fee, recipient, amountIn, 0, 0
        ));
    }

    function _routerExactInput(bytes memory path, address recipient, uint256 amountIn)
        internal override returns (uint256 amountOut)
    {
        amountOut = IV3Router02(router).exactInput(IV3Router02.ExactInputParams(
            path, recipient, amountIn, 0
        ));
    }
}

/**
 * @notice SwapRouter02 variant for Arc's canonical 0x3600... native-USDC
 *         interface. The 0xffff...fffe native event emitter is never used as a
 *         token address.
 */
contract AchV3Router02NativeTokenAdapter is AchV3NativeTokenAdapter {
    constructor(
        address _router,
        address _factory,
        address _quoter,
        address _nativeToken,
        uint256 _nativeScale
    ) AchV3NativeTokenAdapter(_router, _factory, _quoter, _nativeToken, _nativeScale) {}

    function routerModel() external pure override returns (uint8) { return 2; }

    function _routerExactInputSingle(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        address recipient,
        uint256 amountIn
    ) internal override returns (uint256 amountOut) {
        amountOut = IV3Router02(router).exactInputSingle(IV3Router02.ExactInputSingleParams(
            tokenIn, tokenOut, fee, recipient, amountIn, 0, 0
        ));
    }

    function _routerExactInput(bytes memory path, address recipient, uint256 amountIn)
        internal override returns (uint256 amountOut)
    {
        amountOut = IV3Router02(router).exactInput(IV3Router02.ExactInputParams(
            path, recipient, amountIn, 0
        ));
    }
}
