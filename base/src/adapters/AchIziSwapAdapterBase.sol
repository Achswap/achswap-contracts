// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IiZiSwapFactoryBase {
    function pool(address tokenX, address tokenY, uint24 fee) external view returns (address);
}

interface IiZiSwapPoolBase {
    function swapX2Y(address recipient, uint128 amount, int24 lowPt, bytes calldata data)
        external
        returns (uint256 amountX, uint256 amountY);
    function swapY2X(address recipient, uint128 amount, int24 highPt, bytes calldata data)
        external
        returns (uint256 amountX, uint256 amountY);
}

/// @title AchIziSwapAdapterBase (Adapter ID 23)
/// @notice Direct exact-input swaps on iZiSwap DL-AMM pools on Base Mainnet.
/// @dev Resolves pools exclusively via the immutable `iZiSwapFactory.pool(tokenX, tokenY, fee)`.
///      Accepts compact 3-byte payload (`uint24 fee`) or 6-byte payload (`uint24 fee | int24 pointLimit`).
///      EIP-1153 transient swap context enforces direction-pinned single callback from the verified pool
///      and tolerates strictly bounded discrete-point rounding dust (<= 1 bps or 1 wei) while rejecting
///      any real partial fill.
contract AchIziSwapAdapterBase is RouteAdapterBase {
    int24 private constant LEFT_MOST_PT = -800000;
    int24 private constant RIGHT_MOST_PT = 800000;

    bytes32 private constant CTX_LOCK = keccak256("achswap.base.iziswap.ctx.lock");
    bytes32 private constant CTX_POOL = keccak256("achswap.base.iziswap.ctx.pool");
    bytes32 private constant CTX_TOKEN_DIR = keccak256("achswap.base.iziswap.ctx.tokenDir"); // tokenIn | (x2y << 160)
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.base.iziswap.ctx.amount");
    bytes32 private constant CTX_OWED = keccak256("achswap.base.iziswap.ctx.owed");

    IiZiSwapFactoryBase public immutable factory;

    error InvalidDependency();
    error ActiveCallback();
    error MissingCallback();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error InvalidPointLimit();
    error PoolNotFound();
    error InvalidCallbackSender();
    error InvalidCallbackDirection();
    error PartialFill();

    constructor(address executor_, address factory_) RouteAdapterBase(executor_) {
        if (factory_ == address(0) || factory_.code.length == 0 || factory_ == executor_ || factory_ == address(this)) {
            revert InvalidDependency();
        }
        factory = IiZiSwapFactoryBase(factory_);
    }

    function poolFor(address tokenA, address tokenB, uint24 fee) external view returns (address) {
        if (tokenA == address(0) || tokenB == address(0) || tokenA == tokenB || fee == 0 || fee >= 1_000_000) {
            return address(0);
        }
        (address tokenX, address tokenY) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return factory.pool(tokenX, tokenY, fee);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_LOCK) != 0 || _tload(CTX_POOL) != 0) revert ActiveCallback();
        if (amountIn == 0 || amountIn > type(uint128).max) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();

        uint24 fee;
        bool hasLimit;
        int24 pointLimit;
        if (data.length == 3) {
            fee = uint24(bytes3(data[:3]));
        } else if (data.length == 6) {
            fee = uint24(bytes3(data[:3]));
            pointLimit = int24(uint24(bytes3(data[3:6])));
            if (pointLimit < LEFT_MOST_PT || pointLimit > RIGHT_MOST_PT) revert InvalidPointLimit();
            hasLimit = true;
        } else {
            revert InvalidPayload();
        }
        if (fee == 0 || fee >= 1_000_000) revert InvalidPayload();

        bool x2y = tokenIn < tokenOut;
        (address tokenX, address tokenY) = x2y ? (tokenIn, tokenOut) : (tokenOut, tokenIn);
        address pool = factory.pool(tokenX, tokenY, fee);
        if (pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)) {
            revert PoolNotFound();
        }

        _tstore(CTX_LOCK, 1);
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_TOKEN_DIR, uint256(uint160(tokenIn)) | (x2y ? uint256(1) << 160 : 0));
        _tstore(CTX_AMOUNT, amountIn);
        _tstore(CTX_OWED, 0);

        uint256 amountX;
        uint256 amountY;
        if (x2y) {
            int24 lowPt = hasLimit ? pointLimit : LEFT_MOST_PT;
            (amountX, amountY) = IiZiSwapPoolBase(pool).swapX2Y(executor, uint128(amountIn), lowPt, "");
        } else {
            int24 highPt = hasLimit ? pointLimit : RIGHT_MOST_PT;
            (amountX, amountY) = IiZiSwapPoolBase(pool).swapY2X(executor, uint128(amountIn), highPt, "");
        }

        if (_tload(CTX_POOL) != 0) revert MissingCallback();
        uint256 settledOwed = _tload(CTX_OWED);
        _tstore(CTX_OWED, 0);

        uint256 consumed = x2y ? amountX : amountY;
        uint256 received = x2y ? amountY : amountX;
        if (settledOwed == 0 || consumed != settledOwed || received == 0) revert PartialFill();

        _tstore(CTX_LOCK, 0);
    }

    function swapX2YCallback(uint256 x, uint256 y, bytes calldata) external {
        _handleCallback(true, x, y);
    }

    function swapY2XCallback(uint256 x, uint256 y, bytes calldata) external {
        _handleCallback(false, y, x);
    }

    function _handleCallback(bool isX2Y, uint256 owed, uint256 received) private {
        address pool = address(uint160(_tload(CTX_POOL)));
        if (pool == address(0) || msg.sender != pool) revert InvalidCallbackSender();

        uint256 packed = _tload(CTX_TOKEN_DIR);
        bool expectedX2Y = (packed >> 160) == 1;
        if (isX2Y != expectedX2Y) revert InvalidCallbackDirection();

        address tokenIn = address(uint160(packed));
        uint256 expectedAmount = _tload(CTX_AMOUNT);
        if (owed == 0 || owed > expectedAmount || received == 0) revert PartialFill();
        // iZiSwap discrete-point math floors liquidity and can leave tiny rounding dust (e.g., <= ~26k wei on WETH/USDC).
        // Reject any real partial fill exceeding 1 bps (0.01%) while allowing 1 wei rounding on dust-sized swaps.
        uint256 diff = expectedAmount - owed;
        if (diff > 1 && diff * 10_000 > expectedAmount) revert PartialFill();

        _tstore(CTX_POOL, 0);
        _tstore(CTX_TOKEN_DIR, 0);
        _tstore(CTX_AMOUNT, 0);
        _tstore(CTX_OWED, owed);

        // Pay full expectedAmount so executor PAY_LEFT reaches 0; iZiSwapPool requires balance >= bx + owed.
        _pay(tokenIn, pool, expectedAmount);
    }
}
