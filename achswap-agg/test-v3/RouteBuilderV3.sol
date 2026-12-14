// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {InfinityCLPoolKey} from "../src/interfaces/IInfinityCL.sol";

library RouteBuilderV3 {
    struct LinearStep {
        uint16 adapterId;
        address tokenOut;
        bytes data;
    }

    struct LinearBranch {
        uint128 amountIn;
        LinearStep[] steps;
    }

    struct DagStep {
        uint8 inIdx;
        uint8 outIdx;
        uint16 adapterId;
        uint16 shareBps;
        bytes data;
    }

    function encodeV3Linear(uint8 flags, LinearBranch[] memory branches) internal pure returns (bytes memory out) {
        out = abi.encodePacked(uint8(3), flags, uint8(branches.length));
        for (uint256 i; i < branches.length; ++i) {
            out = abi.encodePacked(out, branches[i].amountIn, uint8(branches[i].steps.length));
            for (uint256 j; j < branches[i].steps.length; ++j) {
                LinearStep memory s = branches[i].steps[j];
                out = abi.encodePacked(out, s.adapterId, s.tokenOut, uint16(s.data.length), s.data);
            }
        }
    }

    function encodeV2Linear(LinearBranch[] memory branches) internal pure returns (bytes memory out) {
        out = abi.encodePacked(uint8(2), uint8(branches.length));
        for (uint256 i; i < branches.length; ++i) {
            out = abi.encodePacked(out, branches[i].amountIn, uint8(branches[i].steps.length));
            for (uint256 j; j < branches[i].steps.length; ++j) {
                LinearStep memory s = branches[i].steps[j];
                out = abi.encodePacked(out, s.adapterId, s.tokenOut, uint16(s.data.length), s.data);
            }
        }
    }

    function encodeV3Dag(uint8 flags, address[] memory intermediates, DagStep[] memory steps)
        internal
        pure
        returns (bytes memory out)
    {
        uint8 tokenCount = uint8(intermediates.length + 2);
        out = abi.encodePacked(uint8(4), flags, tokenCount);
        for (uint256 i; i < intermediates.length; ++i) {
            out = abi.encodePacked(out, intermediates[i]);
        }
        out = abi.encodePacked(out, uint8(steps.length));
        for (uint256 i; i < steps.length; ++i) {
            DagStep memory s = steps[i];
            out = abi.encodePacked(out, s.inIdx, s.outIdx, s.adapterId, s.shareBps, uint16(s.data.length), s.data);
        }
    }

    function singleStepLinear(uint8 flags, uint128 amountIn, uint16 adapterId, address tokenOut, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        LinearBranch[] memory branches = new LinearBranch[](1);
        branches[0].amountIn = amountIn;
        branches[0].steps = new LinearStep[](1);
        branches[0].steps[0] = LinearStep(adapterId, tokenOut, data);
        return encodeV3Linear(flags, branches);
    }

    function singleStepV2Linear(uint128 amountIn, uint16 adapterId, address tokenOut, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        LinearBranch[] memory branches = new LinearBranch[](1);
        branches[0].amountIn = amountIn;
        branches[0].steps = new LinearStep[](1);
        branches[0].steps[0] = LinearStep(adapterId, tokenOut, data);
        return encodeV2Linear(branches);
    }

    function packV2Pair(address factory) internal pure returns (bytes memory) {
        return abi.encodePacked(factory);
    }

    function packV3Pool(address factory, int24 key) internal pure returns (bytes memory) {
        return abi.encodePacked(factory, bytes3(uint24(key)));
    }

    function packLunya(address factory, uint8 poolType) internal pure returns (bytes memory) {
        return abi.encodePacked(factory, poolType);
    }

    function packLunya1B(uint8 poolType) internal pure returns (bytes memory) {
        return abi.encodePacked(poolType);
    }

    function packInfinityCL(uint24 fee, bytes32 parameters, uint160 limit) internal pure returns (bytes memory) {
        return abi.encodePacked(fee, parameters, limit);
    }

    function packInfinityCL5B(uint24 fee, uint16 tickSpacing) internal pure returns (bytes memory) {
        return abi.encodePacked(fee, tickSpacing);
    }

    function packInfinityCL25B(uint24 fee, uint16 tickSpacing, uint160 limit) internal pure returns (bytes memory) {
        return abi.encodePacked(fee, tickSpacing, limit);
    }

    function encodeInfinityCL(InfinityCLPoolKey memory key, uint160 limit) internal pure returns (bytes memory) {
        return abi.encode(key, limit);
    }
}
