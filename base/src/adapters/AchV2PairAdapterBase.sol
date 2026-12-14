// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IV2FactoryBase {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

interface IV2PairBase {
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @title AchV2PairAdapterBase (Adapter ID 2)
/// @notice Direct exact-input swaps on Uniswap-V2-style pairs on Base Mainnet.
/// @dev Accepts compact 20-byte packed payload (`address factory`) or legacy 32-byte ABI-encoded `address factory`.
///      Per-factory immutable `FeeConfig(multiplier, denominator)` supports 997/1000, 9975/10000, 9984/10000, etc.
contract AchV2PairAdapterBase is RouteAdapterBase {
    struct FeeConfig {
        uint32 multiplier;
        uint32 denominator;
    }

    mapping(address => FeeConfig) public feeConfig;
    address[] private _factoryList;

    event FactoryConfigured(address indexed factory, uint32 multiplier, uint32 denominator);

    error InvalidConfigLength();
    error InvalidFactory();
    error InvalidDenominator();
    error InvalidFee();
    error DuplicateFactory();
    error InvalidPayload();
    error InvalidAmount();
    error UnknownFactory();
    error PoolNotFound();
    error InsufficientReserves();
    error ZeroOutput();

    constructor(
        address executor_,
        address[] memory factories_,
        uint32[] memory multipliers_,
        uint32[] memory denominators_
    ) RouteAdapterBase(executor_) {
        uint256 len = factories_.length;
        if (len == 0 || len != multipliers_.length || len != denominators_.length) revert InvalidConfigLength();
        for (uint256 i; i < len; ++i) {
            address factory = factories_[i];
            if (factory.code.length == 0) revert InvalidFactory();
            uint32 mult = multipliers_[i];
            uint32 denom = denominators_[i];
            if (denom < 1000 || denom > 1_000_000) revert InvalidDenominator();
            if (
                mult >= denom || uint256(mult) * 10 < uint256(denom) * 9
                    || uint256(mult) * 10000 > uint256(denom) * 9999
            ) revert InvalidFee();
            if (feeConfig[factory].denominator != 0) revert DuplicateFactory();
            feeConfig[factory] = FeeConfig(mult, denom);
            _factoryList.push(factory);
            emit FactoryConfigured(factory, mult, denom);
        }
    }

    function factories() external view returns (address[] memory) {
        return _factoryList;
    }

    function poolFor(address tokenA, address tokenB, address factory) public view returns (address) {
        if (feeConfig[factory].denominator == 0) return address(0);
        return IV2FactoryBase(factory).getPair(tokenA, tokenB);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (amountIn == 0) revert InvalidAmount();
        address factory;
        if (data.length == 20) {
            factory = address(bytes20(data));
        } else if (data.length == 32) {
            factory = abi.decode(data, (address));
        } else {
            revert InvalidPayload();
        }

        FeeConfig memory fee = feeConfig[factory];
        if (fee.denominator == 0) revert UnknownFactory();
        address pair = IV2FactoryBase(factory).getPair(tokenIn, tokenOut);
        if (pair == address(0)) revert PoolNotFound();

        bool zeroForOne = tokenIn < tokenOut;
        (uint112 reserve0, uint112 reserve1,) = IV2PairBase(pair).getReserves();
        (uint256 reserveIn, uint256 reserveOut) =
            zeroForOne ? (uint256(reserve0), uint256(reserve1)) : (uint256(reserve1), uint256(reserve0));
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientReserves();

        uint256 inWithFee = amountIn * fee.multiplier;
        uint256 out = Math.mulDiv(inWithFee, reserveOut, reserveIn * fee.denominator + inWithFee);
        if (out == 0) revert ZeroOutput();

        _pay(tokenIn, pair, amountIn);
        IV2PairBase(pair).swap(zeroForOne ? 0 : out, zeroForOne ? out : 0, executor, "");
    }
}
