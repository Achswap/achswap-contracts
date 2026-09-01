// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "../interfaces/IShared.sol";
import "../libraries/SafeTransferLib.sol";

contract MockAdapter is IAdapter {
    using SafeTransferLib for address;

    address public immutable outputToken;
    mapping(uint256 => uint256) public quotedOut;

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
        return 1;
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

    function supportsPathQuote() external pure returns (bool) { return true; }

    /// @dev The mock quotes from a table keyed by size, so pricing a known route at
    ///      a new size is the same lookup — there is no path to reuse.
    function quoteOnPath(address, address, uint256 amountIn, bytes calldata)
        external view returns (uint256)
    {
        return quotedOut[amountIn];
    }

    function execute(address tokenIn, address, uint256 amountIn, bytes calldata routeData, address recipient)
        external payable returns (uint256 amountOut)
    {
        if (tokenIn == address(0)) require(msg.value == amountIn, "value");
        else require(msg.value == 0, "value");
        (uint256 quotedAmountIn, uint256 quotedAmountOut) = abi.decode(routeData, (uint256, uint256));
        require(quotedAmountIn == amountIn, "stale route");
        outputToken.safeTransfer(recipient, quotedAmountOut);
        return quotedAmountOut;
    }

    receive() external payable {}
}
