// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterV2Base} from "./RouteAdapterV2Base.sol";

interface ILunyaPoolFactoryV2 {
    function getPool(address tokenA, address tokenB, uint8 poolType) external view returns (address);
}

interface ILunyaPoolV2 {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external returns (int256 amount0, int256 amount1);
}

/// @notice Direct exact-input swaps on Lunya pools (Arc) for AchRouteExecutorV2.
/// @dev Payload: abi.encode(address factory, uint8 poolType), as AchLunyaPoolExecutionAdapter. The pool is always the
///      configured factory's own lookup for the sorted pair and pool type. Lunya's swap has Uniswap V3's shape under
///      its own callback name; the fallback accepts exactly that selector, only from the pool being swapped, only once,
///      only while that swap runs, and has the executor pay exactly the input only when the pool asks for all of it and
///      pays out. Output goes straight to the executor. The factory and selector are fixed at construction.
contract AchLunyaPoolAdapterV2 is RouteAdapterV2Base {
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    uint8 public constant MAX_POOL_TYPE = 2; // concentrated, constant product, stable

    // Transient swap context. The pool slot is cleared by the callback: it also marks the input as paid.
    bytes32 private constant CTX_POOL = keccak256("achswap.lunya2.ctx.pool");
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.lunya2.ctx.tokenIn"); // tokenIn | zeroForOne << 160
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.lunya2.ctx.amount");

    address public immutable factory;
    bytes4 public immutable callbackSelector;

    constructor(address executor_, address factory_, bytes4 callbackSelector_) RouteAdapterV2Base(executor_) {
        require(factory_.code.length != 0, "factory");
        require(callbackSelector_ != bytes4(0), "selector");
        factory = factory_;
        callbackSelector = callbackSelector_;
    }

    /// @notice The pool a payload resolves to, or zero when it names another factory or type.
    function poolFor(address tokenA, address tokenB, address factory_, uint8 poolType) public view returns (address) {
        if (factory_ != factory || poolType > MAX_POOL_TYPE) return address(0);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return ILunyaPoolFactoryV2(factory).getPool(token0, token1, poolType);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        require(data.length == 64, "payload");
        require(amountIn != 0 && amountIn <= uint256(type(int256).max), "amount");
        (address factory_, uint8 poolType) = abi.decode(data, (address, uint8));
        address pool = poolFor(tokenIn, tokenOut, factory_, poolType);
        require(pool != address(0), "pool");
        bool zeroForOne = tokenIn < tokenOut;
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)) | (zeroForOne ? 1 << 160 : 0));
        _tstore(CTX_AMOUNT, amountIn);
        ILunyaPoolV2(pool).swap(executor, zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, "");
        require(_tload(CTX_POOL) == 0, "missing callback");
    }

    /// @dev Lunya's swap callback: (int256 amount0Delta, int256 amount1Delta, bytes).
    fallback() external {
        address pool = address(uint160(_tload(CTX_POOL)));
        require(pool != address(0) && msg.sender == pool, "callback sender");
        require(msg.sig == callbackSelector, "callback selector");
        require(msg.data.length >= 68, "callback data");
        (int256 amount0Delta, int256 amount1Delta) = abi.decode(msg.data[4:68], (int256, int256));
        uint256 context = _tload(CTX_TOKEN_IN);
        bool zeroForOne = context >> 160 == 1;
        uint256 amountIn = _tload(CTX_AMOUNT);
        int256 owed = zeroForOne ? amount0Delta : amount1Delta;
        int256 paidOut = zeroForOne ? amount1Delta : amount0Delta;
        require(owed == int256(amountIn) && paidOut < 0, "partial fill");
        _tstore(CTX_POOL, 0); // paid; any replay fails the sender check
        _pay(address(uint160(context)), pool, amountIn);
    }
}
