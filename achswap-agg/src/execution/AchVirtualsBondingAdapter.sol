// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";

/// @dev Virtuals' Bonding contract (BondingV5 on Arc): the entry point its launch curves trade
///      through. Its router pulls the input from the caller and pays the caller.
interface IVirtualsBonding {
    function buy(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline) external payable returns (bool);
    function sell(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline) external returns (bool);
}

interface IVirtualsFactory {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

/// @notice Exact-input trades on Virtuals launch curves: buying a launch token with the asset
///         token (VIRTUAL) and selling it back into the asset token.
/// @dev Payload: abi.encode(address bonding). Every address is fixed at construction: the
///      Bonding contract (the only entry point launch curves trade through), the FRouter it uses
///      (which pulls the input from this adapter: the only spender ever approved, for exactly the
///      input, reset to zero afterwards), the FFactory whose pairs are the curves, and the asset
///      token. A token without a curve in that factory is refused before any call. Launch status,
///      graduation and taxes (1% per side, a decaying anti-sniper tax at launch) are the Bonding
///      contract's: a token that is not trading reverts there, and the executor's minimum on the
///      final output covers the rest.
contract AchVirtualsBondingAdapter is ExecutionAdapterBase {
    using SafeERC20 for IERC20;

    address public immutable bonding;
    address public immutable fRouter;
    address public immutable fFactory;
    address public immutable assetToken;

    constructor(address executor_, address bonding_, address fRouter_, address fFactory_, address assetToken_)
        ExecutionAdapterBase(executor_)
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

    /// @notice The curve a trade between these tokens goes through, or zero: one side must be the
    ///         asset token and the other a launch token with a curve in the configured factory.
    function pairFor(address tokenIn, address tokenOut) public view returns (address) {
        address token = tokenIn == assetToken ? tokenOut : tokenOut == assetToken ? tokenIn : address(0);
        if (token == address(0) || token == assetToken) return address(0);
        return IVirtualsFactory(fFactory).getPair(token, assetToken);
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable onlyExecutor nonReentrant returns (uint256 amountOut)
    {
        _validate(tokenIn, tokenOut, amountIn, recipient);
        _validateERC20(tokenIn, tokenOut);
        require(data.length == 32 && abi.decode(data, (address)) == bonding, "payload");
        address pair = pairFor(tokenIn, tokenOut);
        require(pair != address(0) && pair.code.length != 0, "pair");

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = IERC20(tokenOut).balanceOf(address(this));

        // The router pulls exactly the input (with the taxes it takes out of it) from this adapter.
        IERC20(tokenIn).forceApprove(fRouter, amountIn);
        if (tokenIn == assetToken) {
            IVirtualsBonding(bonding).buy(amountIn, tokenOut, 0, block.timestamp);
        } else {
            IVirtualsBonding(bonding).sell(amountIn, tokenIn, 0, block.timestamp);
        }
        IERC20(tokenIn).forceApprove(fRouter, 0);

        _requireConsumed(tokenIn, beforeIn, amountIn);
        amountOut = IERC20(tokenOut).balanceOf(address(this)) - beforeOut;
        require(amountOut != 0, "zero output");
        IERC20(tokenOut).safeTransfer(recipient, amountOut);
    }
}
