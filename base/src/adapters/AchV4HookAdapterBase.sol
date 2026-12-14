// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IWETH9} from "../interfaces/IWETH9.sol";
import {IPoolManager, IUnlockCallback, PoolKey, Currency, BalanceDelta, BalanceDeltaLib} from "../interfaces/ISharedBase.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

/// @title AchV4HookAdapterBase (Adapter ID 4)
/// @notice Uniswap V4 PoolManager adapter for Base Mainnet with true native ETH (`currency0 == address(0)`)
///         WETH9 unwrap/wrap bridging inside `unlockCallback`, Owner (Safe) + Operator (deny-only) hook
///         deny-list, and compact 7B/27B calldata encoding alongside legacy 288B+ ABI payloads.
contract AchV4HookAdapterBase is RouteAdapterBase, Ownable2Step, IUnlockCallback {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_HOOK_DATA = 1024;
    uint8 public constant FLAG_COMPACT = 0x80;
    uint8 public constant FLAG_NATIVE_ETH = 0x01;
    uint8 public constant FLAG_HAS_HOOKS = 0x04;
    uint8 public constant FLAG_HAS_LIMIT = 0x08;
    uint8 public constant FLAG_HAS_HOOK_DATA = 0x10;
    uint8 private constant ALLOWED_COMPACT_FLAGS =
        FLAG_COMPACT | FLAG_NATIVE_ETH | FLAG_HAS_HOOKS | FLAG_HAS_LIMIT | FLAG_HAS_HOOK_DATA;

    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    bytes32 private constant CTX_CALLBACK = keccak256("achswap.base.v4hook.ctx.callback");

    IPoolManager public immutable poolManager;
    IWETH9 public immutable WETH;
    address public operator;
    mapping(address => bool) public deniedHook;

    struct CallbackData {
        PoolKey key;
        bool zeroForOne;
        uint160 limit;
        bytes hookData;
        uint256 amountIn;
    }

    event HookDenied(address indexed hook, bool denied);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);

    error Unauthorized();
    error InvalidDependency();
    error InvalidPayload();
    error InvalidHook();
    error OwnershipRequired();
    error InvalidOrder();
    error InvalidTickSpacing();
    error HookIsDenied();
    error InvalidHookData();
    error InvalidTokens();
    error InvalidAmount();
    error InvalidPriceLimit();
    error ActiveCallback();
    error MissingCallback();
    error NotPoolManager();
    error InvalidCallbackContext();
    error PartialFill();
    error SettlementFailed();
    error InvalidNativeSender();

    constructor(address executor_, address manager_, address weth_, address initialOwner_, address initialOperator_)
        RouteAdapterBase(executor_)
        Ownable(initialOwner_)
    {
        if (
            manager_.code.length == 0 || weth_ == address(0) || weth_.code.length == 0
                || initialOwner_ == address(0) || initialOwner_ == address(this)
                || initialOwner_ == executor_ || initialOwner_ == manager_ || initialOwner_ == weth_
                || initialOperator_ == address(this) || initialOperator_ == executor_
                || initialOperator_ == manager_ || initialOperator_ == weth_
        ) revert InvalidDependency();
        poolManager = IPoolManager(manager_);
        WETH = IWETH9(weth_);
        if (initialOperator_ != address(0)) {
            operator = initialOperator_;
            emit OperatorUpdated(address(0), initialOperator_);
        }
    }

    function setOperator(address newOperator) external onlyOwner {
        if (
            newOperator == address(this) || newOperator == executor || newOperator == address(poolManager)
                || newOperator == address(WETH)
        ) revert InvalidDependency();
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    function setHookDenied(address hook, bool denied) external {
        if (msg.sender != owner()) {
            if (operator == address(0) || msg.sender != operator || !denied) revert Unauthorized();
        }
        if (hook == address(0)) revert InvalidHook();
        deniedHook[hook] = denied;
        emit HookDenied(hook, denied);
    }

    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRequired();
    }

    function _token(Currency currency) private view returns (address) {
        address c = Currency.unwrap(currency);
        return c == address(0) ? address(WETH) : c;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_CALLBACK) != 0) revert ActiveCallback();
        if (amountIn == 0 || amountIn > uint256(uint128(type(int128).max))) revert InvalidAmount();
        if (data.length == 0) revert InvalidPayload();

        (PoolKey memory key, bool direction, uint160 limit, bytes memory hookData) =
            _decodePayload(tokenIn, tokenOut, data);

        if (key.tickSpacing <= 0 || key.tickSpacing > type(int16).max) revert InvalidTickSpacing();
        if (key.hooks != address(0) && deniedHook[key.hooks]) revert HookIsDenied();

        if (limit == 0) limit = direction ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1;
        if (limit <= MIN_SQRT_RATIO || limit >= MAX_SQRT_RATIO) revert InvalidPriceLimit();

        bytes memory callback = abi.encode(CallbackData(key, direction, limit, hookData, amountIn));
        _tstore(CTX_CALLBACK, uint256(keccak256(callback)));
        poolManager.unlock(callback);
        if (_tload(CTX_CALLBACK) != 0) revert MissingCallback();
    }

    function _decodePayload(address tokenIn, address tokenOut, bytes calldata data)
        private
        view
        returns (PoolKey memory key, bool direction, uint160 limit, bytes memory hookData)
    {
        if ((uint8(data[0]) & FLAG_COMPACT) != 0) {
            if (data.length < 7) revert InvalidPayload();
            uint8 flags = uint8(data[0]);
            if ((flags & ~ALLOWED_COMPACT_FLAGS) != 0) revert InvalidPayload();

            uint24 fee = uint24(bytes3(data[1:4]));
            int24 tickSpacing = int24(uint24(bytes3(data[4:7])));
            uint256 offset = 7;

            address hooks;
            if ((flags & FLAG_HAS_HOOKS) != 0) {
                if (data.length < offset + 20) revert InvalidPayload();
                hooks = address(bytes20(data[offset:offset + 20]));
                if (hooks == address(0)) revert InvalidHook();
                offset += 20;
            }

            if ((flags & FLAG_HAS_LIMIT) != 0) {
                if (data.length < offset + 20) revert InvalidPayload();
                limit = uint160(bytes20(data[offset:offset + 20]));
                if (limit <= MIN_SQRT_RATIO || limit >= MAX_SQRT_RATIO) revert InvalidPriceLimit();
                offset += 20;
            }

            if ((flags & FLAG_HAS_HOOK_DATA) != 0) {
                if ((flags & FLAG_HAS_HOOKS) == 0) revert InvalidHookData();
                uint256 hookDataLen = data.length - offset;
                if (hookDataLen == 0 || hookDataLen > MAX_HOOK_DATA) revert InvalidHookData();
                hookData = data[offset:];
            } else if (data.length != offset) {
                revert InvalidPayload();
            }

            (Currency c0, Currency c1, bool zeroForOne) =
                _deriveCurrencies(tokenIn, tokenOut, (flags & FLAG_NATIVE_ETH) != 0);
            key = PoolKey(c0, c1, fee, tickSpacing, hooks);
            direction = zeroForOne;
        } else {
            if (data.length < 288) revert InvalidPayload();
            (key, direction, limit, hookData) = abi.decode(data, (PoolKey, bool, uint160, bytes));
            if (Currency.unwrap(key.currency0) >= Currency.unwrap(key.currency1)) revert InvalidOrder();
            if (hookData.length > MAX_HOOK_DATA || (key.hooks == address(0) && hookData.length != 0)) {
                revert InvalidHookData();
            }
            address expectedIn = _token(direction ? key.currency0 : key.currency1);
            address expectedOut = _token(direction ? key.currency1 : key.currency0);
            if (tokenIn != expectedIn || tokenOut != expectedOut || expectedIn == expectedOut) revert InvalidTokens();
        }
    }

    function _deriveCurrencies(address tokenIn, address tokenOut, bool nativeEth)
        private
        view
        returns (Currency c0, Currency c1, bool zeroForOne)
    {
        if (tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0)) revert InvalidTokens();
        if (nativeEth) {
            address wethAddr = address(WETH);
            if (tokenIn == wethAddr) {
                c0 = Currency.wrap(address(0));
                c1 = Currency.wrap(tokenOut);
                zeroForOne = true;
            } else if (tokenOut == wethAddr) {
                c0 = Currency.wrap(address(0));
                c1 = Currency.wrap(tokenIn);
                zeroForOne = false;
            } else {
                revert InvalidTokens();
            }
        } else if (tokenIn < tokenOut) {
            c0 = Currency.wrap(tokenIn);
            c1 = Currency.wrap(tokenOut);
            zeroForOne = true;
        } else {
            c0 = Currency.wrap(tokenOut);
            c1 = Currency.wrap(tokenIn);
            zeroForOne = false;
        }
    }

    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        uint256 expected = _tload(CTX_CALLBACK);
        if (expected == 0 || uint256(keccak256(rawData)) != expected) revert InvalidCallbackContext();
        _tstore(CTX_CALLBACK, 0);

        CallbackData memory d = abi.decode(rawData, (CallbackData));

        Currency currencyIn = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency currencyOut = d.zeroForOne ? d.key.currency1 : d.key.currency0;

        BalanceDelta delta =
            poolManager.swap(d.key, IPoolManager.SwapParams(d.zeroForOne, -int256(d.amountIn), d.limit), d.hookData);
        int128 deltaIn = d.zeroForOne ? BalanceDeltaLib.amount0(delta) : BalanceDeltaLib.amount1(delta);
        int128 deltaOut = d.zeroForOne ? BalanceDeltaLib.amount1(delta) : BalanceDeltaLib.amount0(delta);
        if (deltaIn >= 0 || deltaOut <= 0 || uint256(-int256(deltaIn)) != d.amountIn) revert PartialFill();

        poolManager.sync(currencyIn);
        if (Currency.unwrap(currencyIn) == address(0)) {
            _pay(address(WETH), address(this), d.amountIn);
            WETH.withdraw(d.amountIn);
            if (poolManager.settle{value: d.amountIn}() != d.amountIn) revert SettlementFailed();
        } else {
            _pay(Currency.unwrap(currencyIn), address(poolManager), d.amountIn);
            if (poolManager.settle() != d.amountIn) revert SettlementFailed();
        }

        uint256 outAmount = uint256(uint128(deltaOut));
        if (Currency.unwrap(currencyOut) == address(0)) {
            poolManager.take(currencyOut, address(this), outAmount);
            WETH.deposit{value: outAmount}();
            IERC20(address(WETH)).safeTransfer(executor, outAmount);
        } else {
            poolManager.take(currencyOut, executor, outAmount);
        }
        return "";
    }

    receive() external payable {
        if (msg.sender != address(WETH) && msg.sender != address(poolManager)) revert InvalidNativeSender();
    }
}
