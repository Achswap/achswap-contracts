// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;
import "./MockCurveAdapter.sol";

contract MockQuantizedCurveAdapter is MockCurveAdapter {
    uint256 public constant nativeScale = 1e12;
    constructor(address output) MockCurveAdapter(output) {}
    function nativeConfig() external pure returns (uint8, address) {
        return (2, address(0x3600000000000000000000000000000000000000));
    }
    function amountOut(uint256 input) public view override returns (uint256) {
        if (input % nativeScale != 0) return 0;
        return super.amountOut(input / nativeScale);
    }
}
