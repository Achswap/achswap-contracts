// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";

interface ILunyaPoolFactory {
    function getPool(address tokenA, address tokenB, uint8 poolType) external view returns (address);
}

interface ILunyaPool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external returns (int256 amount0, int256 amount1);
}

/// @notice Direct exact-input swaps on Lunya pools (Arc), no router.
/// @dev Payload: abi.encode(address factory, uint8 poolType). The pool is always the configured
///      factory's own lookup for the sorted pair and pool type, so a payload can name only pools
///      that factory created. Lunya's swap has Uniswap V3's shape under its own callback name; the
///      fallback accepts exactly that selector, only from the pool being swapped, only once, only
///      while that swap is running, and pays exactly the input only when the pool asks for all of
///      it and pays out. The factory and selector are fixed at construction.
contract AchLunyaPoolExecutionAdapter is ExecutionAdapterBase {
    using SafeERC20 for IERC20;

    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    uint8 public constant MAX_POOL_TYPE = 2; // concentrated, constant product, stable

    // Transient swap context. Distinct from the OpenZeppelin reentrancy slot.
    bytes32 private constant CTX_POOL = keccak256("achswap.lunya.ctx.pool");
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.lunya.ctx.tokenIn");
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.lunya.ctx.amount");
    bytes32 private constant CTX_ZERO_FOR_ONE = keccak256("achswap.lunya.ctx.zeroForOne");
    bytes32 private constant CTX_PAID = keccak256("achswap.lunya.ctx.paid");

    address public immutable factory;
    bytes4 public immutable callbackSelector;

    constructor(address executor_, address factory_, bytes4 callbackSelector_) ExecutionAdapterBase(executor_) {
        require(factory_.code.length != 0, "factory");
        require(callbackSelector_ != bytes4(0), "selector");
        factory = factory_;
        callbackSelector = callbackSelector_;
    }

    /// @notice The pool a payload resolves to, or zero when it names another factory or type.
    function poolFor(address tokenA, address tokenB, address factory_, uint8 poolType) public view returns (address) {
        if (factory_ != factory || poolType > MAX_POOL_TYPE) return address(0);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return ILunyaPoolFactory(factory).getPool(token0, token1, poolType);
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable onlyExecutor nonReentrant returns (uint256 amountOut)
    {
        _validate(tokenIn, tokenOut, amountIn, recipient);
        _validateERC20(tokenIn, tokenOut);
        require(data.length == 64, "payload");
        require(amountIn <= uint256(type(int256).max), "amount");
        (address factory_, uint8 poolType) = abi.decode(data, (address, uint8));
        address pool = poolFor(tokenIn, tokenOut, factory_, poolType);
        require(pool != address(0) && pool.code.length != 0, "pool");

        bool zeroForOne = tokenIn < tokenOut;
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = IERC20(tokenOut).balanceOf(recipient);

        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)));
        _tstore(CTX_AMOUNT, amountIn);
        _tstore(CTX_ZERO_FOR_ONE, zeroForOne ? 1 : 0);
        _tstore(CTX_PAID, 0);
        ILunyaPool(pool).swap(recipient, zeroForOne, int256(amountIn),
            zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, "");
        require(_tload(CTX_PAID) == 1, "missing callback");
        _clearContext();

        _requireConsumed(tokenIn, beforeIn, amountIn);
        amountOut = IERC20(tokenOut).balanceOf(recipient) - beforeOut;
        require(amountOut != 0, "zero output");
    }

    /// @dev Lunya's swap callback: (int256 amount0Delta, int256 amount1Delta, bytes). Payment is
    ///      exactly the input, and only when the pool asks for all of it and paid out.
    fallback() external {
        address pool = address(uint160(_tload(CTX_POOL)));
        require(pool != address(0) && msg.sender == pool, "callback sender");
        require(msg.sig == callbackSelector, "callback selector");
        require(_tload(CTX_PAID) == 0, "callback replay");
        require(msg.data.length >= 68, "callback data");
        (int256 amount0Delta, int256 amount1Delta) = abi.decode(msg.data[4:], (int256, int256));
        bool zeroForOne = _tload(CTX_ZERO_FOR_ONE) == 1;
        uint256 amountIn = _tload(CTX_AMOUNT);
        int256 owed = zeroForOne ? amount0Delta : amount1Delta;
        int256 paidOut = zeroForOne ? amount1Delta : amount0Delta;
        require(owed == int256(amountIn) && paidOut < 0, "partial fill");
        _tstore(CTX_PAID, 1);
        IERC20(address(uint160(_tload(CTX_TOKEN_IN)))).safeTransfer(pool, amountIn);
    }

    function _clearContext() private {
        _tstore(CTX_POOL, 0);
        _tstore(CTX_TOKEN_IN, 0);
        _tstore(CTX_AMOUNT, 0);
        _tstore(CTX_ZERO_FOR_ONE, 0);
        _tstore(CTX_PAID, 0);
    }

    function _tstore(bytes32 slot, uint256 value) private {
        assembly ("memory-safe") { tstore(slot, value) }
    }

    function _tload(bytes32 slot) private view returns (uint256 value) {
        assembly ("memory-safe") { value := tload(slot) }
    }
}
