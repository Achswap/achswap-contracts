// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchRouteExecutorV2} from "../AchRouteExecutorV2.sol";
import {InfinityCLPoolKey} from "../../interfaces/IInfinityCL.sol";
import {Currency} from "../../interfaces/IShared.sol";

/// @dev Simulation only. Its runtime is placed at an empty address by eth_call
///      state overrides; it is never deployed to mainnet or registered as an adapter.
contract InfinityRoundTripProbe {
    function roundTrip(address executor, uint16 adapterId, InfinityCLPoolKey calldata key)
        external payable returns (uint256 bought, uint256 nativeReturned)
    {
        AchRouteExecutorV2 ex = AchRouteExecutorV2(payable(executor));
        (,, uint64 version) = ex.feeConfig();
        address output = Currency.unwrap(key.currency0) == ex.nativeAlias()
            ? Currency.unwrap(key.currency1) : Currency.unwrap(key.currency0);
        bytes memory data = abi.encode(key, uint160(0));
        uint256 input = msg.value / ex.nativeScale();
        bytes memory buyRoute = abi.encodePacked(uint8(2), uint8(1), uint128(input), uint8(1), adapterId,
            output, uint16(data.length), data);
        bought = ex.execute{value: msg.value}(AchRouteExecutorV2.SwapRequest(address(0), output, address(this),
            msg.value, 1, block.timestamp + 600, version), AchRouteExecutorV2.PartnerFeeConfig(address(0), 0), buyRoute);
        require(IERC20(output).approve(executor, bought), "approval");
        bytes memory sellRoute = abi.encodePacked(uint8(2), uint8(1), uint128(bought), uint8(1), adapterId,
            ex.nativeAlias(), uint16(data.length), data);
        nativeReturned = ex.execute(AchRouteExecutorV2.SwapRequest(output, address(0), address(this), bought,
            1, block.timestamp + 600, version), AchRouteExecutorV2.PartnerFeeConfig(address(0), 0), sellRoute);
        require(bought > 0 && nativeReturned > 0 && IERC20(output).balanceOf(address(this)) == 0, "round trip");
    }
    receive() external payable {}
}
