// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

interface IRouteExecutorPayer {
    function pay(address token, address to, uint256 amount) external;
}

/// @notice Exact-input execution for AchRouteExecutorV2. An adapter never holds the input: the executor pays the pool
///         (or the adapter itself, where a protocol pulls from its caller) when the adapter asks, inside the step, and
///         checks that the step spent all of it. Output goes to the executor, which measures it. Adapters never
///         discover routes or charge fees.
abstract contract RouteAdapterV2Base {
    address public immutable executor;

    constructor(address executor_) {
        require(executor_ != address(0), "zero executor");
        executor = executor_;
    }

    modifier onlyExecutor() {
        require(msg.sender == executor, "not executor");
        _;
    }

    function _pay(address token, address to, uint256 amount) internal {
        IRouteExecutorPayer(executor).pay(token, to, amount);
    }

    function _tstore(bytes32 slot, uint256 value) internal {
        assembly ("memory-safe") { tstore(slot, value) }
    }

    function _tload(bytes32 slot) internal view returns (uint256 value) {
        assembly ("memory-safe") { value := tload(slot) }
    }
}
