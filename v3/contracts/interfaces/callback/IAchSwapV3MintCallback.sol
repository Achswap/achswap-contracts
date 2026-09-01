// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.5.0;

/// @title Callback for IAchSwapV3PoolActions#mint
/// @notice Any contract that calls IAchSwapV3PoolActions#mint must implement this interface
interface IAchSwapV3MintCallback {
    /// @notice Called to `msg.sender` after minting liquidity to a position from IAchSwapV3Pool#mint.
    /// @dev In the implementation you must pay the pool tokens owed for the minted liquidity.
    /// The caller of this method must be checked to be a AchSwapV3Pool deployed by the canonical AchSwapV3Factory.
    /// @param amount0Owed The amount of token0 due to the pool for the minted liquidity
    /// @param amount1Owed The amount of token1 due to the pool for the minted liquidity
    /// @param data Any data passed through by the caller via the IAchSwapV3PoolActions#mint call
    function AchSwapV3MintCallback(
        uint256 amount0Owed,
        uint256 amount1Owed,
        bytes calldata data
    ) external;
}
