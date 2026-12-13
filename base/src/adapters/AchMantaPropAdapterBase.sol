// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IMantaPropRouterBase {
    function isActive(address tokenIn, address tokenOut) external view returns (bool);
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountOut);
}

/// @title AchMantaPropAdapterBase (Adapter ID 26)
/// @notice Permissionless zero-approval PUSH adapter for MantaAMMV2 and Syntropia Prop-AMM routers on Base Mainnet.
/// @dev Both verified non-proxy routers share an identical 6-argument `swap(...)` interface that consumes tokens
///      pre-transferred to the router contract (`IERC20.safeTransfer` / `Transfers.send` from `address(this)` to vault).
///      Accepts compact 1-byte payload (`uint8 venue`): `0` = `VENUE_MANTA`, `1` = `VENUE_SYNTROPIA`.
///      Owner (Safe) can disable/re-enable individual venues via `setVenueDisabled`; Operator has emergency
///      disable-only access via `disableVenue`, preventing a single venue issue from taking down both venues.
contract AchMantaPropAdapterBase is RouteAdapterBase, Ownable2Step {
    uint8 public constant VENUE_MANTA = 0;
    uint8 public constant VENUE_SYNTROPIA = 1;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.mantaprop.ctx.swap");

    address public immutable manta;
    address public immutable syntropia;
    address public operator;
    mapping(uint8 => bool) public venueDisabled;

    event VenueDisabledSet(uint8 indexed venue, bool disabled, address indexed caller);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);

    error Unauthorized();
    error OwnershipRequired();
    error InvalidDependency();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error InvalidVenue();
    error VenueDisabled();
    error PairInactive();
    error ZeroOutput();
    error OutputShortfall();
    error LeftoverInput();

    constructor(
        address executor_,
        address initialOwner_,
        address initialOperator_,
        address manta_,
        address syntropia_
    ) RouteAdapterBase(executor_) Ownable(initialOwner_) {
        if (
            initialOwner_ == address(0) || initialOwner_ == address(this) || initialOwner_ == executor_
                || initialOperator_ == address(this) || initialOperator_ == executor_
        ) revert InvalidDependency();
        if (manta_ == address(0) && syntropia_ == address(0)) revert InvalidDependency();
        _validateVenue(manta_, executor_);
        _validateVenue(syntropia_, executor_);
        if (manta_ != address(0) && manta_ == syntropia_) revert InvalidDependency();

        manta = manta_;
        syntropia = syntropia_;
        if (initialOperator_ != address(0)) {
            operator = initialOperator_;
            emit OperatorUpdated(address(0), initialOperator_);
        }
    }

    function _validateVenue(address venue, address executor_) private view {
        if (venue != address(0)) {
            if (venue.code.length == 0 || venue == executor_ || venue == address(this)) {
                revert InvalidDependency();
            }
        }
    }

    function setOperator(address newOperator) external onlyOwner {
        if (newOperator == address(this) || newOperator == executor) revert InvalidDependency();
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    /// @notice Safe owner may disable or re-enable a single prop-AMM venue without burning Adapter ID 26.
    function setVenueDisabled(uint8 venue, bool disabled) external onlyOwner {
        if (venue > VENUE_SYNTROPIA) revert InvalidVenue();
        venueDisabled[venue] = disabled;
        emit VenueDisabledSet(venue, disabled, msg.sender);
    }

    /// @notice Operator (or Safe owner) has immediate emergency disable-only access for a single venue.
    function disableVenue(uint8 venue) external {
        if (msg.sender != owner()) {
            if (operator == address(0) || msg.sender != operator) revert Unauthorized();
        }
        if (venue > VENUE_SYNTROPIA) revert InvalidVenue();
        venueDisabled[venue] = true;
        emit VenueDisabledSet(venue, true, msg.sender);
    }

    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRequired();
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();
        if (data.length != 1) revert InvalidPayload();

        uint8 venue = uint8(data[0]);
        address target;
        if (venue == VENUE_MANTA) {
            target = manta;
        } else if (venue == VENUE_SYNTROPIA) {
            target = syntropia;
        } else {
            revert InvalidVenue();
        }
        if (target == address(0) || venueDisabled[venue]) revert VenueDisabled();
        if (!IMantaPropRouterBase(target).isActive(tokenIn, tokenOut)) revert PairInactive();

        _tstore(CTX_SWAP, 1);

        uint256 beforeAdapterIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 beforeTargetIn = IERC20(tokenIn).balanceOf(target);
        uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);

        _pay(tokenIn, target, amountIn);
        uint256 out = IMantaPropRouterBase(target).swap(tokenIn, tokenOut, amountIn, 1, executor, block.timestamp);

        if (out == 0) revert ZeroOutput();
        if (IERC20(tokenOut).balanceOf(executor) < beforeOut + out) revert OutputShortfall();
        if (IERC20(tokenIn).balanceOf(target) > beforeTargetIn) revert LeftoverInput();
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeAdapterIn) revert LeftoverInput();

        _tstore(CTX_SWAP, 0);
    }
}
