// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract MockV2Router {
    using SafeERC20 for IERC20;

    uint256 public rateBps = 20000;
    mapping(bytes32 => uint256) public quotedOut;

    function setRateBps(uint256 _rateBps) external {
        rateBps = _rateBps;
    }

    function setQuote(address[] calldata path, uint256 amountIn, uint256 amountOut) external {
        quotedOut[keccak256(abi.encode(path, amountIn))] = amountOut;
    }

    function getAmountsOut(uint256 amountIn, address[] calldata path)
        external view returns (uint256[] memory amounts)
    {
        amounts = new uint256[](path.length);
        amounts[0] = amountIn;
        uint256 quoted = quotedOut[keccak256(abi.encode(path, amountIn))];
        require(quoted > 0, "quote");
        amounts[path.length - 1] = quoted;
    }

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts) {
        return _swap(amountIn, amountOutMin, path, to, deadline);
    }

    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external {
        _swapSupportingFeeOnTransfer(amountIn, amountOutMin, path, to, deadline);
    }

    function swapExactTokensForETH(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts) {
        return _swap(amountIn, amountOutMin, path, to, deadline);
    }

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external {
        _swapSupportingFeeOnTransfer(amountIn, amountOutMin, path, to, deadline);
    }

    function _swap(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) internal returns (uint256[] memory amounts) {
        require(deadline >= block.timestamp, "deadline");
        require(path.length >= 2, "path");
        IERC20(path[0]).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 amountOut = amountIn * rateBps / 10000;
        require(amountOut >= amountOutMin, "min");
        IERC20(path[path.length - 1]).safeTransfer(to, amountOut);
        amounts = new uint256[](path.length);
        amounts[0] = amountIn;
        amounts[path.length - 1] = amountOut;
    }

    function _swapSupportingFeeOnTransfer(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) internal {
        require(deadline >= block.timestamp, "deadline");
        require(path.length >= 2, "path");
        uint256 beforeIn = IERC20(path[0]).balanceOf(address(this));
        IERC20(path[0]).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 receivedIn = IERC20(path[0]).balanceOf(address(this)) - beforeIn;
        uint256 amountOut = receivedIn * rateBps / 10000;
        require(amountOut >= amountOutMin, "min");
        IERC20(path[path.length - 1]).safeTransfer(to, amountOut);
    }
}

contract MockV2Factory {
    mapping(bytes32 => address) public pairs;

    function setPair(address tokenA, address tokenB, address pair) external {
        pairs[keccak256(abi.encode(tokenA, tokenB))] = pair;
        pairs[keccak256(abi.encode(tokenB, tokenA))] = pair;
    }

    function getPair(address tokenA, address tokenB) external view returns (address) {
        return pairs[keccak256(abi.encode(tokenA, tokenB))];
    }
}

contract MockV3Router {
    using SafeERC20 for IERC20;

    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    uint256 public rateBps = 20000;

    function setRateBps(uint256 _rateBps) external {
        rateBps = _rateBps;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external returns (uint256 amountOut) {
        require(params.deadline >= block.timestamp, "deadline");
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        amountOut = params.amountIn * rateBps / 10000;
        require(amountOut >= params.amountOutMinimum, "min");
        IERC20(params.tokenOut).safeTransfer(params.recipient, amountOut);
    }

    function exactInput(ExactInputParams calldata params) external returns (uint256 amountOut) {
        require(params.deadline >= block.timestamp, "deadline");
        require(params.path.length >= 43, "path");

        address tokenIn;
        address tokenOut;
        bytes memory path = params.path;
        assembly {
            tokenIn := shr(96, mload(add(path, 32)))
            tokenOut := shr(96, mload(add(add(path, 32), sub(mload(path), 20))))
        }

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        amountOut = params.amountIn * rateBps / 10000;
        require(amountOut >= params.amountOutMinimum, "min");
        IERC20(tokenOut).safeTransfer(params.recipient, amountOut);
    }
}
