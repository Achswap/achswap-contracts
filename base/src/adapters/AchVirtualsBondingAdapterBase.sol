// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IBondingBase {
    function buy(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline)
        external
        payable
        returns (bool);
    function sell(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline)
        external
        returns (bool);
}

interface IFFactoryBase {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

/// @title AchVirtualsBondingAdapterBase (Adapter ID 6)
/// @notice Exact-input trades on Virtuals launch bonding curves (V1, V2, V4) on Base Mainnet.
/// @dev Stores an immutable allow-list of `(bonding -> {fRouter, fFactory, assetToken})` configurations.
///      Payload is strictly 20 bytes (`address bonding`). Uses EIP-1153 transient reentrancy protection,
///      strict pair existence checks, zero-residual input checks, and approval reset to `0`.
contract AchVirtualsBondingAdapterBase is RouteAdapterBase {
    using SafeERC20 for IERC20;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.virtuals.bonding.ctx.swap");

    struct BondingSpec {
        address bonding;
        address fRouter;
        address fFactory;
        address assetToken;
    }

    struct BondingConfig {
        address fRouter;
        address fFactory;
        address assetToken;
    }

    mapping(address => BondingConfig) public bondingConfigs;
    address[] private _bondings;

    event BondingConfigured(
        address indexed bonding, address indexed fRouter, address indexed fFactory, address assetToken
    );

    error InvalidConfig();
    error DuplicateBonding();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidPayload();
    error UnknownBonding();
    error InvalidTokens();
    error PairNotFound();
    error SwapFailed();
    error PartialInput();
    error ZeroOutput();

    constructor(address executor_, BondingSpec[] memory specs) RouteAdapterBase(executor_) {
        uint256 len = specs.length;
        if (len == 0) revert InvalidConfig();
        for (uint256 i; i < len; ++i) {
            BondingSpec memory s = specs[i];
            if (
                s.bonding == address(0) || s.bonding.code.length == 0
                    || s.fRouter == address(0) || s.fRouter.code.length == 0
                    || s.fFactory == address(0) || s.fFactory.code.length == 0
                    || s.assetToken == address(0) || s.assetToken.code.length == 0
                    || s.bonding == executor_ || s.bonding == address(this)
                    || s.fRouter == executor_ || s.fRouter == address(this)
                    || s.fFactory == executor_ || s.fFactory == address(this)
                    || s.assetToken == executor_ || s.assetToken == address(this)
            ) revert InvalidConfig();
            if (bondingConfigs[s.bonding].fRouter != address(0)) revert DuplicateBonding();

            bondingConfigs[s.bonding] = BondingConfig({
                fRouter: s.fRouter,
                fFactory: s.fFactory,
                assetToken: s.assetToken
            });
            _bondings.push(s.bonding);
            emit BondingConfigured(s.bonding, s.fRouter, s.fFactory, s.assetToken);
        }
    }

    function bondingCount() external view returns (uint256) {
        return _bondings.length;
    }

    function bondingAt(uint256 index) external view returns (address) {
        return _bondings[index];
    }

    function pairFor(address bonding, address tokenIn, address tokenOut) public view returns (address) {
        BondingConfig memory cfg = bondingConfigs[bonding];
        if (cfg.fRouter == address(0) || tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0)) {
            return address(0);
        }
        address meme = tokenIn == cfg.assetToken ? tokenOut : tokenOut == cfg.assetToken ? tokenIn : address(0);
        if (meme == address(0)) return address(0);
        return IFFactoryBase(cfg.fFactory).getPair(meme, cfg.assetToken);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (data.length != 20) revert InvalidPayload();

        address bonding = address(bytes20(data));
        BondingConfig memory cfg = bondingConfigs[bonding];
        if (cfg.fRouter == address(0)) revert UnknownBonding();

        if (tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0)) revert InvalidTokens();
        bool isBuy = tokenIn == cfg.assetToken;
        if (!isBuy && tokenOut != cfg.assetToken) revert InvalidTokens();

        address meme = isBuy ? tokenOut : tokenIn;
        address pair = IFFactoryBase(cfg.fFactory).getPair(meme, cfg.assetToken);
        if (pair == address(0) || pair.code.length == 0) revert PairNotFound();

        _tstore(CTX_SWAP, 1);

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 beforeOut = IERC20(tokenOut).balanceOf(address(this));
        _pay(tokenIn, address(this), amountIn);

        IERC20(tokenIn).forceApprove(cfg.fRouter, amountIn);
        bool ok = isBuy
            ? IBondingBase(bonding).buy(amountIn, meme, 1, block.timestamp)
            : IBondingBase(bonding).sell(amountIn, meme, 1, block.timestamp);
        IERC20(tokenIn).forceApprove(cfg.fRouter, 0);
        if (!ok) revert SwapFailed();

        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert PartialInput();
        uint256 afterOut = IERC20(tokenOut).balanceOf(address(this));
        if (afterOut <= beforeOut) revert ZeroOutput();
        uint256 out;
        unchecked {
            out = afterOut - beforeOut;
        }
        IERC20(tokenOut).safeTransfer(executor, out);

        _tstore(CTX_SWAP, 0);
    }
}
