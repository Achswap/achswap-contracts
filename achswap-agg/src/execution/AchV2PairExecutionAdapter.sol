// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";
import {IV2Factory} from "../interfaces/IShared.sol";

interface IV2PairLike {
    function token0() external view returns (address);
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

/// @notice Direct exact-input swaps on Uniswap-V2-style pairs, no router.
/// @dev Payload: abi.encode(address factory). The pair is the factory's own getPair for the two
///      tokens, so a payload can name only pairs a configured factory created. Output uses the
///      factory's fixed fee in the same integer form as its own library:
///      out = in * m * rOut / (rIn * d + in * m). A wrong fee can only make the pair revert.
///      Factories and fees are fixed at construction.
contract AchV2PairExecutionAdapter is ExecutionAdapterBase {
    using SafeERC20 for IERC20;

    struct FeeConfig {
        uint32 multiplier;
        uint32 denominator;
    }

    mapping(address => FeeConfig) public feeConfig;
    address[] private factoryList;

    event FactoryConfigured(address indexed factory, uint32 multiplier, uint32 denominator);

    constructor(address executor_, address[] memory factories_, uint32[] memory multipliers, uint32[] memory denominators)
        ExecutionAdapterBase(executor_)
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

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable onlyExecutor nonReentrant returns (uint256 amountOut)
    {
        _validate(tokenIn, tokenOut, amountIn, recipient);
        _validateERC20(tokenIn, tokenOut);
        require(data.length == 32, "payload");
        address factory = abi.decode(data, (address));
        FeeConfig memory fee = feeConfig[factory];
        require(fee.denominator != 0, "factory");
        address pair = IV2Factory(factory).getPair(tokenIn, tokenOut);
        require(pair != address(0) && pair.code.length != 0, "pool");

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = IERC20(tokenOut).balanceOf(recipient);
        bool zeroForOne = IV2PairLike(pair).token0() == tokenIn;
        (uint256 reserveIn, uint256 reserveOut) = _reserves(pair, zeroForOne);

        uint256 pairBefore = IERC20(tokenIn).balanceOf(pair);
        IERC20(tokenIn).safeTransfer(pair, amountIn);
        require(IERC20(tokenIn).balanceOf(pair) - pairBefore == amountIn, "transfer");
        uint256 inWithFee = amountIn * fee.multiplier;
        uint256 out = inWithFee * reserveOut / (reserveIn * fee.denominator + inWithFee);
        require(out != 0, "zero output");
        IV2PairLike(pair).swap(zeroForOne ? 0 : out, zeroForOne ? out : 0, recipient, "");

        _requireConsumed(tokenIn, beforeIn, amountIn);
        amountOut = IERC20(tokenOut).balanceOf(recipient) - beforeOut;
        require(amountOut != 0, "zero output");
    }

    function _reserves(address pair, bool zeroForOne) private view returns (uint256 reserveIn, uint256 reserveOut) {
        (uint112 reserve0, uint112 reserve1,) = IV2PairLike(pair).getReserves();
        (reserveIn, reserveOut) = zeroForOne ? (uint256(reserve0), uint256(reserve1)) : (uint256(reserve1), uint256(reserve0));
        require(reserveIn != 0 && reserveOut != 0, "reserves");
    }
}
