// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";

interface IFeeKeyedPoolFactory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface ISpacingKeyedPoolFactory {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface IConcentratedPool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external returns (int256 amount0, int256 amount1);
}

/// @notice Direct exact-input swaps on Uniswap-V3-style concentrated-liquidity pools, no router.
/// @dev Payload: abi.encode(address factory, int24 key). `key` is the fee for fee-keyed factories
///      (Uniswap V3 and forks) and the tick spacing for spacing-keyed factories (Slipstream).
///      The pool is always the factory's own lookup for the sorted pair and key, so a payload can
///      name only pools that a configured factory created. Forks rename the swap callback, so each
///      factory carries its callback selector; the fallback accepts exactly that selector, only from
///      the pool being swapped, only once, only while that swap is running. Factories, key modes
///      and selectors are fixed at construction.
contract AchV3PoolExecutionAdapter is ExecutionAdapterBase {
    using SafeERC20 for IERC20;

    uint8 public constant KEY_FEE = 1;
    uint8 public constant KEY_TICK_SPACING = 2;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    // Transient swap context. Distinct from the OpenZeppelin reentrancy slot.
    bytes32 private constant CTX_POOL = keccak256("achswap.v3pool.ctx.pool");
    bytes32 private constant CTX_SELECTOR = keccak256("achswap.v3pool.ctx.selector");
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.v3pool.ctx.tokenIn");
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.v3pool.ctx.amount");
    bytes32 private constant CTX_ZERO_FOR_ONE = keccak256("achswap.v3pool.ctx.zeroForOne");
    bytes32 private constant CTX_PAID = keccak256("achswap.v3pool.ctx.paid");

    struct FactoryConfig {
        uint8 keyMode;
        bytes4 callbackSelector;
    }

    mapping(address => FactoryConfig) public factoryConfig;
    address[] private factoryList;

    event FactoryConfigured(address indexed factory, uint8 keyMode, bytes4 callbackSelector);

    constructor(address executor_, address[] memory factories_, uint8[] memory keyModes, bytes4[] memory callbackSelectors)
        ExecutionAdapterBase(executor_)
    {
        require(factories_.length != 0 && factories_.length == keyModes.length
            && factories_.length == callbackSelectors.length, "config length");
        for (uint256 i; i < factories_.length; ++i) {
            address factory = factories_[i];
            require(factory.code.length != 0, "factory");
            require(keyModes[i] == KEY_FEE || keyModes[i] == KEY_TICK_SPACING, "key mode");
            require(callbackSelectors[i] != bytes4(0), "selector");
            require(factoryConfig[factory].keyMode == 0, "duplicate factory");
            factoryConfig[factory] = FactoryConfig(keyModes[i], callbackSelectors[i]);
            factoryList.push(factory);
            emit FactoryConfigured(factory, keyModes[i], callbackSelectors[i]);
        }
    }

    function factories() external view returns (address[] memory) {
        return factoryList;
    }

    /// @notice The pool a payload resolves to, or zero when the factory is not configured.
    function poolFor(address tokenA, address tokenB, address factory, int24 key) public view returns (address) {
        FactoryConfig memory config = factoryConfig[factory];
        if (config.keyMode == 0 || key <= 0) return address(0);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        if (config.keyMode == KEY_FEE) {
            if (key >= 1_000_000) return address(0);
            return IFeeKeyedPoolFactory(factory).getPool(token0, token1, uint24(key));
        }
        return ISpacingKeyedPoolFactory(factory).getPool(token0, token1, key);
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable onlyExecutor nonReentrant returns (uint256 amountOut)
    {
        _validate(tokenIn, tokenOut, amountIn, recipient);
        _validateERC20(tokenIn, tokenOut);
        require(data.length == 64, "payload");
        require(amountIn <= uint256(type(int256).max), "amount");
        (address factory, int24 key) = abi.decode(data, (address, int24));
        address pool = poolFor(tokenIn, tokenOut, factory, key);
        require(pool != address(0) && pool.code.length != 0, "pool");

        bool zeroForOne = tokenIn < tokenOut;
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = IERC20(tokenOut).balanceOf(recipient);

        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_SELECTOR, uint256(uint32(factoryConfig[factory].callbackSelector)));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)));
        _tstore(CTX_AMOUNT, amountIn);
        _tstore(CTX_ZERO_FOR_ONE, zeroForOne ? 1 : 0);
        _tstore(CTX_PAID, 0);
        IConcentratedPool(pool).swap(recipient, zeroForOne, int256(amountIn),
            zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, "");
        require(_tload(CTX_PAID) == 1, "missing callback");
        _clearContext();

        _requireConsumed(tokenIn, beforeIn, amountIn);
        amountOut = IERC20(tokenOut).balanceOf(recipient) - beforeOut;
        require(amountOut != 0, "zero output");
    }

    /// @dev Every fork's swap callback has the (int256 amount0Delta, int256 amount1Delta, bytes)
    ///      shape under a different name. Payment is exactly the input, and only when the pool
    ///      consumed all of it and paid out a positive amount.
    fallback() external {
        address pool = address(uint160(_tload(CTX_POOL)));
        require(pool != address(0) && msg.sender == pool, "callback sender");
        require(uint32(msg.sig) == uint32(_tload(CTX_SELECTOR)), "callback selector");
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
        _tstore(CTX_SELECTOR, 0);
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
