// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterV2Base} from "./RouteAdapterV2Base.sol";

/// @dev Virtuals' Bonding contract (BondingV5 on Arc): the entry point its launch curves trade through. Its router
///      pulls the input from the caller and pays the caller.
interface IVirtualsBondingV2 {
    function buy(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline) external payable returns (bool);
    function sell(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline) external returns (bool);
}

interface IVirtualsFactoryV2 {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

/// @notice Exact-input trades on Virtuals launch curves for AchRouteExecutorV2: buying a launch token with the asset
///         token (VIRTUAL) and selling it back into the asset token.
/// @dev Payload: abi.encode(address bonding), as AchVirtualsBondingAdapter, with the same fixed addresses: the Bonding
///      contract, the FRouter it uses (which pulls the input from this adapter: the only spender ever approved, for
///      exactly the input, reset to zero afterwards), the FFactory whose pairs are the curves, and the asset token.
///      Bonding pulls from its caller, so the executor pays the input to this adapter; the curve must take all of it,
///      and what it pays back goes on to the executor.
contract AchVirtualsBondingAdapterV2 is RouteAdapterV2Base {
    using SafeERC20 for IERC20;

    address public immutable bonding;
    address public immutable fRouter;
    address public immutable fFactory;
    address public immutable assetToken;

    constructor(address executor_, address bonding_, address fRouter_, address fFactory_, address assetToken_)
        RouteAdapterV2Base(executor_)
    {
        require(
            bonding_.code.length != 0 && fRouter_.code.length != 0 && fFactory_.code.length != 0
                && assetToken_.code.length != 0,
            "config"
        );
        bonding = bonding_;
        fRouter = fRouter_;
        fFactory = fFactory_;
        assetToken = assetToken_;
    }

    /// @notice The curve a trade between these tokens goes through, or zero: one side must be the asset token and the
    ///         other a launch token with a curve in the configured factory.
    function pairFor(address tokenIn, address tokenOut) public view returns (address) {
        address token = tokenIn == assetToken ? tokenOut : tokenOut == assetToken ? tokenIn : address(0);
        if (token == address(0) || token == assetToken) return address(0);
        return IVirtualsFactoryV2(fFactory).getPair(token, assetToken);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        require(data.length == 32 && abi.decode(data, (address)) == bonding, "payload");
        require(amountIn != 0, "amount");
        require(pairFor(tokenIn, tokenOut) != address(0), "pair");
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 beforeOut = IERC20(tokenOut).balanceOf(address(this));
        _pay(tokenIn, address(this), amountIn);
        // The router pulls exactly the input (with the taxes it takes out of it) from this adapter.
        IERC20(tokenIn).forceApprove(fRouter, amountIn);
        if (tokenIn == assetToken) {
            IVirtualsBondingV2(bonding).buy(amountIn, tokenOut, 0, block.timestamp);
        } else {
            IVirtualsBondingV2(bonding).sell(amountIn, tokenIn, 0, block.timestamp);
        }
        IERC20(tokenIn).forceApprove(fRouter, 0);
        require(IERC20(tokenIn).balanceOf(address(this)) == beforeIn, "partial input");
        uint256 amountOut = IERC20(tokenOut).balanceOf(address(this)) - beforeOut;
        require(amountOut != 0, "zero output");
        IERC20(tokenOut).safeTransfer(executor, amountOut);
    }
}
