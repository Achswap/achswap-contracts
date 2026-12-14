// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RouteAdapterV3Base} from "./RouteAdapterV3Base.sol";

interface IV2FactoryV3 {
    function getPair(address, address) external view returns (address);
}

interface IV2PairV3 {
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @notice Direct exact-input swaps on Uniswap-V2-style pairs for AchRouteExecutorV3.
/// @dev Accepts compact 20-byte packed payload (`address(bytes20(data))`) or 32-byte ABI-encoded factory address.
contract AchV2PairAdapterV3 is RouteAdapterV3Base {
    struct FeeConfig {
        uint32 multiplier;
        uint32 denominator;
    }

    mapping(address => FeeConfig) public feeConfig;
    address[] private factoryList;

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

    event FactoryConfigured(address indexed factory, uint32 multiplier, uint32 denominator);

    constructor(
        address executor_,
        address[] memory factories_,
        uint32[] memory multipliers,
        uint32[] memory denominators
    ) RouteAdapterV3Base(executor_) {
        if (
            factories_.length == 0 || factories_.length != multipliers.length
                || factories_.length != denominators.length
        ) {
            revert InvalidConfigLength();
        }
        for (uint256 i; i < factories_.length;) {
            address factory = factories_[i];
            if (factory.code.length == 0) revert InvalidFactory();
            uint32 denom = denominators[i];
            uint32 mult = multipliers[i];
            if (denom < 1000 || denom > 1_000_000) revert InvalidDenominator();
            if (
                mult >= denom || uint256(mult) * 10 < uint256(denom) * 9
                    || uint256(mult) * 10000 > uint256(denom) * 9999
            ) {
                revert InvalidFee();
            }
            if (feeConfig[factory].denominator != 0) revert DuplicateFactory();
            feeConfig[factory] = FeeConfig(mult, denom);
            factoryList.push(factory);
            emit FactoryConfigured(factory, mult, denom);
            unchecked { ++i; }
        }
    }

    function factories() external view returns (address[] memory) {
        return factoryList;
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
        address pair = IV2FactoryV3(factory).getPair(tokenIn, tokenOut);
        if (pair == address(0)) revert PoolNotFound();

        bool zeroForOne = tokenIn < tokenOut;
        (uint112 reserve0, uint112 reserve1,) = IV2PairV3(pair).getReserves();
        (uint256 reserveIn, uint256 reserveOut) =
            zeroForOne ? (uint256(reserve0), uint256(reserve1)) : (uint256(reserve1), uint256(reserve0));
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientReserves();

        uint256 inWithFee = amountIn * fee.multiplier;
        uint256 out = Math.mulDiv(inWithFee, reserveOut, reserveIn * fee.denominator + inWithFee);
        if (out == 0) revert ZeroOutput();

        _pay(tokenIn, pair, amountIn);
        IV2PairV3(pair).swap(zeroForOne ? 0 : out, zeroForOne ? out : 0, executor, "");
    }
}
