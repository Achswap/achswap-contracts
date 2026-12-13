// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IWooPPV2 {
    function swap(
        address fromToken,
        address toToken,
        uint256 fromAmount,
        uint256 minToAmount,
        address to,
        address rebateTo
    ) external returns (uint256 realToAmount);
}

/// @title AchWooFiV2AdapterBase (Adapter ID 13)
/// @notice Direct exact-input push swaps on WOOFi V2.2 (`WooPPV2`) on Base Mainnet.
/// @dev Accepts exact 0-byte payload. Pushes `amountIn` directly from `executor` to `wooPP` with zero approvals
///      and enforces an EIP-1153 transient reentrancy lock.
contract AchWooFiV2AdapterBase is RouteAdapterBase {
    bytes32 private constant CTX_SWAP = keccak256("achswap.base.woofiv2.ctx.swap");

    IWooPPV2 public immutable wooPP;

    error InvalidDependency();
    error InvalidPayload();
    error InvalidSwap();
    error ActiveSwap();
    error ZeroOutput();

    constructor(address executor_, address wooPP_) RouteAdapterBase(executor_) {
        if (wooPP_ == address(0) || wooPP_.code.length == 0 || wooPP_ == executor_ || wooPP_ == address(this)) {
            revert InvalidDependency();
        }
        wooPP = IWooPPV2(wooPP_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (data.length != 0) revert InvalidPayload();
        if (tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0) || amountIn == 0) {
            revert InvalidSwap();
        }

        _tstore(CTX_SWAP, 1);
        _pay(tokenIn, address(wooPP), amountIn);
        uint256 out = wooPP.swap(tokenIn, tokenOut, amountIn, 1, executor, address(0));
        if (out == 0) revert ZeroOutput();
        _tstore(CTX_SWAP, 0);
    }
}
