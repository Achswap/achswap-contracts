// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IFeeKeyedPoolFactoryBase {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface ISpacingKeyedPoolFactoryBase {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface IConcentratedPoolBase {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @title AchV3PoolAdapterBase (Adapter ID 3)
/// @notice Direct exact-input swaps on Uniswap V3, Aerodrome Slipstream, Pancake V3, and CL forks on Base.
/// @dev Accepts compact 23-byte packed payload (`20B factory | 3B int24 key`) or legacy 64-byte ABI-encoded
///      `(address factory, int24 key)`. Transient swap context enforces single callback from the active pool
///      with matching factory callback selector and full input consumption.
contract AchV3PoolAdapterBase is RouteAdapterBase {
    uint8 public constant KEY_FEE = 1;
    uint8 public constant KEY_TICK_SPACING = 2;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    bytes32 private constant CTX_POOL = keccak256("achswap.base.v3pool.ctx.pool");
    bytes32 private constant CTX_SELECTOR = keccak256("achswap.base.v3pool.ctx.selector"); // selector | zeroForOne << 32
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.base.v3pool.ctx.tokenIn");
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.base.v3pool.ctx.amount");

    struct FactoryConfig {
        uint8 keyMode;
        bytes4 callbackSelector;
    }

    mapping(address => FactoryConfig) public factoryConfig;
    address[] private _factoryList;

    event FactoryConfigured(address indexed factory, uint8 keyMode, bytes4 callbackSelector);

    error InvalidConfigLength();
    error InvalidFactory();
    error InvalidKeyMode();
    error InvalidSelector();
    error DuplicateFactory();
    error InvalidPayload();
    error InvalidAmount();
    error PoolNotFound();
    error ActiveCallback();
    error MissingCallback();
    error InvalidCallbackSender();
    error InvalidCallbackSelector();
    error InvalidCallbackData();
    error PartialFill();

    constructor(
        address executor_,
        address[] memory factories_,
        uint8[] memory keyModes_,
        bytes4[] memory callbackSelectors_
    ) RouteAdapterBase(executor_) {
        uint256 len = factories_.length;
        if (len == 0 || len != keyModes_.length || len != callbackSelectors_.length) revert InvalidConfigLength();
        for (uint256 i; i < len; ++i) {
            address factory = factories_[i];
            if (factory.code.length == 0) revert InvalidFactory();
            uint8 mode = keyModes_[i];
            if (mode != KEY_FEE && mode != KEY_TICK_SPACING) revert InvalidKeyMode();
            bytes4 selector = callbackSelectors_[i];
            if (selector == bytes4(0)) revert InvalidSelector();
            if (factoryConfig[factory].keyMode != 0) revert DuplicateFactory();
            factoryConfig[factory] = FactoryConfig(mode, selector);
            _factoryList.push(factory);
            emit FactoryConfigured(factory, mode, selector);
        }
    }

    function factories() external view returns (address[] memory) {
        return _factoryList;
    }

    function poolFor(address tokenA, address tokenB, address factory, int24 key) public view returns (address) {
        return _poolFor(tokenA, tokenB, factory, key, factoryConfig[factory].keyMode);
    }

    function _poolFor(address tokenA, address tokenB, address factory, int24 key, uint8 keyMode)
        private
        view
        returns (address)
    {
        if (keyMode == 0 || key <= 0) return address(0);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        if (keyMode == KEY_FEE) {
            if (key >= 1_000_000) return address(0);
            return IFeeKeyedPoolFactoryBase(factory).getPool(token0, token1, uint24(key));
        }
        return ISpacingKeyedPoolFactoryBase(factory).getPool(token0, token1, key);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert InvalidAmount();
        if (_tload(CTX_POOL) != 0) revert ActiveCallback();

        address factory;
        int24 key;
        if (data.length == 23) {
            factory = address(bytes20(data[:20]));
            key = int24(uint24(bytes3(data[20:23])));
        } else if (data.length == 64) {
            (factory, key) = abi.decode(data, (address, int24));
        } else {
            revert InvalidPayload();
        }

        FactoryConfig memory config = factoryConfig[factory];
        address pool = _poolFor(tokenIn, tokenOut, factory, key, config.keyMode);
        if (pool == address(0)) revert PoolNotFound();

        bool zeroForOne = tokenIn < tokenOut;
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_SELECTOR, uint256(uint32(config.callbackSelector)) | (zeroForOne ? 1 << 32 : 0));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)));
        _tstore(CTX_AMOUNT, amountIn);

        IConcentratedPoolBase(pool).swap(
            executor, zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, ""
        );
        if (_tload(CTX_POOL) != 0) revert MissingCallback();
    }

    fallback() external {
        address pool = address(uint160(_tload(CTX_POOL)));
        if (pool == address(0) || msg.sender != pool) revert InvalidCallbackSender();
        uint256 context = _tload(CTX_SELECTOR);
        if (uint32(msg.sig) != uint32(context)) revert InvalidCallbackSelector();
        if (msg.data.length < 68) revert InvalidCallbackData();

        (int256 amount0Delta, int256 amount1Delta) = abi.decode(msg.data[4:68], (int256, int256));
        bool zeroForOne = context >> 32 == 1;
        uint256 amountIn = _tload(CTX_AMOUNT);
        int256 owed = zeroForOne ? amount0Delta : amount1Delta;
        int256 paidOut = zeroForOne ? amount1Delta : amount0Delta;
        if (owed != int256(amountIn) || paidOut >= 0) revert PartialFill();

        _tstore(CTX_POOL, 0);
        _pay(address(uint160(_tload(CTX_TOKEN_IN))), pool, amountIn);
    }
}
