// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterV3Base} from "./RouteAdapterV3Base.sol";
import {Currency, BalanceDelta, BalanceDeltaLib} from "../interfaces/IShared.sol";
import {InfinityCLPoolKey, IInfinityCLManager, IInfinityVault, IInfinityLockCallback}
    from "../interfaces/IInfinityCL.sol";

/// @notice Exact-input, hook-free Pancake Infinity CL execution for AchRouteExecutorV3.
/// @dev Accepts ultra-compact 5-byte (`3B uint24 fee | 2B uint16 tickSpacing`), 25-byte
///      (`3B uint24 fee | 2B uint16 tickSpacing | 20B uint160 priceLimit`), 55-byte
///      (`3B uint24 fee | 32B bytes32 parameters | 20B uint160 priceLimit`), or 224-byte ABI-encoded
///      `(InfinityCLPoolKey, uint160)` payloads.
///      Only ERC20 currencies, fixed fees (< 1e6), hook-free pools, and ordinary CL spacing parameters are accepted.
contract AchInfinityCLAdapterV3 is RouteAdapterV3Base, IInfinityLockCallback {
    IInfinityCLManager public immutable poolManager;
    IInfinityVault public immutable vault;

    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    bytes32 private constant CTX_CALLBACK = keccak256("achswap.infinity.cl3.callback");

    struct CallbackData {
        InfinityCLPoolKey key;
        bool zeroForOne;
        uint160 limit;
        uint256 amountIn;
    }

    error InvalidConfig();
    error InvalidPayload();
    error InvalidAmount();
    error ActiveCallback();
    error InvalidCurrencies();
    error InvalidManager();
    error UnsupportedHookOrFee();
    error InvalidParameters();
    error InvalidTokens();
    error InvalidPriceLimit();
    error MissingCallback();
    error NotVault();
    error InvalidCallbackContext();
    error PartialFill();
    error VaultDeltaMismatch();
    error SettlementMismatch();
    error UnsettledDelta();

    constructor(address executor_, address manager_, address vault_) RouteAdapterV3Base(executor_) {
        if (manager_.code.length == 0 || vault_.code.length == 0) revert InvalidConfig();
        if (IInfinityCLManager(manager_).vault() != vault_) revert InvalidConfig();
        poolManager = IInfinityCLManager(manager_);
        vault = IInfinityVault(vault_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (amountIn == 0 || amountIn > uint256(uint128(type(int128).max))) revert InvalidAmount();
        if (_tload(CTX_CALLBACK) != 0) revert ActiveCallback();

        InfinityCLPoolKey memory key;
        uint160 limit;
        bool direction;

        if (data.length == 224) {
            (key, limit) = abi.decode(data, (InfinityCLPoolKey, uint160));
            address token0 = Currency.unwrap(key.currency0);
            address token1 = Currency.unwrap(key.currency1);
            if (token0 == address(0) || token0 >= token1) revert InvalidCurrencies();
            if (key.poolManager != address(poolManager)) revert InvalidManager();
            if (key.hooks != address(0) || key.fee >= 1_000_000) revert UnsupportedHookOrFee();
            direction = tokenIn == token0;
            if (!((direction && tokenOut == token1) || (tokenIn == token1 && tokenOut == token0))) {
                revert InvalidTokens();
            }
        } else if (data.length == 5 || data.length == 25 || data.length == 55) {
            if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidCurrencies();
            (address token0, address token1) = tokenIn < tokenOut ? (tokenIn, tokenOut) : (tokenOut, tokenIn);
            direction = tokenIn == token0;
            uint24 fee = uint24(bytes3(data[0:3]));
            if (fee >= 1_000_000) revert UnsupportedHookOrFee();
            bytes32 poolParams;
            if (data.length == 55) {
                poolParams = bytes32(data[3:35]);
                limit = uint160(bytes20(data[35:55]));
            } else {
                uint16 tickSpacing = uint16(bytes2(data[3:5]));
                poolParams = bytes32(uint256(tickSpacing) << 16);
                if (data.length == 25) {
                    limit = uint160(bytes20(data[5:25]));
                }
            }
            key = InfinityCLPoolKey({
                currency0: Currency.wrap(token0),
                currency1: Currency.wrap(token1),
                hooks: address(0),
                poolManager: address(poolManager),
                fee: fee,
                parameters: poolParams
            });
        } else {
            revert InvalidPayload();
        }

        uint256 parameters = uint256(key.parameters);
        uint256 spacing = parameters >> 16;
        if ((parameters & 0xffff) != 0 || spacing == 0 || spacing > uint256(uint16(type(int16).max))) {
            revert InvalidParameters();
        }
        if (limit == 0) limit = direction ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1;
        if (limit <= MIN_SQRT_RATIO || limit >= MAX_SQRT_RATIO) revert InvalidPriceLimit();

        bytes memory callback = abi.encode(CallbackData(key, direction, limit, amountIn));
        _tstore(CTX_CALLBACK, uint256(keccak256(callback)));
        vault.lock(callback);
        if (_tload(CTX_CALLBACK) != 0) revert MissingCallback();
    }

    function lockAcquired(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(vault)) revert NotVault();
        uint256 expected = _tload(CTX_CALLBACK);
        if (expected == 0 || uint256(keccak256(rawData)) != expected) revert InvalidCallbackContext();
        _tstore(CTX_CALLBACK, 0);

        CallbackData memory d = abi.decode(rawData, (CallbackData));
        BalanceDelta delta = poolManager.swap(
            d.key, IInfinityCLManager.SwapParams(d.zeroForOne, -int256(d.amountIn), d.limit), ""
        );
        int128 deltaIn = d.zeroForOne ? BalanceDeltaLib.amount0(delta) : BalanceDeltaLib.amount1(delta);
        int128 deltaOut = d.zeroForOne ? BalanceDeltaLib.amount1(delta) : BalanceDeltaLib.amount0(delta);
        if (deltaIn >= 0 || deltaOut <= 0 || uint256(-int256(deltaIn)) != d.amountIn) revert PartialFill();

        Currency currencyIn = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency currencyOut = d.zeroForOne ? d.key.currency1 : d.key.currency0;
        if (
            vault.currencyDelta(address(this), currencyIn) != int256(deltaIn)
                || vault.currencyDelta(address(this), currencyOut) != int256(deltaOut)
        ) {
            revert VaultDeltaMismatch();
        }

        vault.sync(currencyIn);
        _pay(Currency.unwrap(currencyIn), address(vault), d.amountIn);
        if (vault.settle() != d.amountIn) revert SettlementMismatch();
        vault.take(currencyOut, executor, uint256(uint128(deltaOut)));

        if (
            vault.currencyDelta(address(this), currencyIn) != 0
                || vault.currencyDelta(address(this), currencyOut) != 0
        ) {
            revert UnsettledDelta();
        }
        return "";
    }
}
