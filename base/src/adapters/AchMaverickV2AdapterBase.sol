// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IMaverickV2Factory {
    function isFactoryPool(address pool) external view returns (bool);
}

interface IMaverickV2Pool {
    struct SwapParams {
        uint256 amount;
        bool tokenAIn;
        bool exactOutput;
        int32 tickLimit;
    }

    function tokenA() external view returns (address);
    function tokenB() external view returns (address);
    function swap(address recipient, SwapParams calldata params, bytes calldata data)
        external
        returns (uint256 amountIn, uint256 amountOut);
}

interface IMaverickV2SwapCallback {
    function maverickV2SwapCallback(address tokenIn, uint256 amountIn, uint256 amountOut, bytes calldata data)
        external;
}

/// @title AchMaverickV2AdapterBase (Adapter ID 15)
/// @notice Direct exact-input callback swaps on Maverick V2 pools verified on-chain via `isFactoryPool`
///         on Base Mainnet.
/// @dev Accepts compact 20-byte payload (`20B pool`, using extreme `tickLimit`) or 24-byte payload
///      (`20B pool | 4B int32 tickLimit`). Enforces EIP-1153 transient callback lock, exact full-fill
///      consumption (`amtIn == amountIn`), and zero-approval callback settlement.
contract AchMaverickV2AdapterBase is RouteAdapterBase, IMaverickV2SwapCallback {
    bytes32 private constant CTX_SWAP = keccak256("achswap.base.maverickv2.ctx.swap");
    bytes32 private constant CTX_POOL = keccak256("achswap.base.maverickv2.ctx.pool");
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.base.maverickv2.ctx.tokenIn");
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.base.maverickv2.ctx.amount");

    IMaverickV2Factory public immutable factory;

    error InvalidDependency();
    error InvalidPayload();
    error InvalidAmount();
    error PoolNotFound();
    error InvalidTokens();
    error ActiveCallback();
    error MissingCallback();
    error InvalidCallbackSender();
    error InvalidCallbackData();
    error PartialFill();
    error ZeroOutput();

    constructor(address executor_, address factory_) RouteAdapterBase(executor_) {
        if (factory_ == address(0) || factory_.code.length == 0 || factory_ == executor_ || factory_ == address(this)) {
            revert InvalidDependency();
        }
        factory = IMaverickV2Factory(factory_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0 || _tload(CTX_POOL) != 0) revert ActiveCallback();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0)) revert InvalidTokens();
        if (data.length != 20 && data.length != 24) revert InvalidPayload();

        address pool = address(bytes20(data[:20]));
        if (
            pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)
                || !factory.isFactoryPool(pool)
        ) revert PoolNotFound();

        address tokenA = IMaverickV2Pool(pool).tokenA();
        address tokenB = IMaverickV2Pool(pool).tokenB();
        bool tokenAIn;
        if (tokenIn == tokenA && tokenOut == tokenB) {
            tokenAIn = true;
        } else if (tokenIn == tokenB && tokenOut == tokenA) {
            tokenAIn = false;
        } else {
            revert InvalidTokens();
        }

        int32 tickLimit =
            data.length == 24 ? int32(uint32(bytes4(data[20:24]))) : (tokenAIn ? type(int32).max : type(int32).min);

        _tstore(CTX_SWAP, 1);
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)));
        _tstore(CTX_AMOUNT, amountIn);

        (uint256 amtIn, uint256 amtOut) = IMaverickV2Pool(pool).swap(
            executor, IMaverickV2Pool.SwapParams(amountIn, tokenAIn, false, tickLimit), hex"01"
        );
        if (_tload(CTX_POOL) != 0) revert MissingCallback();
        if (amtIn != amountIn) revert PartialFill();
        if (amtOut == 0) revert ZeroOutput();
        _tstore(CTX_SWAP, 0);
    }

    function maverickV2SwapCallback(address cbTokenIn, uint256 cbAmountIn, uint256 cbAmountOut, bytes calldata)
        external
        override
    {
        address expectedPool = address(uint160(_tload(CTX_POOL)));
        if (expectedPool == address(0) || msg.sender != expectedPool) revert InvalidCallbackSender();
        if (cbTokenIn != address(uint160(_tload(CTX_TOKEN_IN)))) revert InvalidCallbackData();
        if (cbAmountIn != _tload(CTX_AMOUNT)) revert PartialFill();
        if (cbAmountOut == 0) revert ZeroOutput();

        _tstore(CTX_POOL, 0);
        _tstore(CTX_TOKEN_IN, 0);
        _tstore(CTX_AMOUNT, 0);
        _pay(cbTokenIn, msg.sender, cbAmountIn);
    }
}
