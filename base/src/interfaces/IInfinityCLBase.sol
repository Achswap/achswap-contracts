// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Currency, BalanceDelta} from "./ISharedBase.sol";

/// @dev PancakeSwap Infinity CL six-word pool key.
struct InfinityCLPoolKey {
    Currency currency0;
    Currency currency1;
    address hooks;
    address poolManager;
    uint24 fee;
    bytes32 parameters;
}

interface IInfinityCLManager {
    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function vault() external view returns (address);
    function swap(InfinityCLPoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (BalanceDelta);
}

interface IInfinityVault {
    function lock(bytes calldata data) external returns (bytes memory);
    function sync(Currency currency) external;
    function settle() external payable returns (uint256 paid);
    function take(Currency currency, address to, uint256 amount) external;
    function currencyDelta(address settler, Currency currency) external view returns (int256);
}

interface IInfinityLockCallback {
    function lockAcquired(bytes calldata data) external returns (bytes memory);
}
