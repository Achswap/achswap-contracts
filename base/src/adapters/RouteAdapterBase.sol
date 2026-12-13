// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

interface IRouteExecutorPayerBase {
    function pay(address token, address to, uint256 amount) external;
}

/// @title RouteAdapterBase
/// @notice Exact-input execution base for AchRouteExecutorBase adapters.
/// @dev Adapters never hold user funds between swaps; inputs are pulled directly to pools (or to the adapter
///      for native ETH unwrapping) via `executor.pay(...)`, and outputs are measured strictly by the executor.
abstract contract RouteAdapterBase {
    address public immutable executor;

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
        IRouteExecutorPayerBase(executor).pay(token, to, amount);
    }

    function _tstore(bytes32 slot, uint256 value) internal {
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }

    function _tload(bytes32 slot) internal view returns (uint256 value) {
        assembly ("memory-safe") {
            value := tload(slot)
        }
    }
}
