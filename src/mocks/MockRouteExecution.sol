// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
interface IMintRouteToken { function mint(address to, uint256 amount) external; }

contract MockRouteExecutionAdapter {
    address public immutable executor;
    uint256 public executions;
    constructor(address executor_) { executor = executor_; }
    function execute(address tokenIn, address tokenOut, uint256 amount, bytes calldata data, address recipient)
        external payable returns (uint256)
    {
        require(msg.sender == executor && recipient == executor, "executor");
        (uint256 rate, bool fail, bytes memory reentry) = abi.decode(data, (uint256, bool, bytes));
        require(!fail, "mock failure");
        if (reentry.length != 0) {
            (bool ok,) = executor.call(reentry);
            require(!ok, "reentry succeeded");
        }
        executions++;
        if (tokenIn != address(0)) IERC20(tokenIn).transfer(address(0xdead), amount);
        else require(msg.value == amount, "value");
        uint256 out = amount * rate / 10000;
        if (tokenOut != address(0)) IMintRouteToken(tokenOut).mint(recipient, out);
        else { (bool ok,) = recipient.call{value: out}(""); require(ok, "send"); }
        return type(uint256).max; // Executor must ignore this deliberately dishonest value.
    }
    receive() external payable {}
}

contract MockForwardNativeRecipient {
    address payable public immutable sink;
    constructor(address payable sink_) { sink = sink_; }
    receive() external payable { (bool ok,) = sink.call{value: msg.value}(""); require(ok); }
}

contract MockRejectNativeRecipient { receive() external payable { revert("reject"); } }

contract MockPartialV3Router {
    struct Params { address tokenIn; address tokenOut; uint24 fee; address recipient; uint256 deadline;
        uint256 amountIn; uint256 amountOutMinimum; uint160 sqrtPriceLimitX96; }
    function exactInputSingle(Params calldata p) external returns (uint256) {
        IERC20(p.tokenIn).transferFrom(msg.sender, address(this), p.amountIn / 2);
        IMintRouteToken(p.tokenOut).mint(p.recipient, p.amountIn);
        return p.amountIn;
    }
}
