// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterV2Base} from "./RouteAdapterV2Base.sol";

interface IFeeKeyedPoolFactoryV2 {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface ISpacingKeyedPoolFactoryV2 {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface IConcentratedPoolV2 {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external returns (int256 amount0, int256 amount1);
}

/// @notice Direct exact-input swaps on Uniswap-V3-style concentrated-liquidity pools for AchRouteExecutorV2.
/// @dev Payload: abi.encode(address factory, int24 key), as AchV3PoolExecutionAdapter: `key` is the fee for fee-keyed
///      factories (Uniswap V3 and forks) and the tick spacing for spacing-keyed ones (Slipstream). The pool is always
///      the factory's own lookup for the sorted pair and key, so a payload can name only pools a configured factory
///      created. Forks rename the swap callback, so each factory carries its callback selector; the fallback accepts
///      exactly that selector, only from the pool being swapped, only once, only while that swap runs, and has the
///      executor pay exactly the input only when the pool asks for all of it and pays out. Output goes straight to the
///      executor. Factories, key modes and selectors are fixed at construction.
contract AchV3PoolAdapterV2 is RouteAdapterV2Base {
    uint8 public constant KEY_FEE = 1;
    uint8 public constant KEY_TICK_SPACING = 2;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    // Transient swap context. The pool slot is cleared by the callback: it also marks the input as paid.
    bytes32 private constant CTX_POOL = keccak256("achswap.v3pool2.ctx.pool");
    bytes32 private constant CTX_SELECTOR = keccak256("achswap.v3pool2.ctx.selector"); // selector | zeroForOne << 32
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.v3pool2.ctx.tokenIn");
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.v3pool2.ctx.amount");

    struct FactoryConfig {
        uint8 keyMode;
        bytes4 callbackSelector;
    }

    mapping(address => FactoryConfig) public factoryConfig;
    address[] private factoryList;

    event FactoryConfigured(address indexed factory, uint8 keyMode, bytes4 callbackSelector);

    constructor(address executor_, address[] memory factories_, uint8[] memory keyModes, bytes4[] memory callbackSelectors)
        RouteAdapterV2Base(executor_)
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
        return _poolFor(tokenA, tokenB, factory, key, factoryConfig[factory].keyMode);
    }

    function _poolFor(address tokenA, address tokenB, address factory, int24 key, uint8 keyMode)
        private view returns (address)
    {
        if (keyMode == 0 || key <= 0) return address(0);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        if (keyMode == KEY_FEE) {
            if (key >= 1_000_000) return address(0);
            return IFeeKeyedPoolFactoryV2(factory).getPool(token0, token1, uint24(key));
        }
        return ISpacingKeyedPoolFactoryV2(factory).getPool(token0, token1, key);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        require(data.length == 64, "payload");
        require(amountIn != 0 && amountIn <= uint256(type(int256).max), "amount");
        (address factory, int24 key) = abi.decode(data, (address, int24));
        FactoryConfig memory config = factoryConfig[factory];
        address pool = _poolFor(tokenIn, tokenOut, factory, key, config.keyMode);
        require(pool != address(0), "pool");
        bool zeroForOne = tokenIn < tokenOut;
        _tstore(CTX_POOL, uint256(uint160(pool)));
        _tstore(CTX_SELECTOR, uint256(uint32(config.callbackSelector)) | (zeroForOne ? 1 << 32 : 0));
        _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)));
        _tstore(CTX_AMOUNT, amountIn);
        IConcentratedPoolV2(pool).swap(executor, zeroForOne, int256(amountIn),
            zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, "");
        require(_tload(CTX_POOL) == 0, "missing callback");
    }

    /// @dev Every fork's swap callback has the (int256 amount0Delta, int256 amount1Delta, bytes) shape under a
    ///      different name. Payment is exactly the input, and only when the pool consumed all of it and paid out.
    fallback() external {
        address pool = address(uint160(_tload(CTX_POOL)));
        require(pool != address(0) && msg.sender == pool, "callback sender");
        uint256 context = _tload(CTX_SELECTOR);
        require(uint32(msg.sig) == uint32(context), "callback selector");
        require(msg.data.length >= 68, "callback data");
        (int256 amount0Delta, int256 amount1Delta) = abi.decode(msg.data[4:68], (int256, int256));
        bool zeroForOne = context >> 32 == 1;
        uint256 amountIn = _tload(CTX_AMOUNT);
        int256 owed = zeroForOne ? amount0Delta : amount1Delta;
        int256 paidOut = zeroForOne ? amount1Delta : amount0Delta;
        require(owed == int256(amountIn) && paidOut < 0, "partial fill");
        _tstore(CTX_POOL, 0); // paid; any replay fails the sender check
        _pay(address(uint160(_tload(CTX_TOKEN_IN))), pool, amountIn);
    }
}
