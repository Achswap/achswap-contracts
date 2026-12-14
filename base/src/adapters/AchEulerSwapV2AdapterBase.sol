// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IEulerSwapFactoryBase {
    function deployedPools(address pool) external view returns (bool);
}

interface IEulerSwapPoolBase {
    function getAssets() external view returns (address asset0, address asset1);
    function computeQuote(address tokenIn, address tokenOut, uint256 amount, bool exactIn)
        external
        view
        returns (uint256);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title AchEulerSwapV2AdapterBase (Adapter ID 24)
/// @notice Direct exact-input swaps on EulerSwap V2 pools verified via immutable `EulerSwapFactory.deployedPools`.
/// @dev Accepts compact 20-byte payload (`address pool`) or legacy 32-byte ABI-encoded `address pool`.
///      Zero-approval PUSH flow: computes exact output on-chain via `computeQuote(tokenIn, tokenOut, amountIn, true)`,
///      pushes `amountIn` directly from the executor to the pool, and invokes `swap(amount0Out, amount1Out, executor, "")`
///      without callbacks. Verifies exact output delivery and zero stranded input on the pool.
contract AchEulerSwapV2AdapterBase is RouteAdapterBase {
    bytes32 private constant CTX_SWAP = keccak256("achswap.base.eulerswap.ctx.swap");

    IEulerSwapFactoryBase public immutable factory;

    error InvalidDependency();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error PoolNotFound();
    error ZeroOutput();
    error OutputShortfall();
    error LeftoverInput();

    constructor(address executor_, address factory_) RouteAdapterBase(executor_) {
        if (factory_ == address(0) || factory_.code.length == 0 || factory_ == executor_ || factory_ == address(this)) {
            revert InvalidDependency();
        }
        factory = IEulerSwapFactoryBase(factory_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0 || amountIn > type(uint112).max) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();

        address pool;
        if (data.length == 20) {
            pool = address(bytes20(data[:20]));
        } else if (data.length == 32) {
            pool = abi.decode(data, (address));
        } else {
            revert InvalidPayload();
        }

        if (
            pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)
                || !factory.deployedPools(pool)
        ) {
            revert PoolNotFound();
        }

        (address asset0, address asset1) = IEulerSwapPoolBase(pool).getAssets();
        bool zeroForOne;
        if (tokenIn == asset0 && tokenOut == asset1) {
            zeroForOne = true;
        } else if (tokenIn == asset1 && tokenOut == asset0) {
            zeroForOne = false;
        } else {
            revert InvalidTokens();
        }

        uint256 amountOut = IEulerSwapPoolBase(pool).computeQuote(tokenIn, tokenOut, amountIn, true);
        if (amountOut == 0 || amountOut > type(uint112).max) revert ZeroOutput();

        _tstore(CTX_SWAP, 1);

        uint256 beforePoolIn = IERC20(tokenIn).balanceOf(pool);
        uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);

        _pay(tokenIn, pool, amountIn);
        IEulerSwapPoolBase(pool).swap(zeroForOne ? 0 : amountOut, zeroForOne ? amountOut : 0, executor, "");

        if (IERC20(tokenOut).balanceOf(executor) < beforeOut + amountOut) revert OutputShortfall();
        if (IERC20(tokenIn).balanceOf(pool) > beforePoolIn) revert LeftoverInput();

        _tstore(CTX_SWAP, 0);
    }
}
