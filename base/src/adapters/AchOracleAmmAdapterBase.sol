// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IElfoMofi {
    /// @notice Verified selector `0x9e61d496` on Base `0xf0f0F0F0FB0d738452EfD03A28e8be14C76d5f73` (void return).
    function swapWithContractBalance(
        address fromToken,
        address toToken,
        uint256 minAmountOut,
        address receiver,
        uint256 partnerId
    ) external;
}

interface ILiquidFiEntry {
    /// @notice Verified selector `0xf6465873` on Base `0x114b11ae066a7785452c4570b42fff1b7fa5b001`.
    function swapWithContractBalance(
        address fromToken,
        address toToken,
        uint256 minAmountOut,
        address receiver
    ) external returns (uint256 fromAmount, uint256 toAmount);
}

interface ISpireVault {
    /// @notice Verified selector `0x78892cea` on Base `0x96386042b06da6886a0d815c56dc52f5500c3f5c`.
    function QUOTE_TOKEN() external view returns (address);

    /// @notice Verified selector `0xd5bcb9b5` on Base `0x96386042b06da6886a0d815c56dc52f5500c3f5c`.
    function swap(
        address base,
        address tokenIn,
        uint256 amountIn,
        uint256 minAmountOut,
        address to
    ) external returns (uint256 amountOut);
}

/// @title AchOracleAmmAdapterBase (Adapter ID 22)
/// @notice Permissionless exact-input swaps across Oracle/Prop-AMM venues (`ElfoMofi`, `LiquidFi`, `Spire`) on Base.
/// @dev Accepts a compact 1-byte payload (`uint8 venue`):
///      - `0` (`VENUE_ELFOMOFI`): zero-approval PUSH via `swapWithContractBalance(tokenIn, tokenOut, 1, executor, 0)`.
///      - `1` (`VENUE_LIQUIDFI`): zero-approval PUSH via `swapWithContractBalance(tokenIn, tokenOut, 1, executor)`.
///      - `2` (`VENUE_SPIRE`): PULL via `forceApprove` + `swap(base, tokenIn, amountIn, 1, executor)` + approval reset.
contract AchOracleAmmAdapterBase is RouteAdapterBase {
    using SafeERC20 for IERC20;

    uint8 public constant VENUE_ELFOMOFI = 0;
    uint8 public constant VENUE_LIQUIDFI = 1;
    uint8 public constant VENUE_SPIRE = 2;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.oracleamm.ctx.swap");

    address public immutable elfoMofi;
    address public immutable liquidFi;
    address public immutable spire;

    error InvalidDependency();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error InvalidVenue();
    error VenueDisabled();
    error ZeroOutput();
    error LeftoverInput();

    constructor(address executor_, address elfoMofi_, address liquidFi_, address spire_) RouteAdapterBase(executor_) {
        if (elfoMofi_ == address(0) && liquidFi_ == address(0) && spire_ == address(0)) {
            revert InvalidDependency();
        }
        _validateVenue(elfoMofi_, executor_);
        _validateVenue(liquidFi_, executor_);
        _validateVenue(spire_, executor_);

        if (elfoMofi_ != address(0) && (elfoMofi_ == liquidFi_ || elfoMofi_ == spire_)) {
            revert InvalidDependency();
        }
        if (liquidFi_ != address(0) && liquidFi_ == spire_) {
            revert InvalidDependency();
        }

        elfoMofi = elfoMofi_;
        liquidFi = liquidFi_;
        spire = spire_;
    }

    function _validateVenue(address venue, address executor_) private view {
        if (venue != address(0)) {
            if (venue.code.length == 0 || venue == executor_ || venue == address(this)) {
                revert InvalidDependency();
            }
        }
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();
        if (data.length != 1) revert InvalidPayload();

        uint8 venue = uint8(data[0]);
        _tstore(CTX_SWAP, 1);

        if (venue == VENUE_ELFOMOFI) {
            address target = elfoMofi;
            if (target == address(0)) revert VenueDisabled();

            uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
            uint256 targetBeforeIn = IERC20(tokenIn).balanceOf(target);
            uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);

            _pay(tokenIn, target, amountIn);
            IElfoMofi(target).swapWithContractBalance(tokenIn, tokenOut, 1, executor, 0);

            if (IERC20(tokenOut).balanceOf(executor) <= beforeOut) revert ZeroOutput();
            if (IERC20(tokenIn).balanceOf(target) > targetBeforeIn) revert LeftoverInput();
            if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();
        } else if (venue == VENUE_LIQUIDFI) {
            address target = liquidFi;
            if (target == address(0)) revert VenueDisabled();

            uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
            uint256 targetBeforeIn = IERC20(tokenIn).balanceOf(target);
            uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);

            _pay(tokenIn, target, amountIn);
            (uint256 consumed, uint256 out) =
                ILiquidFiEntry(target).swapWithContractBalance(tokenIn, tokenOut, 1, executor);

            if (consumed < amountIn) revert LeftoverInput();
            if (IERC20(tokenIn).balanceOf(target) > targetBeforeIn) revert LeftoverInput();
            if (out == 0 || IERC20(tokenOut).balanceOf(executor) <= beforeOut) revert ZeroOutput();
            if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();
        } else if (venue == VENUE_SPIRE) {
            address target = spire;
            if (target == address(0)) revert VenueDisabled();

            address quoteToken = ISpireVault(target).QUOTE_TOKEN();
            if (quoteToken == address(0) || (tokenIn != quoteToken && tokenOut != quoteToken)) {
                revert InvalidTokens();
            }
            address base = tokenIn == quoteToken ? tokenOut : tokenIn;

            uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
            uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);

            _pay(tokenIn, address(this), amountIn);
            IERC20(tokenIn).forceApprove(target, amountIn);

            uint256 out = ISpireVault(target).swap(base, tokenIn, amountIn, 1, executor);

            IERC20(tokenIn).forceApprove(target, 0);

            if (out == 0 || IERC20(tokenOut).balanceOf(executor) <= beforeOut) revert ZeroOutput();
            if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();
        } else {
            revert InvalidVenue();
        }

        _tstore(CTX_SWAP, 0);
    }
}
