// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterV3Base} from "./RouteAdapterV3Base.sol";

interface IFeeKeyedPoolFactoryV3 {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface ISpacingKeyedPoolFactoryV3 {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface IConcentratedPoolV3 {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external returns (int256 amount0, int256 amount1);
}

/// @notice Direct exact-input swaps on Uniswap-V3-style & Slipstream concentrated-liquidity pools for AchRouteExecutorV3.
/// @dev Accepts compact 23-byte packed payload (`20B factory | 3B int24 key`) or 64-byte ABI-encoded `(address, int24)`.
contract AchV3PoolAdapterV3 is RouteAdapterV3Base {
    uint8 public constant KEY_FEE = 1;
    uint8 public constant KEY_TICK_SPACING = 2;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    bytes32 private constant CTX_POOL = keccak256("achswap.v3pool3.ctx.pool");
    bytes32 private constant CTX_CONTEXT = keccak256("achswap.v3pool3.ctx.context"); // tokenIn | selector << 160 | zeroForOne << 192
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.v3pool3.ctx.amount");

    struct FactoryConfig {
        uint8 keyMode;
        bytes4 callbackSelector;
    }

    mapping(address => FactoryConfig) public factoryConfig;
    address[] private factoryList;

    error InvalidConfigLength();
    error InvalidFactory();
    error InvalidKeyMode();
    error InvalidSelector();
    error DuplicateFactory();
    error InvalidPayload();
    error InvalidAmount();
    error ActiveCallback();
    error PoolNotFound();
    error MissingCallback();
    error CallbackSender();
    error CallbackSelector();
    error CallbackData();
    error PartialFill();

    event FactoryConfigured(address indexed factory, uint8 keyMode, bytes4 callbackSelector);

    constructor(
        address executor_,
        address[] memory factories_,
        uint8[] memory keyModes,
        bytes4[] memory callbackSelectors
    ) RouteAdapterV3Base(executor_) {
        if (
            factories_.length == 0 || factories_.length != keyModes.length
                || factories_.length != callbackSelectors.length
        ) {
            revert InvalidConfigLength();
        }
        for (uint256 i; i < factories_.length;) {
            address factory = factories_[i];
            if (factory.code.length == 0) revert InvalidFactory();
            uint8 mode = keyModes[i];
            if (mode != KEY_FEE && mode != KEY_TICK_SPACING) revert InvalidKeyMode();
            bytes4 selector = callbackSelectors[i];
            if (selector == bytes4(0)) revert InvalidSelector();
            if (factoryConfig[factory].keyMode != 0) revert DuplicateFactory();
            factoryConfig[factory] = FactoryConfig(mode, selector);
            factoryList.push(factory);
            emit FactoryConfigured(factory, mode, selector);
            unchecked { ++i; }
        }
    }

    function factories() external view returns (address[] memory) {
        return factoryList;
    }

    /// @notice The pool a payload resolves to, or zero when the factory or key is invalid.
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
            return IFeeKeyedPoolFactoryV3(factory).getPool(token0, token1, uint24(key));
        }
        return ISpacingKeyedPoolFactoryV3(factory).getPool(token0, token1, key);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert InvalidAmount();
        if (_tload(CTX_POOL) != 0) revert ActiveCallback();

        address factory;
        int24 key;
        if (data.length == 23) {
            factory = address(bytes20(data[0:20]));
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
        _tstore(
            CTX_CONTEXT,
            uint256(uint160(tokenIn)) | (uint256(uint32(config.callbackSelector)) << 160)
                | (zeroForOne ? (uint256(1) << 192) : 0)
        );
        _tstore(CTX_AMOUNT, amountIn);

        IConcentratedPoolV3(pool).swap(
            executor, zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, ""
        );
        if (_tload(CTX_POOL) != 0) revert MissingCallback();
    }

    /// @dev Accepts the active factory's callback selector once from the active pool and pays exact input.
    fallback() external {
        address pool = address(uint160(_tload(CTX_POOL)));
        if (pool == address(0) || msg.sender != pool) revert CallbackSender();
        uint256 context = _tload(CTX_CONTEXT);
        if (uint32(msg.sig) != uint32(context >> 160)) revert CallbackSelector();
        if (msg.data.length < 68) revert CallbackData();

        int256 amount0Delta;
        int256 amount1Delta;
        assembly ("memory-safe") {
            amount0Delta := calldataload(4)
            amount1Delta := calldataload(36)
        }
        bool zeroForOne = (context >> 192) != 0;
        uint256 amountIn = _tload(CTX_AMOUNT);
        int256 owed = zeroForOne ? amount0Delta : amount1Delta;
        int256 paidOut = zeroForOne ? amount1Delta : amount0Delta;
        if (owed != int256(amountIn) || paidOut >= 0) revert PartialFill();

        _tstore(CTX_POOL, 0);
        _pay(address(uint160(context)), pool, amountIn);
    }
}
