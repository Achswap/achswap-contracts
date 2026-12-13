// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterV3Base} from "./RouteAdapterV3Base.sol";

interface IVirtualsBondingV3 {
    function buy(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline)
        external
        payable
        returns (bool);
    function sell(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline)
        external
        returns (bool);
}

interface IVirtualsFactoryV3 {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

/// @notice Exact-input trades on Virtuals launch curves for AchRouteExecutorV3.
/// @dev Accepts 0-byte (uses immutable `bonding`), 20-byte packed, or 32-byte ABI-encoded bonding address payload.
contract AchVirtualsBondingAdapterV3 is RouteAdapterV3Base {
    using SafeERC20 for IERC20;

    address public immutable bonding;
    address public immutable fRouter;
    address public immutable fFactory;
    address public immutable assetToken;

    error InvalidConfig();
    error InvalidPayload();
    error InvalidAmount();
    error PairNotFound();
    error PartialInput();
    error ZeroOutput();
    error SwapFailed();

    constructor(address executor_, address bonding_, address fRouter_, address fFactory_, address assetToken_)
        RouteAdapterV3Base(executor_)
    {
        if (
            bonding_.code.length == 0 || fRouter_.code.length == 0 || fFactory_.code.length == 0
                || assetToken_.code.length == 0
        ) {
            revert InvalidConfig();
        }
        bonding = bonding_;
        fRouter = fRouter_;
        fFactory = fFactory_;
        assetToken = assetToken_;
    }

    function pairFor(address tokenIn, address tokenOut) public view returns (address) {
        address token = tokenIn == assetToken ? tokenOut : tokenOut == assetToken ? tokenIn : address(0);
        if (token == address(0) || token == assetToken) return address(0);
        return IVirtualsFactoryV3(fFactory).getPair(token, assetToken);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (data.length == 20) {
            if (address(bytes20(data)) != bonding) revert InvalidPayload();
        } else if (data.length == 32) {
            if (abi.decode(data, (address)) != bonding) revert InvalidPayload();
        } else if (data.length != 0) {
            revert InvalidPayload();
        }
        if (amountIn == 0) revert InvalidAmount();
        if (pairFor(tokenIn, tokenOut) == address(0)) revert PairNotFound();

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 beforeOut = IERC20(tokenOut).balanceOf(address(this));
        _pay(tokenIn, address(this), amountIn);

        IERC20(tokenIn).forceApprove(fRouter, amountIn);
        bool ok = tokenIn == assetToken
            ? IVirtualsBondingV3(bonding).buy(amountIn, tokenOut, 0, block.timestamp)
            : IVirtualsBondingV3(bonding).sell(amountIn, tokenIn, 0, block.timestamp);
        if (!ok) revert SwapFailed();
        IERC20(tokenIn).forceApprove(fRouter, 0);

        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert PartialInput();
        uint256 afterOut = IERC20(tokenOut).balanceOf(address(this));
        if (afterOut <= beforeOut) revert ZeroOutput();
        uint256 amountOut;
        unchecked { amountOut = afterOut - beforeOut; }
        IERC20(tokenOut).safeTransfer(executor, amountOut);
    }
}
