// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IForteLPTokenBase {
    function isPoolAllowed(address pool) external view returns (bool);
}

interface IFortePoolBase {
    function lpToken() external view returns (address);
    function xToken() external view returns (address);
    function yToken() external view returns (address);
    function swap(address _tokenIn, uint256 _amountIn, uint256 _minOut, address _recipient, uint256 _expires)
        external
        returns (uint256 amountOut, uint256 lpFeeAmount, uint256 protocolFeeAmount);
}

/// @title AchForteAdapterBase (Adapter ID 27)
/// @notice Direct exact-input swaps on Forte Dynamic AMM (`ALTBCPool`) pools on Base Mainnet (8453),
///         verified on-chain via Forte's canonical `LPToken.isPoolAllowed(pool)` registry (`0x245d…3c70`),
///         backed by `ALTBCFactory` (`0xd5a8…f238`, immutable bytecode).
/// @dev Accepts compact 20-byte payload (`address pool`) or 32-byte ABI-encoded `address pool`.
///      Enforces EIP-1153 transient reentrancy lock, bidirectional `pool.lpToken() == lpToken` check,
///      explicit `(xToken, yToken)` pair verification, exact-amount approval with `forceApprove(..., 0)`
///      cleanup, exact output credit measurement on the executor, and zero stranded input on the adapter.
contract AchForteAdapterBase is RouteAdapterBase {
    using SafeERC20 for IERC20;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.forte.ctx.swap");

    IForteLPTokenBase public immutable lpToken;

    error InvalidDependency();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error PoolNotFound();
    error InvalidPool();
    error ZeroOutput();
    error OutputShortfall();
    error LeftoverInput();

    constructor(address executor_, address lpToken_) RouteAdapterBase(executor_) {
        if (lpToken_ == address(0) || lpToken_.code.length == 0 || lpToken_ == executor_ || lpToken_ == address(this)) {
            revert InvalidDependency();
        }
        lpToken = IForteLPTokenBase(lpToken_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();

        address pool;
        if (data.length == 20) {
            pool = address(bytes20(data[:20]));
        } else if (data.length == 32) {
            pool = abi.decode(data, (address));
        } else {
            revert InvalidPayload();
        }

        if (
            pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)
                || !lpToken.isPoolAllowed(pool)
        ) {
            revert PoolNotFound();
        }

        if (IFortePoolBase(pool).lpToken() != address(lpToken)) revert InvalidPool();

        address xTok = IFortePoolBase(pool).xToken();
        address yTok = IFortePoolBase(pool).yToken();
        if (!((tokenIn == xTok && tokenOut == yTok) || (tokenIn == yTok && tokenOut == xTok))) {
            revert InvalidTokens();
        }

        _tstore(CTX_SWAP, 1);

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);

        _pay(tokenIn, address(this), amountIn);
        IERC20(tokenIn).forceApprove(pool, amountIn);

        (uint256 amountOut,,) = IFortePoolBase(pool).swap(tokenIn, amountIn, 1, executor, block.timestamp);

        if (amountOut == 0) revert ZeroOutput();
        if (IERC20(tokenOut).balanceOf(executor) < beforeOut + amountOut) revert OutputShortfall();

        IERC20(tokenIn).forceApprove(pool, 0);
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();

        _tstore(CTX_SWAP, 0);
    }
}
