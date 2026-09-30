// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchV2PairExecutionAdapter} from "../AchV2PairExecutionAdapter.sol";
import {AchV3PoolExecutionAdapter} from "../AchV3PoolExecutionAdapter.sol";
import {AchV4HookExecutionAdapter} from "../AchV4HookExecutionAdapter.sol";

/// @notice Pre-deployment check against live pools. Injected with eth_call state overrides
///         (never deployed): it creates the adapters inside the simulation with itself as the
///         executor, funds each step from its own simulated balance and executes real swaps.
contract LiveAdapterHarness {
    struct Step {
        uint8 kind; // 1 = V2 pair adapter, 2 = V3 pool adapter, 3 = V4 hook adapter
        address tokenIn;
        address tokenOut;
        uint256 amountIn; // 0 = the previous step's whole output
        bytes data;
    }

    struct Config {
        address[] v2Factories;
        uint32[] v2Multipliers;
        uint32[] v2Denominators;
        address[] clFactories;
        uint8[] clModes;
        bytes4[] clSelectors;
        address v4Manager;
    }

    function run(Config calldata c, Step[] calldata steps)
        external payable returns (uint256[] memory outputs, uint256[] memory gasUsed)
    {
        address v2 = address(new AchV2PairExecutionAdapter(address(this), c.v2Factories, c.v2Multipliers, c.v2Denominators));
        address cl = address(new AchV3PoolExecutionAdapter(address(this), c.clFactories, c.clModes, c.clSelectors));
        address v4 = address(new AchV4HookExecutionAdapter(address(this), c.v4Manager, address(this)));
        outputs = new uint256[](steps.length);
        gasUsed = new uint256[](steps.length);
        uint256 carried;
        for (uint256 i; i < steps.length; ++i) {
            Step calldata s = steps[i];
            uint256 amount = s.amountIn == 0 ? carried : s.amountIn;
            address adapter = s.kind == 1 ? v2 : s.kind == 2 ? cl : v4;
            uint256 value;
            if (s.tokenIn == address(0)) value = amount;
            else require(IERC20(s.tokenIn).transfer(adapter, amount), "fund");
            uint256 g = gasleft();
            (bool ok, bytes memory ret) = adapter.call{value: value}(abi.encodeWithSignature(
                "execute(address,address,uint256,bytes,address)", s.tokenIn, s.tokenOut, amount, s.data, address(this)));
            gasUsed[i] = g - gasleft();
            if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
            carried = abi.decode(ret, (uint256));
            outputs[i] = carried;
        }
    }

    receive() external payable {}
}
