// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IPoolManager, IUnlockCallback, PoolKey, Currency, BalanceDelta, BalanceDeltaLib} from "../interfaces/IShared.sol";
import {RouteAdapterV3Base} from "./RouteAdapterV3Base.sol";

/// @notice V4 execution for pools with or without hooks, under one immutable manager, for AchRouteExecutorV3.
/// @dev Arc dual-balance USDC (`nativeAlias`, `nativeScale`): routes carry USDC as `nativeAlias`; native pools
///      (`address(0)`) settle `amountIn * nativeScale` from this adapter's native balance, deliver whole-scale native
///      output straight to `executor`, and hold any sub-`nativeScale` dust for `sweepNativeDust`.
contract AchV4HookAdapterV3 is RouteAdapterV3Base, Ownable2Step, ReentrancyGuardTransient, IUnlockCallback {
    IPoolManager public immutable poolManager;
    address public immutable nativeAlias;
    uint256 public immutable nativeScale;
    address public operator;
    mapping(address => bool) public deniedHook;

    uint256 public constant MAX_HOOK_DATA = 1024;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    bytes32 private constant CTX_CALLBACK = keccak256("achswap.v4hook3.ctx.callback");

    struct CallbackData {
        PoolKey key;
        bool zeroForOne;
        uint160 limit;
        bytes hookData;
        uint256 amountIn;
        address tokenIn;
    }

    error Unauthorized();
    error InvalidConfig();
    error OwnershipRequired();
    error InvalidHook();
    error InvalidOrder();
    error InvalidSpacing();
    error HookDenied();
    error InvalidHookData();
    error InvalidInputToken();
    error InvalidOutputToken();
    error InvalidAmount();
    error InvalidPriceLimit();
    error ActiveCallback();
    error MissingCallback();
    error NotManager();
    error InvalidCallbackContext();
    error PartialFill();
    error ZeroOutput();
    error InvalidRecipient();
    error NativeTransferFailed();

    event HookDeniedSet(address indexed hook, bool denied);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event NativeDustSwept(address indexed to, uint256 amount);

    constructor(
        address executor_,
        address manager_,
        address nativeAlias_,
        uint256 nativeScale_,
        address initialOwner_,
        address initialOperator_
    ) RouteAdapterV3Base(executor_) Ownable(initialOwner_) {
        if (
            manager_.code.length == 0 || initialOwner_ == address(0) || initialOwner_ == address(this)
                || initialOwner_ == executor_ || initialOwner_ == manager_ || initialOwner_ == nativeAlias_
                || initialOperator_ == address(this) || initialOperator_ == executor_
                || initialOperator_ == manager_ || initialOperator_ == nativeAlias_
        ) {
            revert InvalidConfig();
        }
        if (nativeAlias_ == address(0) || nativeScale_ == 0 || nativeScale_ > 1e18) revert InvalidConfig();
        poolManager = IPoolManager(manager_);
        nativeAlias = nativeAlias_;
        nativeScale = nativeScale_;
        operator = initialOperator_;
        if (initialOperator_ != address(0)) {
            emit OperatorUpdated(address(0), initialOperator_);
        }
    }

    function setOperator(address newOperator) external onlyOwner {
        if (
            newOperator == address(this) || newOperator == executor || newOperator == address(poolManager)
                || newOperator == nativeAlias
        ) {
            revert InvalidConfig();
        }
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    /// @notice Incident response: denying a hook takes effect immediately on the next swap.
    ///         Owner may both deny and re-allow; `operator` may ONLY deny (`denied == true`).
    function setHookDenied(address hook, bool denied) external {
        if (msg.sender != owner()) {
            if (operator == address(0) || msg.sender != operator || !denied) revert Unauthorized();
        }
        if (hook == address(0)) revert InvalidHook();
        deniedHook[hook] = denied;
        emit HookDeniedSet(hook, denied);
    }

    /// @notice Sweep sub-`nativeScale` native USDC dust retained in this adapter to `to`.
    function sweepNativeDust(address to) external onlyOwner nonReentrant {
        if (
            to == address(0) || to == address(this) || to == executor || to == address(poolManager)
                || to == nativeAlias
        ) {
            revert InvalidRecipient();
        }
        uint256 amount = address(this).balance;
        if (amount == 0) revert ZeroOutput();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
        emit NativeDustSwept(to, amount);
    }

    /// @notice Hook incident response must remain available; use two-step ownership transfer.
    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRequired();
    }

    function _token(Currency currency) private view returns (address) {
        address c = Currency.unwrap(currency);
        return c == address(0) ? nativeAlias : c;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_CALLBACK) != 0) revert ActiveCallback();
        (PoolKey memory key, bool direction, uint160 limit, bytes memory hookData) =
            abi.decode(data, (PoolKey, bool, uint160, bytes));
        if (Currency.unwrap(key.currency0) >= Currency.unwrap(key.currency1)) revert InvalidOrder();
        if (key.tickSpacing <= 0 || key.tickSpacing > type(int16).max) revert InvalidSpacing();
        if (key.hooks != address(0) && deniedHook[key.hooks]) revert HookDenied();
        if (hookData.length > MAX_HOOK_DATA || (key.hooks == address(0) && hookData.length != 0)) {
            revert InvalidHookData();
        }
        if (tokenIn != _token(direction ? key.currency0 : key.currency1)) revert InvalidInputToken();
        if (tokenOut != _token(direction ? key.currency1 : key.currency0)) revert InvalidOutputToken();

        uint256 specified =
            Currency.unwrap(direction ? key.currency0 : key.currency1) == address(0) ? amountIn * nativeScale : amountIn;
        if (amountIn == 0 || specified > uint256(uint128(type(int128).max))) revert InvalidAmount();
        if (limit == 0) limit = direction ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1;
        if (limit <= MIN_SQRT_RATIO || limit >= MAX_SQRT_RATIO) revert InvalidPriceLimit();

        bytes memory callback = abi.encode(CallbackData(key, direction, limit, hookData, amountIn, tokenIn));
        _tstore(CTX_CALLBACK, uint256(keccak256(callback)));
        poolManager.unlock(callback);
        if (_tload(CTX_CALLBACK) != 0) revert MissingCallback();
    }

    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotManager();
        uint256 expected = _tload(CTX_CALLBACK);
        if (expected == 0 || uint256(keccak256(rawData)) != expected) revert InvalidCallbackContext();
        _tstore(CTX_CALLBACK, 0);

        CallbackData memory d = abi.decode(rawData, (CallbackData));

        Currency currencyIn = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency currencyOut = d.zeroForOne ? d.key.currency1 : d.key.currency0;
        bool nativeIn = Currency.unwrap(currencyIn) == address(0);
        uint256 specified = nativeIn ? d.amountIn * nativeScale : d.amountIn;

        BalanceDelta delta = poolManager.swap(
            d.key, IPoolManager.SwapParams(d.zeroForOne, -int256(specified), d.limit), d.hookData
        );
        int128 deltaIn = d.zeroForOne ? BalanceDeltaLib.amount0(delta) : BalanceDeltaLib.amount1(delta);
        int128 deltaOut = d.zeroForOne ? BalanceDeltaLib.amount1(delta) : BalanceDeltaLib.amount0(delta);
        if (deltaIn >= 0 || deltaOut <= 0 || uint256(-int256(deltaIn)) != specified) revert PartialFill();

        poolManager.sync(currencyIn);
        if (nativeIn) {
            _pay(d.tokenIn, address(this), d.amountIn);
            poolManager.settle{value: specified}();
        } else {
            _pay(d.tokenIn, address(poolManager), d.amountIn);
            poolManager.settle();
        }
        if (Currency.unwrap(currencyOut) == address(0)) {
            uint256 outWei = uint256(uint128(deltaOut));
            uint256 dust = outWei % nativeScale;
            uint256 whole = outWei - dust;
            if (whole == 0) revert ZeroOutput();
            poolManager.take(currencyOut, executor, whole);
            if (dust != 0) poolManager.take(currencyOut, address(this), dust);
        } else {
            poolManager.take(currencyOut, executor, uint256(uint128(deltaOut)));
        }
        return "";
    }

    receive() external payable {
        if (msg.sender != address(poolManager)) revert NotManager();
    }
}
