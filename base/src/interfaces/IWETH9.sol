// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

/// @notice Minimal canonical WETH9 interface used on Base Mainnet (8453).
interface IWETH9 {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
    function balanceOf(address account) external view returns (uint256);
}
