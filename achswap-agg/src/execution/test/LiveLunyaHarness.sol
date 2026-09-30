// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchLunyaPoolExecutionAdapter} from "../AchLunyaPoolExecutionAdapter.sol";

/// @notice Pre-deployment check against live Lunya pools. Injected with eth_call state overrides
///         (never deployed): creates the adapter inside the simulation with itself as the
///         executor, funds it from its own simulated balance and executes one real swap.
contract LiveLunyaHarness {
    function run(address factory, bytes4 selector, address tokenIn, address tokenOut, uint256 amountIn, uint8 poolType)
        external returns (uint256 amountOut, uint256 gasUsed)
    {
        AchLunyaPoolExecutionAdapter adapter = new AchLunyaPoolExecutionAdapter(address(this), factory, selector);
        require(IERC20(tokenIn).transfer(address(adapter), amountIn), "fund");
        uint256 g = gasleft();
        amountOut = adapter.execute(tokenIn, tokenOut, amountIn, abi.encode(factory, poolType), address(this));
        gasUsed = g - gasleft();
    }
}
