// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IAlgebraFactoryBase {
    function poolByPair(address tokenA, address tokenB) external view returns (address);
}

interface IAlgebraPoolBase {
    function swap(
        address recipient,
        bool zeroToOne,
        int256 amountRequired,
        uint160 limitSqrtPrice,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @title AchAlgebraAdapterBase (Adapter ID 10)
/// @notice Direct exact-input swaps on Algebra Integral pools (QuickSwap V4, Hydrex Integral, Treble V4) on Base.
/// @dev Accepts compact 20-byte packed payload (`address factory`) or legacy 32-byte ABI-encoded `address factory`.
///      Transient swap context verifies single callback from `factory.poolByPair(token0, token1)` with matching
///      callback selector and exact input consumption, clearing `CTX_POOL` prior to `_pay`.
contract AchAlgebraAdapterBase is RouteAdapterBase {
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    bytes32 private constant CTX_POOL = keccak256("achswap.base.algebra.ctx.pool");
    bytes32 private constant CTX_SELECTOR = keccak256("achswap.base.algebra.ctx.selector"); // selector | zeroForOne << 32
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.base.algebra.ctx.tokenIn");
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.base.algebra.ctx.amount");

    mapping(address => bytes4) public callbackSelector;
    address[] private _factoryList;

    event FactoryConfigured(address indexed factory, bytes4 callbackSelector);

    error InvalidConfigLength();
    error InvalidFactory();
    error InvalidSelector();
    error DuplicateFactory();
    error InvalidPayload();
    error InvalidAmount();
    error UnknownFactory();
    error PoolNotFound();
    error ActiveCallback();
    error MissingCallback();
    error InvalidCallbackSender();
    error InvalidCallbackSelector();
    error InvalidCallbackData();
    error PartialFill();

    constructor(address executor_, address[] memory factories_, bytes4[] memory callbackSelectors_)
        RouteAdapterBase(executor_)
    {
        uint256 len = factories_.length;
        if (len == 0 || len != callbackSelectors_.length) revert InvalidConfigLength();
        for (uint256 i; i < len; ++i) {
            address factory = factories_[i];
            if (factory.code.length == 0) revert InvalidFactory();
            bytes4 selector = callbackSelectors_[i];
            if (selector == bytes4(0)) revert InvalidSelector();
            if (callbackSelector[factory] != bytes4(0)) revert DuplicateFactory();
            callbackSelector[factory] = selector;
            _factoryList.push(factory);
            emit FactoryConfigured(factory, selector);
        }
    }

    function factories() external view returns (address[] memory) {
        return _factoryList;
    }

    function poolFor(address tokenA, address tokenB, address factory) public view returns (address) {
        if (callbackSelector[factory] == bytes4(0)) return address(0);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return IAlgebraFactoryBase(factory).poolByPair(token0, token1);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert InvalidAmount();
        if (_tload(CTX_POOL) != 0) revert ActiveCallback();

        address factory;
        if (data.length == 20) {
            factory = address(bytes20(data));
        } else if (data.length == 32) {
            factory = abi.decode(data, (address));
        } else {
            revert InvalidPayload();
        }

        bytes4 selector = callbackSelector[factory];
        if (selector == bytes4(0)) revert UnknownFactory();
        (address token0, address token1) = tokenIn < tokenOut ? (tokenIn, tokenOut) : (tokenOut, tokenIn);
        address pool = IAlgebraFactoryBase(factory).poolByPair(token0, token1);
        if (pool == address(0)) revert PoolNotFound();

        bool zeroForOne = tokenIn < tokenOut;
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_SELECTOR, uint256(uint32(selector)) | (zeroForOne ? 1 << 32 : 0));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)));
        _tstore(CTX_AMOUNT, amountIn);

        IAlgebraPoolBase(pool).swap(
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
