// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterV3Base} from "./RouteAdapterV3Base.sol";

interface ILunyaPoolFactoryV3 {
    function getPool(address tokenA, address tokenB, uint8 poolType) external view returns (address);
}

interface ILunyaPoolV3 {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external returns (int256 amount0, int256 amount1);
}

/// @notice Direct exact-input swaps on Lunya pools (Arc) for AchRouteExecutorV3.
/// @dev Accepts ultra-compact 1-byte (`1B uint8 poolType` using immutable `factory`), 21-byte (`20B factory | 1B poolType`),
///      or 64-byte ABI-encoded `(address, uint8)` payloads.
contract AchLunyaPoolAdapterV3 is RouteAdapterV3Base {
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    uint8 public constant MAX_POOL_TYPE = 2; // concentrated, constant product, stable

    bytes32 private constant CTX_POOL = keccak256("achswap.lunya3.ctx.pool");
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.lunya3.ctx.tokenIn"); // tokenIn | zeroForOne << 160
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.lunya3.ctx.amount");

    address public immutable factory;
    bytes4 public immutable callbackSelector;

    error InvalidFactory();
    error InvalidSelector();
    error InvalidPayload();
    error InvalidAmount();
    error ActiveCallback();
    error PoolNotFound();
    error MissingCallback();
    error CallbackSender();
    error CallbackSelector();
    error CallbackData();
    error PartialFill();

    constructor(address executor_, address factory_, bytes4 callbackSelector_) RouteAdapterV3Base(executor_) {
        if (factory_.code.length == 0) revert InvalidFactory();
        if (callbackSelector_ == bytes4(0)) revert InvalidSelector();
        factory = factory_;
        callbackSelector = callbackSelector_;
    }

    /// @notice The pool a payload resolves to, or zero when it names another factory or invalid type.
    function poolFor(address tokenA, address tokenB, address factory_, uint8 poolType) public view returns (address) {
        if (factory_ != factory || poolType > MAX_POOL_TYPE) return address(0);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return ILunyaPoolFactoryV3(factory).getPool(token0, token1, poolType);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert InvalidAmount();
        if (_tload(CTX_POOL) != 0) revert ActiveCallback();

        address factory_;
        uint8 poolType;
        if (data.length == 1) {
            factory_ = factory;
            poolType = uint8(data[0]);
        } else if (data.length == 21) {
            factory_ = address(bytes20(data[0:20]));
            poolType = uint8(data[20]);
        } else if (data.length == 64) {
            (factory_, poolType) = abi.decode(data, (address, uint8));
        } else {
            revert InvalidPayload();
        }

        address pool = poolFor(tokenIn, tokenOut, factory_, poolType);
        if (pool == address(0)) revert PoolNotFound();

        bool zeroForOne = tokenIn < tokenOut;
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)) | (zeroForOne ? 1 << 160 : 0));
        _tstore(CTX_AMOUNT, amountIn);

        ILunyaPoolV3(pool).swap(
            executor, zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, ""
        );
        if (_tload(CTX_POOL) != 0) revert MissingCallback();
    }

    /// @dev Lunya's swap callback: (int256 amount0Delta, int256 amount1Delta, bytes).
    fallback() external {
        address pool = address(uint160(_tload(CTX_POOL)));
        if (pool == address(0) || msg.sender != pool) revert CallbackSender();
        if (msg.sig != callbackSelector) revert CallbackSelector();
        if (msg.data.length < 68) revert CallbackData();

        (int256 amount0Delta, int256 amount1Delta) = abi.decode(msg.data[4:68], (int256, int256));
        uint256 context = _tload(CTX_TOKEN_IN);
        bool zeroForOne = context >> 160 == 1;
        uint256 amountIn = _tload(CTX_AMOUNT);
        int256 owed = zeroForOne ? amount0Delta : amount1Delta;
        int256 paidOut = zeroForOne ? amount1Delta : amount0Delta;
        if (owed != int256(amountIn) || paidOut >= 0) revert PartialFill();

        _tstore(CTX_POOL, 0);
        _pay(address(uint160(context)), pool, amountIn);
    }
}
