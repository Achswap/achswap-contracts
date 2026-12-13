// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IBalancerV2Vault {
    enum SwapKind {
        GIVEN_IN,
        GIVEN_OUT
    }

    struct SingleSwap {
        bytes32 poolId;
        SwapKind kind;
        address assetIn;
        address assetOut;
        uint256 amount;
        bytes userData;
    }

    struct FundManagement {
        address sender;
        bool fromInternalBalance;
        address payable recipient;
        bool toInternalBalance;
    }

    function swap(
        SingleSwap memory singleSwap,
        FundManagement memory funds,
        uint256 limit,
        uint256 deadline
    ) external payable returns (uint256 amountCalculated);
}

/// @title AchBalancerV2AdapterBase (Adapter ID 17)
/// @notice Exact-input swaps on Balancer V2 Vault (including Gyroscope Dyn ECLP pools) on Base Mainnet.
/// @dev Accepts a compact 32-byte payload (`bytes32 poolId`), pulls `amountIn` via `executor.pay`,
///      resets vault allowance to zero immediately after the swap, and rejects zero output or leftover input.
contract AchBalancerV2AdapterBase is RouteAdapterBase {
    using SafeERC20 for IERC20;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.balancerv2.ctx.swap");

    IBalancerV2Vault public immutable vault;

    error InvalidDependency();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error ZeroOutput();
    error LeftoverInput();

    constructor(address executor_, address vault_) RouteAdapterBase(executor_) {
        if (vault_ == address(0) || vault_.code.length == 0 || vault_ == executor_ || vault_ == address(this)) {
            revert InvalidDependency();
        }
        vault = IBalancerV2Vault(vault_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();
        if (data.length != 32) revert InvalidPayload();

        bytes32 poolId = bytes32(data[:32]);
        if (poolId == bytes32(0)) revert InvalidPayload();

        _tstore(CTX_SWAP, 1);

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        _pay(tokenIn, address(this), amountIn);
        IERC20(tokenIn).forceApprove(address(vault), amountIn);

        uint256 out = vault.swap(
            IBalancerV2Vault.SingleSwap({
                poolId: poolId,
                kind: IBalancerV2Vault.SwapKind.GIVEN_IN,
                assetIn: tokenIn,
                assetOut: tokenOut,
                amount: amountIn,
                userData: ""
            }),
            IBalancerV2Vault.FundManagement({
                sender: address(this),
                fromInternalBalance: false,
                recipient: payable(executor),
                toInternalBalance: false
            }),
            1,
            block.timestamp
        );

        IERC20(tokenIn).forceApprove(address(vault), 0);

        if (out == 0) revert ZeroOutput();
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();

        _tstore(CTX_SWAP, 0);
    }
}
