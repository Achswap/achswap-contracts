// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IMetricFactory {
    function idxToPool(uint256 idx) external view returns (address);
}

struct MetricPoolImmutables {
    address factory;
    address token0;
    address token1;
    uint256 token0ScaleMultiplier;
    uint256 token1ScaleMultiplier;
    uint256 initialScaledToken0PerShareE18;
    uint256 initialScaledToken1PerShareE18;
    uint256 minimalOperationalLiquidity;
    address immutablePriceProvider;
    int256 lowestBin;
    int256 highestBin;
    address extension1;
    address extension2;
    address extension3;
    address extension4;
    address extension5;
    address extension6;
    address extension7;
    uint256 beforeAddLiquidityOrder;
    uint256 afterAddLiquidityOrder;
    uint256 beforeRemoveLiquidityOrder;
    uint256 afterRemoveLiquidityOrder;
    uint256 beforeSwapOrder;
    uint256 afterSwapOrder;
}

interface IMetricPool {
    function getImmutables() external view returns (MetricPoolImmutables memory);
    function swap(
        address recipient,
        bool zeroForOne,
        int128 amountSpecified,
        uint128 priceLimitX64,
        bytes calldata callbackData,
        bytes calldata extensionData
    ) external returns (int128 amount0Delta, int128 amount1Delta);
}

/// @title AchMetricAdapterBase (Adapter ID 21)
/// @notice Permissionless exact-input swaps on Metric OMM pools resolved via `factory.idxToPool(poolIdx)` on Base.
/// @dev Verified live on Base Mainnet (`0x2a53833cc95548cf52c7b159110e22d3a9018f32` / `0xe7a490d1...`):
///      - `getImmutables()` (`0xbcdb4dad`) returns 24-word `MetricPoolImmutables` (`word[0] = factory`,
///        `word[1] = token0`, `word[2] = token1`; `token0` is NOT required to be `< token1`).
///      - `swap(...)` (`0xe24f0884`): `amountSpecified > 0` is exact-in; `priceLimitX64` is a floor when
///        `zeroForOne` (default `0`) and a cap when `!zeroForOne` (default `type(uint128).max`, since `0`
///        prevents buys).
///      - `metricOmmSwapCallback(int256,int256,bytes)` (`0xc3251075`): positive delta is owed to pool,
///        negative delta was sent to `recipient`.
///      - Payload: 4 bytes (`uint32 poolIdx`) or 20 bytes (`4B uint32 poolIdx | 16B uint128 priceLimitX64`).
contract AchMetricAdapterBase is RouteAdapterBase {
    bytes32 private constant CTX_LOCK = keccak256("achswap.base.metric.ctx.lock");
    bytes32 private constant CTX_POOL = keccak256("achswap.base.metric.ctx.pool");
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.base.metric.ctx.tokenIn"); // tokenIn | (zeroForOne << 160)
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.base.metric.ctx.amount");

    IMetricFactory public immutable factory;

    error InvalidDependency();
    error ActiveCallback();
    error MissingCallback();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error PoolNotFound();
    error InvalidPool();
    error InvalidCallbackSender();
    error PartialFill();

    constructor(address executor_, address factory_) RouteAdapterBase(executor_) {
        if (factory_ == address(0) || factory_.code.length == 0 || factory_ == executor_ || factory_ == address(this)) {
            revert InvalidDependency();
        }
        factory = IMetricFactory(factory_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_LOCK) != 0 || _tload(CTX_POOL) != 0) revert ActiveCallback();
        if (amountIn == 0 || amountIn > uint256(uint128(type(int128).max))) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();

        uint32 poolIdx;
        uint128 limit;
        if (data.length == 4) {
            poolIdx = uint32(bytes4(data[:4]));
        } else if (data.length == 20) {
            poolIdx = uint32(bytes4(data[:4]));
            limit = uint128(bytes16(data[4:20]));
        } else {
            revert InvalidPayload();
        }
        if (poolIdx == 0) revert InvalidPayload();

        address pool = factory.idxToPool(uint256(poolIdx));
        if (pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)) {
            revert PoolNotFound();
        }

        MetricPoolImmutables memory imm = IMetricPool(pool).getImmutables();
        if (imm.factory != address(factory)) revert InvalidPool();

        bool zeroForOne;
        if (tokenIn == imm.token0 && tokenOut == imm.token1) {
            zeroForOne = true;
        } else if (tokenIn == imm.token1 && tokenOut == imm.token0) {
            zeroForOne = false;
        } else {
            revert InvalidTokens();
        }

        if (limit == 0 && !zeroForOne) {
            limit = type(uint128).max;
        }

        _tstore(CTX_LOCK, 1);
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)) | (zeroForOne ? uint256(1) << 160 : 0));
        _tstore(CTX_AMOUNT, amountIn);

        (int128 d0, int128 d1) = IMetricPool(pool).swap(executor, zeroForOne, int128(int256(amountIn)), limit, "", "");

        if (_tload(CTX_POOL) != 0) revert MissingCallback();

        int128 retOwed = zeroForOne ? d0 : d1;
        int128 retReceived = zeroForOne ? d1 : d0;
        if (retOwed != int128(int256(amountIn)) || retReceived >= 0) revert PartialFill();

        _tstore(CTX_LOCK, 0);
    }

    function metricOmmSwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address pool = address(uint160(_tload(CTX_POOL)));
        if (pool == address(0) || msg.sender != pool) revert InvalidCallbackSender();

        uint256 packedTokenDir = _tload(CTX_TOKEN_IN);
        address tokenIn = address(uint160(packedTokenDir));
        bool zeroForOne = (packedTokenDir >> 160) == 1;
        uint256 expectedAmount = _tload(CTX_AMOUNT);

        int256 owed = zeroForOne ? amount0Delta : amount1Delta;
        int256 received = zeroForOne ? amount1Delta : amount0Delta;
        if (owed <= 0 || uint256(owed) != expectedAmount || received >= 0) revert PartialFill();

        _tstore(CTX_POOL, 0);
        _tstore(CTX_TOKEN_IN, 0);
        _tstore(CTX_AMOUNT, 0);

        _pay(tokenIn, pool, expectedAmount);
    }
}
