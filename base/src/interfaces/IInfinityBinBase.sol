// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

/// @dev PancakeSwap Infinity Bin (LBAMM) six-word pool key.
struct BinPoolKey {
    address currency0;
    address currency1;
    address hooks;
    address poolManager;
    uint24 fee;
    bytes32 parameters;
}

interface IBinPoolManager {
    function vault() external view returns (address);
    function swap(BinPoolKey memory key, bool swapForY, int128 amountSpecified, bytes calldata hookData)
        external
        returns (int256 delta);
}
