// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IWETH9} from "../interfaces/IWETH9.sol";
import {Currency, BalanceDelta, BalanceDeltaLib} from "../interfaces/ISharedBase.sol";
import {InfinityCLPoolKey, IInfinityCLManager, IInfinityVault, IInfinityLockCallback}
    from "../interfaces/IInfinityCLBase.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

/// @title AchInfinityCLAdapterBase (Adapter ID 8)
/// @notice Exact-input PancakeSwap Infinity CL execution for Base Mainnet supporting fixed-fee hookless pools,
///         dynamic-fee & hooked pools with Safe owner + deny-only operator `deniedHook` guard, true native ETH
///         (`currency0 == address(0)`) WETH9 unwrap/wrap bridging inside `lockAcquired`, legacy 6B/26B hookless
///         compact payloads, Compact V2 payloads, and 224B/288B+ ABI payloads.
contract AchInfinityCLAdapterBase is RouteAdapterBase, Ownable2Step, IInfinityLockCallback {
    using SafeERC20 for IERC20;

    uint24 public constant DYNAMIC_FEE_FLAG = 0x800000;
    uint256 public constant MAX_HOOK_DATA = 1024;
    uint8 public constant FLAG_COMPACT_V2 = 0x80;
    uint8 public constant FLAG_NATIVE_ETH = 0x01;
    uint8 public constant FLAG_HAS_HOOKS = 0x04;
    uint8 public constant FLAG_HAS_LIMIT = 0x08;
    uint8 public constant FLAG_HAS_HOOK_DATA = 0x10;

    uint8 private constant FLAG_LEGACY_HAS_LIMIT = 0x02;
    uint8 private constant ALLOWED_V2_FLAGS =
        FLAG_COMPACT_V2 | FLAG_NATIVE_ETH | FLAG_HAS_HOOKS | FLAG_HAS_LIMIT | FLAG_HAS_HOOK_DATA;
    uint256 private constant ALLOWED_HOOK_BITMAP_MASK = 0x3fff;

    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    bytes32 private constant CTX_CALLBACK = keccak256("achswap.base.infinity.cl.callback");

    IInfinityVault public immutable vault;
    IInfinityCLManager public immutable poolManager;
    IWETH9 public immutable WETH;
    address public operator;
    mapping(address => bool) public deniedHook;

    struct CallbackData {
        InfinityCLPoolKey key;
        bool zeroForOne;
        uint160 limit;
        bytes hookData;
        uint256 amountIn;
    }

    event HookDenied(address indexed hook, bool denied);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);

    error Unauthorized();
    error InvalidDependency();
    error OwnershipRequired();
    error InvalidHook();
    error HookIsDenied();
    error InvalidHookData();
    error InvalidPayload();
    error InvalidAmount();
    error ActiveCallback();
    error MissingCallback();
    error InvalidCurrencies();
    error InvalidManager();
    error HookOrFeeUnsupported();
    error InvalidParameters();
    error InvalidTokens();
    error InvalidPriceLimit();
    error NotVault();
    error InvalidCallbackContext();
    error PartialFill();
    error VaultDeltaMismatch();
    error SettlementFailed();
    error UnsettledVault();
    error InvalidNativeSender();

    constructor(
        address executor_,
        address vault_,
        address poolManager_,
        address weth_,
        address initialOwner_,
        address initialOperator_
    ) RouteAdapterBase(executor_) Ownable(initialOwner_) {
        if (
            vault_ == address(0) || vault_.code.length == 0 || poolManager_ == address(0)
                || poolManager_.code.length == 0 || weth_ == address(0) || weth_.code.length == 0
                || vault_ == executor_ || vault_ == poolManager_ || vault_ == weth_
                || poolManager_ == executor_ || poolManager_ == weth_ || weth_ == executor_
                || IInfinityCLManager(poolManager_).vault() != vault_
                || initialOwner_ == address(0) || initialOwner_ == address(this)
                || initialOwner_ == executor_ || initialOwner_ == vault_
                || initialOwner_ == poolManager_ || initialOwner_ == weth_
                || initialOperator_ == address(this) || initialOperator_ == executor_
                || initialOperator_ == vault_ || initialOperator_ == poolManager_
                || initialOperator_ == weth_
        ) revert InvalidDependency();
        vault = IInfinityVault(vault_);
        poolManager = IInfinityCLManager(poolManager_);
        WETH = IWETH9(weth_);
        if (initialOperator_ != address(0)) {
            operator = initialOperator_;
            emit OperatorUpdated(address(0), initialOperator_);
        }
    }

    function setOperator(address newOperator) external onlyOwner {
        if (
            newOperator == address(this) || newOperator == executor || newOperator == address(vault)
                || newOperator == address(poolManager) || newOperator == address(WETH)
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

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_CALLBACK) != 0) revert ActiveCallback();
        if (amountIn == 0 || amountIn > uint256(uint128(type(int128).max))) revert InvalidAmount();
        if (data.length == 0) revert InvalidPayload();

        (InfinityCLPoolKey memory key, bool direction, uint160 limit, bytes memory hookData) =
            _decodePayload(tokenIn, tokenOut, data);
        _validatePoolKey(key, hookData);

        if (limit == 0) limit = direction ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1;
        if (limit <= MIN_SQRT_RATIO || limit >= MAX_SQRT_RATIO) revert InvalidPriceLimit();

        bytes memory callback = abi.encode(CallbackData(key, direction, limit, hookData, amountIn));
        _tstore(CTX_CALLBACK, uint256(keccak256(callback)));
        vault.lock(callback);
        if (_tload(CTX_CALLBACK) != 0) revert MissingCallback();
    }

    function _decodePayload(address tokenIn, address tokenOut, bytes calldata data)
        private
        view
        returns (InfinityCLPoolKey memory key, bool direction, uint160 limit, bytes memory hookData)
    {
        uint8 flags = uint8(data[0]);
        if ((flags & FLAG_COMPACT_V2) != 0) {
            if (data.length < 7) revert InvalidPayload();
            if ((flags & ~ALLOWED_V2_FLAGS) != 0) revert InvalidPayload();

            uint24 fee = uint24(bytes3(data[1:4]));
            int24 tickSpacing = int24(uint24(bytes3(data[4:7])));
            if (tickSpacing <= 0 || tickSpacing > type(int16).max) revert InvalidParameters();
            uint256 offset = 7;

            address hooks;
            bytes32 parameters;
            if ((flags & FLAG_HAS_HOOKS) != 0) {
                if (data.length < offset + 22) revert InvalidPayload();
                hooks = address(bytes20(data[offset:offset + 20]));
                if (hooks == address(0)) revert InvalidHook();
                uint16 hooksBitmap = uint16(bytes2(data[offset + 20:offset + 22]));
                if ((uint256(hooksBitmap) & ~ALLOWED_HOOK_BITMAP_MASK) != 0) revert InvalidParameters();
                parameters = bytes32((uint256(uint24(tickSpacing)) << 16) | uint256(hooksBitmap));
                offset += 22;
            } else {
                parameters = bytes32(uint256(uint24(tickSpacing)) << 16);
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
            key = InfinityCLPoolKey({
                currency0: c0,
                currency1: c1,
                hooks: hooks,
                poolManager: address(poolManager),
                fee: fee,
                parameters: parameters
            });
            direction = zeroForOne;
        } else if (data.length == 6 || data.length == 26) {
            uint8 allowedLegacyFlags = data.length == 26 ? (FLAG_NATIVE_ETH | FLAG_LEGACY_HAS_LIMIT) : FLAG_NATIVE_ETH;
            if ((flags & ~allowedLegacyFlags) != 0) revert InvalidPayload();

            uint24 fee = uint24(bytes3(data[1:4]));
            uint16 tickSpacing = uint16(bytes2(data[4:6]));
            if (fee >= 1_000_000) revert HookOrFeeUnsupported();
            if (tickSpacing == 0 || tickSpacing > uint16(type(int16).max)) revert InvalidParameters();
            if (data.length == 26) {
                limit = uint160(bytes20(data[6:26]));
            }

            (Currency c0, Currency c1, bool zeroForOne) =
                _deriveCurrencies(tokenIn, tokenOut, (flags & FLAG_NATIVE_ETH) != 0);
            key = InfinityCLPoolKey({
                currency0: c0,
                currency1: c1,
                hooks: address(0),
                poolManager: address(poolManager),
                fee: fee,
                parameters: bytes32(uint256(uint24(tickSpacing)) << 16)
            });
            direction = zeroForOne;
        } else if (data.length == 224) {
            (key, limit) = abi.decode(data, (InfinityCLPoolKey, uint160));
            direction = _resolveDirectionFromKey(key.currency0, key.currency1, tokenIn, tokenOut);
        } else if (data.length >= 288) {
            (key, limit, hookData) = abi.decode(data, (InfinityCLPoolKey, uint160, bytes));
            direction = _resolveDirectionFromKey(key.currency0, key.currency1, tokenIn, tokenOut);
        } else {
            revert InvalidPayload();
        }
    }

    function _resolveDirectionFromKey(Currency currency0, Currency currency1, address tokenIn, address tokenOut)
        private
        view
        returns (bool direction)
    {
        address raw0 = Currency.unwrap(currency0);
        address raw1 = Currency.unwrap(currency1);
        if (raw0 >= raw1) revert InvalidCurrencies();
        address tok0 = raw0 == address(0) ? address(WETH) : raw0;
        if (tok0 == raw1) revert InvalidCurrencies();
        direction = tokenIn == tok0;
        if (!((direction && tokenOut == raw1) || (tokenIn == raw1 && tokenOut == tok0))) revert InvalidTokens();
    }

    function _validatePoolKey(InfinityCLPoolKey memory key, bytes memory hookData) private view {
        address raw0 = Currency.unwrap(key.currency0);
        address raw1 = Currency.unwrap(key.currency1);
        if (raw0 >= raw1) revert InvalidCurrencies();
        address tok0 = raw0 == address(0) ? address(WETH) : raw0;
        if (tok0 == raw1) revert InvalidCurrencies();

        if (key.poolManager != address(poolManager)) revert InvalidManager();

        uint256 params = uint256(key.parameters);
        if ((params >> 40) != 0) revert InvalidParameters();
        int24 tickSpacing = int24(uint24(params >> 16));
        if (tickSpacing <= 0 || tickSpacing > type(int16).max) revert InvalidParameters();

        if (key.hooks == address(0)) {
            if (key.fee >= 1_000_000) revert HookOrFeeUnsupported();
            if ((params & 0xffff) != 0) revert InvalidParameters();
            if (hookData.length != 0) revert InvalidHookData();
        } else {
            if (deniedHook[key.hooks]) revert HookIsDenied();
            if (key.fee >= 1_000_000 && key.fee != DYNAMIC_FEE_FLAG) revert HookOrFeeUnsupported();
            if ((params & 0xc000) != 0) revert InvalidParameters();
            if (hookData.length > MAX_HOOK_DATA) revert InvalidHookData();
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

    function lockAcquired(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(vault)) revert NotVault();
        uint256 expected = _tload(CTX_CALLBACK);
        if (expected == 0 || uint256(keccak256(rawData)) != expected) revert InvalidCallbackContext();
        _tstore(CTX_CALLBACK, 0);

        CallbackData memory d = abi.decode(rawData, (CallbackData));
        BalanceDelta delta = poolManager.swap(
            d.key, IInfinityCLManager.SwapParams(d.zeroForOne, -int256(d.amountIn), d.limit), d.hookData
        );
        int128 deltaIn = d.zeroForOne ? BalanceDeltaLib.amount0(delta) : BalanceDeltaLib.amount1(delta);
        int128 deltaOut = d.zeroForOne ? BalanceDeltaLib.amount1(delta) : BalanceDeltaLib.amount0(delta);
        if (deltaIn >= 0 || deltaOut <= 0 || uint256(-int256(deltaIn)) != d.amountIn) revert PartialFill();

        Currency currencyIn = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency currencyOut = d.zeroForOne ? d.key.currency1 : d.key.currency0;
        if (
            vault.currencyDelta(address(this), currencyIn) != int256(deltaIn)
                || vault.currencyDelta(address(this), currencyOut) != int256(deltaOut)
        ) revert VaultDeltaMismatch();

        vault.sync(currencyIn);
        if (Currency.unwrap(currencyIn) == address(0)) {
            _pay(address(WETH), address(this), d.amountIn);
            WETH.withdraw(d.amountIn);
            if (vault.settle{value: d.amountIn}() != d.amountIn) revert SettlementFailed();
        } else {
            _pay(Currency.unwrap(currencyIn), address(vault), d.amountIn);
            if (vault.settle() != d.amountIn) revert SettlementFailed();
        }

        uint256 outAmount = uint256(uint128(deltaOut));
        if (Currency.unwrap(currencyOut) == address(0)) {
            vault.take(currencyOut, address(this), outAmount);
            WETH.deposit{value: outAmount}();
            IERC20(address(WETH)).safeTransfer(executor, outAmount);
        } else {
            vault.take(currencyOut, executor, outAmount);
        }

        if (
            vault.currencyDelta(address(this), currencyIn) != 0
                || vault.currencyDelta(address(this), currencyOut) != 0
        ) revert UnsettledVault();

        return "";
    }

    receive() external payable {
        if (msg.sender != address(WETH) && msg.sender != address(vault)) revert InvalidNativeSender();
    }
}
