// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterV2Base} from "./RouteAdapterV2Base.sol";

interface IV2FactoryV2 {
    function getPair(address, address) external view returns (address);
}

interface IV2PairV2 {
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @notice Direct exact-input swaps on Uniswap-V2-style pairs for AchRouteExecutorV2.
/// @dev Payload: abi.encode(address factory), as AchV2PairExecutionAdapter. The pair is the factory's own getPair for
///      the two tokens, so a payload can name only pairs a configured factory created; token0 is the lower address, as
///      every V2 factory sorts them (a pair that did otherwise would fail its own invariant check and revert). The
///      executor pays the pair the input, then the pair pays the executor the output, computed with the factory's
///      fixed fee in the same integer form as its own library: out = in * m * rOut / (rIn * d + in * m). A wrong fee
///      or a short input can only make the pair revert. Factories and fees are fixed at construction.
contract AchV2PairAdapterV2 is RouteAdapterV2Base {
    struct FeeConfig {
        uint32 multiplier;
        uint32 denominator;
    }

    mapping(address => FeeConfig) public feeConfig;
    address[] private factoryList;

    event FactoryConfigured(address indexed factory, uint32 multiplier, uint32 denominator);

    constructor(address executor_, address[] memory factories_, uint32[] memory multipliers, uint32[] memory denominators)
        RouteAdapterV2Base(executor_)
    {
        require(factories_.length != 0 && factories_.length == multipliers.length
            && factories_.length == denominators.length, "config length");
        for (uint256 i; i < factories_.length; ++i) {
            address factory = factories_[i];
            require(factory.code.length != 0, "factory");
            // Fees between 0.01% and 10%; anything else is a configuration mistake.
            require(denominators[i] >= 1000 && denominators[i] <= 1_000_000, "denominator");
            require(multipliers[i] < denominators[i]
                && uint256(multipliers[i]) * 10 >= uint256(denominators[i]) * 9
                && uint256(multipliers[i]) * 10000 <= uint256(denominators[i]) * 9999, "fee");
            require(feeConfig[factory].denominator == 0, "duplicate factory");
            feeConfig[factory] = FeeConfig(multipliers[i], denominators[i]);
            factoryList.push(factory);
            emit FactoryConfigured(factory, multipliers[i], denominators[i]);
        }
    }

    function factories() external view returns (address[] memory) {
        return factoryList;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        require(data.length == 32, "payload");
        require(amountIn != 0, "amount");
        address factory = abi.decode(data, (address));
        FeeConfig memory fee = feeConfig[factory];
        require(fee.denominator != 0, "factory");
        address pair = IV2FactoryV2(factory).getPair(tokenIn, tokenOut);
        require(pair != address(0), "pool");
        bool zeroForOne = tokenIn < tokenOut;
        (uint112 reserve0, uint112 reserve1,) = IV2PairV2(pair).getReserves();
        (uint256 reserveIn, uint256 reserveOut) = zeroForOne ? (uint256(reserve0), uint256(reserve1)) : (uint256(reserve1), uint256(reserve0));
        require(reserveIn != 0 && reserveOut != 0, "reserves");
        uint256 inWithFee = amountIn * fee.multiplier;
        uint256 out = inWithFee * reserveOut / (reserveIn * fee.denominator + inWithFee);
        require(out != 0, "zero output");
        _pay(tokenIn, pair, amountIn);
        IV2PairV2(pair).swap(zeroForOne ? 0 : out, zeroForOne ? out : 0, executor, "");
    }
}
