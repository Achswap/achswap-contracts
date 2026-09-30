// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "../interfaces/IShared.sol";
import "../libraries/SafeTransferLib.sol";

contract MockNativeAdapter is IAdapter {
    using SafeTransferLib for address;

    address public immutable outputToken;
    mapping(uint256 => uint256) public quotedOut;
    uint256 public lastMsgValue;

    constructor(address _outputToken) {
        outputToken = _outputToken;
    }

    function setQuote(uint256 amountIn, uint256 amountOut) external {
        quotedOut[amountIn] = amountOut;
    }

    function feeless() external pure returns (bool) {
        return false;
    }

    function protocolId() external pure returns (uint8) {
        return 3;
    }

    function supportsFeeOnTransferInput() external pure returns (bool) {
        return false;
    }

    function quote(address, address, uint256 amountIn)
        external view returns (uint256 amountOut, bytes memory routeData)
    {
        amountOut = quotedOut[amountIn];
        if (amountOut == 0) return (0, "");
        routeData = abi.encode(amountIn, amountOut);
    }

    function execute(address tokenIn, address, uint256 amountIn, bytes calldata routeData, address recipient)
        external payable returns (uint256 amountOut)
    {
        lastMsgValue = msg.value;
        require(tokenIn == address(0), "native only");
        require(msg.value == amountIn, "value");

        (uint256 quotedAmountIn, uint256 quotedAmountOut) = abi.decode(routeData, (uint256, uint256));
        require(quotedAmountIn == amountIn, "stale route");
        outputToken.safeTransfer(recipient, quotedAmountOut);
        return quotedAmountOut;
    }
}
