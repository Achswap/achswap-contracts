// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IUnlockCallback} from "./interfaces/callback/IUnlockCallback.sol";
import {IPoolManager} from "./interfaces/IPoolManager.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "./types/PoolOperation.sol";
import {Currency, CurrencyLibrary} from "./types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "./types/BalanceDelta.sol";
import {PoolId} from "./types/PoolId.sol";
import {StateLibrary} from "./libraries/StateLibrary.sol";
import {TickMath} from "./libraries/TickMath.sol";
import {LiquidityAmounts} from "./libraries/LiquidityAmounts.sol";
import {Position} from "./libraries/Position.sol";

/// @notice Minimal AchSwap v4 router for single-pool exact-input swaps with hook data passthrough.
contract AchSwapV4Router is IUnlockCallback {
    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencyLibrary for Currency;

    error DeadlineExpired();
    error InsufficientOutput(uint256 amountOut, uint256 amountOutMinimum);
    error InvalidCallback();
    error InvalidExactInputAmount();
    error InvalidLiquidityDelta();
    error InvalidPoolKey();
    error InvalidTickRange();
    error NativeRefundFailed();
    error NativeValueMismatch();
    error PoolNotInitialized();
    error QuoteFailed();
    error QuoteResult(uint256 amountOut, uint256 amountIn);
    error InsufficientToken0Output(uint256 amount0, uint256 amount0Minimum);
    error InsufficientToken1Output(uint256 amount1, uint256 amount1Minimum);
    error TooMuchToken0Spent(uint256 amount0, uint256 amount0Max);
    error TooMuchToken1Spent(uint256 amount1, uint256 amount1Max);
    error TransferFailed();
    error ZeroRecipient();

    IPoolManager public immutable manager;

    enum Action {
        SwapExactInputSingle,
        ModifyLiquidity,
        QuoteExactInputSingle
    }

    struct ExactInputSingleParams {
        PoolKey key;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
        address recipient;
        uint256 deadline;
        bytes hookData;
    }

    struct ModifyLiquidityRouterParams {
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        bytes32 salt;
        uint256 amount0Max;
        uint256 amount1Max;
        address recipient;
        uint256 deadline;
        bytes hookData;
    }

    struct AddLiquidityFromAmountsParams {
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Max;
        uint256 amount1Max;
        address recipient;
        uint256 deadline;
        bytes hookData;
    }

    struct RemoveLiquidityRouterParams {
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        bytes32 salt;
        uint256 amount0Minimum;
        uint256 amount1Minimum;
        address recipient;
        uint256 deadline;
        bytes hookData;
    }

    struct CallbackData {
        Action action;
        address payer;
        address recipient;
        Currency inputCurrency;
        Currency outputCurrency;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint256 amount0Max;
        uint256 amount1Max;
        PoolKey key;
        SwapParams swapParams;
        ModifyLiquidityParams liquidityParams;
        bytes hookData;
    }

    constructor(IPoolManager _manager) {
        manager = _manager;
    }

    receive() external payable {}

    function initializePool(PoolKey calldata key, uint160 sqrtPriceX96) external returns (int24 tick) {
        _validatePoolKey(key);
        tick = manager.initialize(key, sqrtPriceX96);
    }

    function positionSaltFor(address user, bytes32 salt) external pure returns (bytes32) {
        return _positionSalt(user, salt);
    }

    function getUserPositionLiquidity(
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        address user,
        bytes32 salt
    ) external view returns (uint128 liquidity) {
        _validatePoolKey(key);
        _validateTickRange(key.tickSpacing, tickLower, tickUpper);
        liquidity = StateLibrary.getPositionLiquidity(
            manager,
            key.toId(),
            Position.calculatePositionKey(address(this), tickLower, tickUpper, _positionSalt(user, salt))
        );
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut) {
        if (block.timestamp > params.deadline) revert DeadlineExpired();
        if (params.recipient == address(0)) revert ZeroRecipient();
        if (params.amountIn == 0) revert InvalidExactInputAmount();
        _validatePoolKey(params.key);

        Currency inputCurrency = params.zeroForOne ? params.key.currency0 : params.key.currency1;
        Currency outputCurrency = params.zeroForOne ? params.key.currency1 : params.key.currency0;
        if (inputCurrency.isAddressZero() && msg.value != params.amountIn) revert NativeValueMismatch();
        if (!inputCurrency.isAddressZero() && msg.value != 0) revert NativeValueMismatch();

        SwapParams memory swapParams = SwapParams({
            zeroForOne: params.zeroForOne,
            amountSpecified: -int256(uint256(params.amountIn)),
            sqrtPriceLimitX96: params.sqrtPriceLimitX96
        });

        bytes memory result = manager.unlock(
            abi.encode(
                CallbackData({
                    action: Action.SwapExactInputSingle,
                    payer: msg.sender,
                    recipient: params.recipient,
                    inputCurrency: inputCurrency,
                    outputCurrency: outputCurrency,
                    amountIn: params.amountIn,
                    amountOutMinimum: params.amountOutMinimum,
                    amount0Max: 0,
                    amount1Max: 0,
                    key: params.key,
                    swapParams: swapParams,
                    liquidityParams: ModifyLiquidityParams({tickLower: 0, tickUpper: 0, liquidityDelta: 0, salt: 0}),
                    hookData: params.hookData
                })
            )
        );

        uint256 amountIn;
        (amountOut, amountIn) = abi.decode(result, (uint256, uint256));

        if (inputCurrency.isAddressZero() && amountIn < msg.value) {
            _sendNative(msg.sender, msg.value - amountIn);
        }
    }

    function quoteExactInputSingle(ExactInputSingleParams calldata params)
        external
        returns (uint256 amountOut, uint256 amountIn)
    {
        if (params.amountIn == 0) revert InvalidExactInputAmount();
        _validatePoolKey(params.key);

        Currency inputCurrency = params.zeroForOne ? params.key.currency0 : params.key.currency1;
        Currency outputCurrency = params.zeroForOne ? params.key.currency1 : params.key.currency0;
        SwapParams memory swapParams = SwapParams({
            zeroForOne: params.zeroForOne,
            amountSpecified: -int256(uint256(params.amountIn)),
            sqrtPriceLimitX96: params.sqrtPriceLimitX96
        });

        try manager.unlock(
            abi.encode(
                CallbackData({
                    action: Action.QuoteExactInputSingle,
                    payer: msg.sender,
                    recipient: params.recipient,
                    inputCurrency: inputCurrency,
                    outputCurrency: outputCurrency,
                    amountIn: params.amountIn,
                    amountOutMinimum: 0,
                    amount0Max: 0,
                    amount1Max: 0,
                    key: params.key,
                    swapParams: swapParams,
                    liquidityParams: ModifyLiquidityParams({tickLower: 0, tickUpper: 0, liquidityDelta: 0, salt: 0}),
                    hookData: params.hookData
                })
            )
        ) returns (bytes memory) {
            revert QuoteFailed();
        } catch (bytes memory reason) {
            bytes4 selector;
            assembly {
                selector := mload(add(reason, 0x20))
            }
            if (reason.length == 68 && selector == QuoteResult.selector) {
                assembly {
                    amountOut := mload(add(reason, 0x24))
                    amountIn := mload(add(reason, 0x44))
                }
                return (amountOut, amountIn);
            }

            assembly {
                revert(add(reason, 0x20), mload(reason))
            }
        }
    }

    function modifyLiquidity(ModifyLiquidityRouterParams memory params)
        public
        payable
        returns (BalanceDelta delta, uint256 amount0, uint256 amount1)
    {
        if (block.timestamp > params.deadline) revert DeadlineExpired();
        if (params.recipient == address(0)) revert ZeroRecipient();
        if (params.liquidityDelta == 0) revert InvalidLiquidityDelta();
        _validatePoolKey(params.key);
        _validateTickRange(params.key.tickSpacing, params.tickLower, params.tickUpper);

        bool hasNative = params.key.currency0.isAddressZero() || params.key.currency1.isAddressZero();
        if (!hasNative && msg.value != 0) revert NativeValueMismatch();
        if (params.key.currency0.isAddressZero() && msg.value != params.amount0Max) revert NativeValueMismatch();
        if (params.key.currency1.isAddressZero() && msg.value != params.amount1Max) revert NativeValueMismatch();

        bytes memory result = manager.unlock(
            abi.encode(
                CallbackData({
                    action: Action.ModifyLiquidity,
                    payer: msg.sender,
                    recipient: params.recipient,
                    inputCurrency: Currency.wrap(address(0)),
                    outputCurrency: Currency.wrap(address(0)),
                    amountIn: 0,
                    amountOutMinimum: 0,
                    amount0Max: params.amount0Max,
                    amount1Max: params.amount1Max,
                    key: params.key,
                    swapParams: SwapParams({zeroForOne: false, amountSpecified: 0, sqrtPriceLimitX96: 0}),
                    liquidityParams: ModifyLiquidityParams({
                        tickLower: params.tickLower,
                        tickUpper: params.tickUpper,
                        liquidityDelta: params.liquidityDelta,
                        salt: params.salt
                    }),
                    hookData: params.hookData
                })
            )
        );

        (delta, amount0, amount1) = abi.decode(result, (BalanceDelta, uint256, uint256));

        uint256 nativeMax = params.key.currency0.isAddressZero() ? params.amount0Max : params.amount1Max;
        uint256 nativeSpent = params.key.currency0.isAddressZero() ? amount0 : amount1;
        if (hasNative && nativeSpent < nativeMax) {
            _sendNative(msg.sender, nativeMax - nativeSpent);
        }
    }

    function addLiquidityFromAmounts(AddLiquidityFromAmountsParams calldata params)
        external
        payable
        returns (BalanceDelta delta, uint256 amount0, uint256 amount1, uint128 liquidity)
    {
        if (block.timestamp > params.deadline) revert DeadlineExpired();
        if (params.recipient == address(0)) revert ZeroRecipient();
        if (params.amount0Desired == 0 && params.amount1Desired == 0) revert InvalidLiquidityDelta();

        _validatePoolKey(params.key);
        _validateTickRange(params.key.tickSpacing, params.tickLower, params.tickUpper);
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(manager, params.key.toId());
        if (sqrtPriceX96 == 0) revert PoolNotInitialized();

        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(params.tickLower),
            TickMath.getSqrtPriceAtTick(params.tickUpper),
            params.amount0Desired,
            params.amount1Desired
        );
        if (liquidity == 0) revert InvalidLiquidityDelta();

        ModifyLiquidityRouterParams memory modifyParams = ModifyLiquidityRouterParams({
            key: params.key,
            tickLower: params.tickLower,
            tickUpper: params.tickUpper,
            liquidityDelta: int256(uint256(liquidity)),
            salt: params.salt,
            amount0Max: params.amount0Max,
            amount1Max: params.amount1Max,
            recipient: params.recipient,
            deadline: params.deadline,
            hookData: params.hookData
        });

        (delta, amount0, amount1) = modifyLiquidity(modifyParams);
    }

    function removeLiquidity(RemoveLiquidityRouterParams calldata params)
        external
        payable
        returns (BalanceDelta delta, uint256 amount0, uint256 amount1)
    {
        if (params.liquidity == 0) revert InvalidLiquidityDelta();

        (delta, amount0, amount1) = modifyLiquidity(
            ModifyLiquidityRouterParams({
                key: params.key,
                tickLower: params.tickLower,
                tickUpper: params.tickUpper,
                liquidityDelta: -int256(uint256(params.liquidity)),
                salt: params.salt,
                amount0Max: 0,
                amount1Max: 0,
                recipient: params.recipient,
                deadline: params.deadline,
                hookData: params.hookData
            })
        );

        if (amount0 < params.amount0Minimum) revert InsufficientToken0Output(amount0, params.amount0Minimum);
        if (amount1 < params.amount1Minimum) revert InsufficientToken1Output(amount1, params.amount1Minimum);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(manager)) revert InvalidCallback();

        CallbackData memory callbackData = abi.decode(data, (CallbackData));

        if (callbackData.action == Action.ModifyLiquidity) {
            return _modifyLiquidity(callbackData);
        }

        BalanceDelta delta = manager.swap(callbackData.key, callbackData.swapParams, callbackData.hookData);

        uint256 amountIn = _amountToSettle(delta, callbackData.swapParams.zeroForOne);
        uint256 amountOut = _amountToTake(delta, callbackData.swapParams.zeroForOne);
        if (amountIn > callbackData.amountIn) revert InvalidExactInputAmount();
        if (callbackData.action == Action.QuoteExactInputSingle) {
            revert QuoteResult(amountOut, amountIn);
        }

        if (amountOut < callbackData.amountOutMinimum) {
            revert InsufficientOutput(amountOut, callbackData.amountOutMinimum);
        }

        _settle(callbackData.inputCurrency, callbackData.payer, amountIn);
        manager.take(callbackData.outputCurrency, callbackData.recipient, amountOut);

        return abi.encode(amountOut, amountIn);
    }

    function _modifyLiquidity(CallbackData memory callbackData) internal returns (bytes memory) {
        ModifyLiquidityParams memory liquidityParams = callbackData.liquidityParams;
        liquidityParams.salt = _positionSalt(callbackData.payer, liquidityParams.salt);

        (BalanceDelta delta,) = manager.modifyLiquidity(callbackData.key, liquidityParams, callbackData.hookData);

        int128 amount0Delta = delta.amount0();
        int128 amount1Delta = delta.amount1();
        uint256 amount0;
        uint256 amount1;

        if (amount0Delta < 0) {
            amount0 = uint256(uint128(-amount0Delta));
            if (amount0 > callbackData.amount0Max) revert TooMuchToken0Spent(amount0, callbackData.amount0Max);
            _settle(callbackData.key.currency0, callbackData.payer, amount0);
        } else if (amount0Delta > 0) {
            amount0 = uint256(uint128(amount0Delta));
            manager.take(callbackData.key.currency0, callbackData.recipient, amount0);
        }

        if (amount1Delta < 0) {
            amount1 = uint256(uint128(-amount1Delta));
            if (amount1 > callbackData.amount1Max) revert TooMuchToken1Spent(amount1, callbackData.amount1Max);
            _settle(callbackData.key.currency1, callbackData.payer, amount1);
        } else if (amount1Delta > 0) {
            amount1 = uint256(uint128(amount1Delta));
            manager.take(callbackData.key.currency1, callbackData.recipient, amount1);
        }

        return abi.encode(delta, amount0, amount1);
    }

    function _settle(Currency currency, address payer, uint256 amount) internal {
        if (amount == 0) return;

        if (currency.isAddressZero()) {
            manager.settle{value: amount}();
        } else {
            manager.sync(currency);
            _safeTransferFrom(Currency.unwrap(currency), payer, address(manager), amount);
            manager.settle();
        }
    }

    function _amountToSettle(BalanceDelta delta, bool zeroForOne) internal pure returns (uint256) {
        int128 amount = zeroForOne ? delta.amount0() : delta.amount1();
        return amount < 0 ? uint256(uint128(-amount)) : 0;
    }

    function _amountToTake(BalanceDelta delta, bool zeroForOne) internal pure returns (uint256) {
        int128 amount = zeroForOne ? delta.amount1() : delta.amount0();
        return amount > 0 ? uint256(uint128(amount)) : 0;
    }

    function _sendNative(address recipient, uint256 amount) internal {
        (bool success,) = recipient.call{value: amount}("");
        if (!success) revert NativeRefundFailed();
    }

    function _validatePoolKey(PoolKey memory key) internal pure {
        if (key.currency0 >= key.currency1) revert InvalidPoolKey();
        if (key.tickSpacing <= 0) revert InvalidPoolKey();
        if (key.tickSpacing > type(int16).max) revert InvalidPoolKey();
    }

    function _validateTickRange(int24 tickSpacing, int24 tickLower, int24 tickUpper) internal pure {
        if (tickLower >= tickUpper) revert InvalidTickRange();
        if (tickLower % tickSpacing != 0 || tickUpper % tickSpacing != 0) revert InvalidTickRange();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        (bool success, bytes memory data) = token.call(abi.encodeWithSelector(0x23b872dd, from, to, amount));
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _positionSalt(address user, bytes32 salt) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, salt));
    }
}
