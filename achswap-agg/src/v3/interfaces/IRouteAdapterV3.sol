// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

/// @notice Route execution interface called by AchRouteExecutorV3 on registered adapters.
interface IRouteAdapterV3 {
    function executor() external view returns (address);
    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external;
}

/// @notice Bounded payment callback interface exposed by AchRouteExecutorV3 to the active step's adapter.
interface IRouteExecutorPayerV3 {
    function pay(address token, address to, uint256 amount) external;
}
