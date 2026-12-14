// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface ISparkPSM3 {
    function usdc() external view returns (address);
    function usds() external view returns (address);
    function susds() external view returns (address);
    function swapExactIn(
        address assetIn,
        address assetOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address receiver,
        uint256 referralCode
    ) external returns (uint256 amountOut);
}

/// @title AchSkyPSM3AdapterBase (Adapter ID 16)
/// @notice Direct exact-input swaps across Sky / Spark PSM3 (`USDC` / `USDS` / `sUSDS`) on Base Mainnet.
/// @dev Accepts exact 0-byte payload. Verifies both tokens belong to the immutable `{USDC, USDS, SUSDS}`
///      triplet queried from `psm3`, enforces EIP-1153 transient reentrancy lock, resets approvals via
///      `forceApprove(..., 0)`, and enforces exact input balance conservation.
contract AchSkyPSM3AdapterBase is RouteAdapterBase {
    using SafeERC20 for IERC20;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.skypsm3.ctx.swap");

    ISparkPSM3 public immutable psm3;
    address public immutable USDC;
    address public immutable USDS;
    address public immutable SUSDS;

    error InvalidDependency();
    error InvalidPayload();
    error InvalidAmount();
    error InvalidTokens();
    error ActiveSwap();
    error ZeroOutput();
    error LeftoverInput();

    constructor(address executor_, address psm3_) RouteAdapterBase(executor_) {
        if (psm3_ == address(0) || psm3_.code.length == 0 || psm3_ == executor_ || psm3_ == address(this)) {
            revert InvalidDependency();
        }
        address usdc_ = ISparkPSM3(psm3_).usdc();
        address usds_ = ISparkPSM3(psm3_).usds();
        address susds_ = ISparkPSM3(psm3_).susds();
        if (
            usdc_ == address(0) || usds_ == address(0) || susds_ == address(0) || usdc_.code.length == 0
                || usds_.code.length == 0 || susds_.code.length == 0 || usdc_ == usds_ || usdc_ == susds_
                || usds_ == susds_ || usdc_ == executor_ || usds_ == executor_ || susds_ == executor_
                || usdc_ == address(this) || usds_ == address(this) || susds_ == address(this) || usdc_ == psm3_
                || usds_ == psm3_ || susds_ == psm3_
        ) revert InvalidDependency();

        psm3 = ISparkPSM3(psm3_);
        USDC = usdc_;
        USDS = usds_;
        SUSDS = susds_;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (data.length != 0) revert InvalidPayload();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == tokenOut || !_isSupportedToken(tokenIn) || !_isSupportedToken(tokenOut)) {
            revert InvalidTokens();
        }

        _tstore(CTX_SWAP, 1);

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        _pay(tokenIn, address(this), amountIn);
        IERC20(tokenIn).forceApprove(address(psm3), amountIn);
        uint256 out = psm3.swapExactIn(tokenIn, tokenOut, amountIn, 1, executor, 0);
        IERC20(tokenIn).forceApprove(address(psm3), 0);
        if (out == 0) revert ZeroOutput();
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();

        _tstore(CTX_SWAP, 0);
    }

    function _isSupportedToken(address token) private view returns (bool) {
        return token == USDC || token == USDS || token == SUSDS;
    }
}
