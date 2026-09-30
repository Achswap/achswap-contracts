// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @dev Slipstream-style factory keyed by tick spacing.
contract MockSpacingPoolFactory {
    mapping(bytes32 => address) public pools;
    function setPool(address tokenA, address tokenB, int24 spacing, address pool) external {
        pools[keccak256(abi.encode(tokenA, tokenB, spacing))] = pool;
        pools[keccak256(abi.encode(tokenB, tokenA, spacing))] = pool;
    }
    function getPool(address tokenA, address tokenB, int24 spacing) external view returns (address) {
        return pools[keccak256(abi.encode(tokenA, tokenB, spacing))];
    }
}

/// @dev Lunya-style factory: one pool per sorted pair and pool type.
contract MockLunyaFactory {
    mapping(bytes32 => address) public pools;
    function setPool(address tokenA, address tokenB, uint8 poolType, address pool) external {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        pools[keccak256(abi.encode(t0, t1, poolType))] = pool;
    }
    function getPool(address tokenA, address tokenB, uint8 poolType) external view returns (address) {
        return pools[keccak256(abi.encode(tokenA, tokenB, poolType))];
    }
}

/// @dev Concentrated-liquidity pool that pays 2x the consumed input and calls back under a
///      configurable selector. Modes exercise the adapter's callback defences.
contract MockDirectCLPool {
    using SafeERC20 for IERC20;
    address public immutable token0;
    address public immutable token1;
    bytes4 public selector;
    uint8 public mode; // 0 ok, 1 partial, 2 no callback, 3 double callback, 4 wrong selector, 5 zero output, 6 exact-output sign
    constructor(address a, address b, bytes4 selector_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        selector = selector_;
    }
    function setMode(uint8 value) external { mode = value; }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external returns (int256 amount0, int256 amount1)
    {
        require(amountSpecified != 0, "AS");
        uint256 amountIn = amountSpecified > 0 ? uint256(amountSpecified) : uint256(-amountSpecified);
        uint256 owed = mode == 1 ? amountIn * 9 / 10 : amountIn;
        uint256 out = mode == 5 ? 0 : owed * 2;
        (address input, address output) = zeroForOne ? (token0, token1) : (token1, token0);
        if (out != 0) IERC20(output).safeTransfer(recipient, out);
        (amount0, amount1) = zeroForOne ? (int256(owed), -int256(out)) : (-int256(out), int256(owed));
        if (mode == 6) (amount0, amount1) = (-amount0, -amount1);
        uint256 before = IERC20(input).balanceOf(address(this));
        if (mode != 2) {
            bytes4 s = mode == 4 ? bytes4(keccak256("otherSwapCallback(int256,int256,bytes)")) : selector;
            (bool ok, bytes memory reason) = msg.sender.call(abi.encodeWithSelector(s, amount0, amount1, data));
            if (!ok) assembly { revert(add(reason, 32), mload(reason)) }
            if (mode == 3) {
                (ok, reason) = msg.sender.call(abi.encodeWithSelector(s, amount0, amount1, data));
                if (!ok) assembly { revert(add(reason, 32), mload(reason)) }
            }
        }
        // Mode 2 models a pool that neither calls back nor checks payment, so the adapter's
        // own missing-callback defence is what stops it.
        if (mode != 2) require(IERC20(input).balanceOf(address(this)) >= before + owed, "IIA");
    }
}

/// @dev Uniswap-V2 pair core: the real balance-adjusted K check with a configurable fee.
contract MockDirectV2Pair {
    address public immutable token0;
    address public immutable token1;
    uint32 public immutable multiplier;
    uint32 public immutable denominator;
    uint112 private reserve0;
    uint112 private reserve1;
    constructor(address a, address b, uint32 multiplier_, uint32 denominator_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        multiplier = multiplier_;
        denominator = denominator_;
    }
    function getReserves() external view returns (uint112, uint112, uint32) { return (reserve0, reserve1, 0); }
    function sync() external {
        reserve0 = uint112(IERC20(token0).balanceOf(address(this)));
        reserve1 = uint112(IERC20(token1).balanceOf(address(this)));
    }
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata) external {
        require(amount0Out > 0 || amount1Out > 0, "INSUFFICIENT_OUTPUT_AMOUNT");
        require(amount0Out < reserve0 && amount1Out < reserve1, "INSUFFICIENT_LIQUIDITY");
        if (amount0Out > 0) require(IERC20(token0).transfer(to, amount0Out));
        if (amount1Out > 0) require(IERC20(token1).transfer(to, amount1Out));
        uint256 balance0 = IERC20(token0).balanceOf(address(this));
        uint256 balance1 = IERC20(token1).balanceOf(address(this));
        uint256 amount0In = balance0 > reserve0 - amount0Out ? balance0 - (reserve0 - amount0Out) : 0;
        uint256 amount1In = balance1 > reserve1 - amount1Out ? balance1 - (reserve1 - amount1Out) : 0;
        require(amount0In > 0 || amount1In > 0, "INSUFFICIENT_INPUT_AMOUNT");
        uint256 feeUnits = denominator - multiplier;
        uint256 adjusted0 = balance0 * denominator - amount0In * feeUnits;
        uint256 adjusted1 = balance1 * denominator - amount1In * feeUnits;
        require(adjusted0 * adjusted1 >= uint256(reserve0) * reserve1 * uint256(denominator) ** 2, "K");
        reserve0 = uint112(balance0);
        reserve1 = uint112(balance1);
    }
}

/// @dev Burns 1% of every transfer, to prove taxed hops are refused.
contract MockTaxedToken {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount - amount / 100;
        return true;
    }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        balanceOf[from] -= amount;
        balanceOf[to] += amount - amount / 100;
        return true;
    }
    function approve(address, uint256) external pure returns (bool) { return true; }
}
