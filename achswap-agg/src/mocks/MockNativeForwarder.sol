// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

contract MockNativeForwarder {
    address payable public immutable sink;
    uint256 public totalReceived;

    constructor(address payable _sink) {
        sink = _sink;
    }

    receive() external payable {
        totalReceived += msg.value;
        (bool sent,) = sink.call{value: msg.value}("");
        require(sent, "forward");
    }
}
