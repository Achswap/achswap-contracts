// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface ISolidlyFactory3Arg {
    function getPool(address tokenA, address tokenB, bool stable) external view returns (address);
}

interface ISolidlyFactory2Arg {
    function getPool(address tokenA, address tokenB) external view returns (address);
}

interface ISolidlyFactoryGetPair {
    function getPair(address tokenA, address tokenB, bool stable) external view returns (address);
}

interface ISolidlyPoolBase {
    function token0() external view returns (address);
    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title AchSolidlyV2AdapterBase (Adapter ID 9)
/// @notice Direct exact-input swaps on Solidly / Aerodrome V1/V2 & Aero Basic volatile (`x*y >= k`) and stable
///         (`x^3*y + y^3*x >= k`) pools on Base Mainnet.
/// @dev Stores immutable per-factory lookup mode (`MODE_3ARG_STABLE_FLAG`, `MODE_2ARG_VOLATILE`,
///      `MODE_2ARG_STABLE`, `MODE_3ARG_GETPAIR`). Accepts 20-byte packed payload (`20B factory`, valid for
///      2-arg fixed-mode factories only), 21-byte packed payload (`20B factory | 1B stable`), or legacy 64-byte
///      ABI-encoded `(address factory, bool stable)`.
contract AchSolidlyV2AdapterBase is RouteAdapterBase {
    uint8 public constant MODE_3ARG_STABLE_FLAG = 1;
    uint8 public constant MODE_2ARG_VOLATILE = 2;
    uint8 public constant MODE_2ARG_STABLE = 3;
    uint8 public constant MODE_3ARG_GETPAIR = 4;

    mapping(address => uint8) public factoryMode;
    address[] private _factoryList;

    event FactoryConfigured(address indexed factory, uint8 mode);

    error InvalidConfigLength();
    error InvalidFactory();
    error InvalidMode();
    error DuplicateFactory();
    error InvalidPayload();
    error InvalidAmount();
    error UnknownFactory();
    error PoolNotFound();
    error InvalidTokens();
    error ZeroOutput();

    constructor(address executor_, address[] memory factories_, uint8[] memory modes_) RouteAdapterBase(executor_) {
        uint256 len = factories_.length;
        if (len == 0 || len != modes_.length) revert InvalidConfigLength();
        for (uint256 i; i < len; ++i) {
            address factory = factories_[i];
            uint8 mode = modes_[i];
            if (factory.code.length == 0 || factory == executor_ || factory == address(this)) {
                revert InvalidFactory();
            }
            if (mode < MODE_3ARG_STABLE_FLAG || mode > MODE_3ARG_GETPAIR) {
                revert InvalidMode();
            }
            if (factoryMode[factory] != 0) revert DuplicateFactory();
            factoryMode[factory] = mode;
            _factoryList.push(factory);
            emit FactoryConfigured(factory, mode);
        }
    }

    function factories() external view returns (address[] memory) {
        return _factoryList;
    }

    function poolFor(address tokenA, address tokenB, address factory, bool stable) public view returns (address) {
        uint8 mode = factoryMode[factory];
        if (mode == 0 || tokenA == tokenB || tokenA == address(0) || tokenB == address(0)) return address(0);
        return _resolvePool(factory, mode, tokenA, tokenB, stable);
    }

    function _resolvePool(address factory, uint8 mode, address tokenIn, address tokenOut, bool stable)
        private
        view
        returns (address)
    {
        (address token0, address token1) = tokenIn < tokenOut ? (tokenIn, tokenOut) : (tokenOut, tokenIn);
        if (mode == MODE_3ARG_STABLE_FLAG) {
            return ISolidlyFactory3Arg(factory).getPool(token0, token1, stable);
        }
        if (mode == MODE_3ARG_GETPAIR) {
            return ISolidlyFactoryGetPair(factory).getPair(token0, token1, stable);
        }
        if ((mode == MODE_2ARG_VOLATILE && stable) || (mode == MODE_2ARG_STABLE && !stable)) {
            return address(0);
        }
        return ISolidlyFactory2Arg(factory).getPool(token0, token1);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0)) revert InvalidTokens();

        address factory;
        bool stable;
        bool hasStableFlag;
        if (data.length == 20) {
            factory = address(bytes20(data));
        } else if (data.length == 21) {
            factory = address(bytes20(data[:20]));
            uint8 stableFlag = uint8(data[20]);
            if (stableFlag > 1) revert InvalidPayload();
            stable = stableFlag == 1;
            hasStableFlag = true;
        } else if (data.length == 64) {
            (factory, stable) = abi.decode(data, (address, bool));
            hasStableFlag = true;
        } else {
            revert InvalidPayload();
        }

        uint8 mode = factoryMode[factory];
        if (mode == 0) revert UnknownFactory();

        if (mode == MODE_3ARG_STABLE_FLAG || mode == MODE_3ARG_GETPAIR) {
            if (!hasStableFlag) revert InvalidPayload();
        } else {
            if (hasStableFlag && stable != (mode == MODE_2ARG_STABLE)) revert InvalidPayload();
            stable = mode == MODE_2ARG_STABLE;
        }

        address pool = _resolvePool(factory, mode, tokenIn, tokenOut, stable);
        if (pool == address(0) || pool.code.length == 0) revert PoolNotFound();

        address poolToken0 = ISolidlyPoolBase(pool).token0();
        bool zeroForOne = tokenIn == poolToken0;
        if (!zeroForOne && tokenOut != poolToken0) revert InvalidTokens();

        uint256 amountOut = ISolidlyPoolBase(pool).getAmountOut(amountIn, tokenIn);
        if (amountOut == 0) revert ZeroOutput();

        _pay(tokenIn, pool, amountIn);
        ISolidlyPoolBase(pool).swap(zeroForOne ? 0 : amountOut, zeroForOne ? amountOut : 0, executor, "");
    }
}
