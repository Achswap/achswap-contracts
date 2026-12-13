// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IRouteAdapterV3, IRouteExecutorPayerV3} from "./interfaces/IRouteAdapterV3.sol";

/// @notice Exact-input execution base for AchRouteExecutorV3 adapters.
/// @dev An adapter never holds input balances across transactions: the executor pays the pool (or the adapter itself,
///      when a downstream router pulls from its caller) via `pay` during the active step and enforces full consumption.
abstract contract RouteAdapterV3Base is IRouteAdapterV3 {
    address public immutable override executor;

    error ZeroExecutor();
    error NotExecutor();

    constructor(address executor_) {
        if (executor_ == address(0)) revert ZeroExecutor();
        executor = executor_;
    }

    modifier onlyExecutor() {
        if (msg.sender != executor) revert NotExecutor();
        _;
    }

    function _pay(address token, address to, uint256 amount) internal {
        IRouteExecutorPayerV3(executor).pay(token, to, amount);
    }

    function _tstore(bytes32 slot, uint256 value) internal {
        assembly ("memory-safe") { tstore(slot, value) }
    }

    function _tload(bytes32 slot) internal view returns (uint256 value) {
        assembly ("memory-safe") { value := tload(slot) }
    }
}
