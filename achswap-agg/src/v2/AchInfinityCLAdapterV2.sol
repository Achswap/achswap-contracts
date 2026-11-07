// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterV2Base} from "./RouteAdapterV2Base.sol";
import {Currency, BalanceDelta, BalanceDeltaLib} from "../interfaces/IShared.sol";
import {InfinityCLPoolKey, IInfinityCLManager, IInfinityVault, IInfinityLockCallback}
    from "../interfaces/IInfinityCL.sol";

/// @notice Exact-input, hook-free Pancake Infinity CL execution for AchRouteExecutorV2.
/// @dev Payload: abi.encode(InfinityCLPoolKey key, uint160 priceLimit), exactly 224 bytes.
///      One immutable manager/vault. Only ERC20 currencies, fixed fees and ordinary CL
///      parameters are accepted. Arc native-USDC requests still work through the executor's
///      existing 0x3600 alias; pools whose currency itself is address(0) are unsupported.
///      No approvals, arbitrary targets, hook calldata, partial fills or refund/sweep paths.
contract AchInfinityCLAdapterV2 is RouteAdapterV2Base, IInfinityLockCallback {
    IInfinityCLManager public immutable poolManager;
    IInfinityVault public immutable vault;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    bytes32 private constant CTX_CALLBACK = keccak256("achswap.infinity.cl2.callback");

    struct CallbackData {
        InfinityCLPoolKey key;
        bool zeroForOne;
        uint160 limit;
        uint256 amountIn;
    }

    constructor(address executor_, address manager_, address vault_) RouteAdapterV2Base(executor_) {
        require(manager_.code.length != 0 && vault_.code.length != 0, "contracts");
        require(IInfinityCLManager(manager_).vault() == vault_, "manager vault");
        poolManager = IInfinityCLManager(manager_);
        vault = IInfinityVault(vault_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        require(data.length == 224, "payload");
        require(amountIn != 0 && amountIn <= uint256(uint128(type(int128).max)), "amount");
        require(_tload(CTX_CALLBACK) == 0, "active callback");
        (InfinityCLPoolKey memory key, uint160 limit) = abi.decode(data, (InfinityCLPoolKey, uint160));
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        require(token0 != address(0) && token0 < token1, "currencies");
        require(key.poolManager == address(poolManager), "manager");
        require(key.hooks == address(0) && key.fee < 1_000_000, "hook or fee");
        // Low 16 bits register hooks; bits 16..39 encode positive int24 tickSpacing.
        uint256 parameters = uint256(key.parameters);
        uint256 spacing = parameters >> 16;
        require((parameters & 0xffff) == 0 && spacing != 0 && spacing <= uint256(uint16(type(int16).max)), "parameters");
        bool direction = tokenIn == token0;
        require((direction && tokenOut == token1) || (tokenIn == token1 && tokenOut == token0), "tokens");
        if (limit == 0) limit = direction ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1;
        require(limit > MIN_SQRT_RATIO && limit < MAX_SQRT_RATIO, "price limit");
        bytes memory callback = abi.encode(CallbackData(key, direction, limit, amountIn));
        _tstore(CTX_CALLBACK, uint256(keccak256(callback)));
        vault.lock(callback);
        require(_tload(CTX_CALLBACK) == 0, "missing callback");
    }

    function lockAcquired(bytes calldata rawData) external returns (bytes memory) {
        require(msg.sender == address(vault), "not vault");
        uint256 expected = _tload(CTX_CALLBACK);
        require(expected != 0 && uint256(keccak256(rawData)) == expected, "callback context");
        _tstore(CTX_CALLBACK, 0); // Reject replays before manager or token interactions.
        CallbackData memory d = abi.decode(rawData, (CallbackData));
        BalanceDelta delta = poolManager.swap(d.key,
            IInfinityCLManager.SwapParams(d.zeroForOne, -int256(d.amountIn), d.limit), "");
        int128 deltaIn = d.zeroForOne ? BalanceDeltaLib.amount0(delta) : BalanceDeltaLib.amount1(delta);
        int128 deltaOut = d.zeroForOne ? BalanceDeltaLib.amount1(delta) : BalanceDeltaLib.amount0(delta);
        require(deltaIn < 0 && deltaOut > 0 && uint256(-int256(deltaIn)) == d.amountIn, "partial fill");
        Currency currencyIn = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency currencyOut = d.zeroForOne ? d.key.currency1 : d.key.currency0;
        require(vault.currencyDelta(address(this), currencyIn) == int256(deltaIn)
            && vault.currencyDelta(address(this), currencyOut) == int256(deltaOut), "vault delta");
        vault.sync(currencyIn);
        _pay(Currency.unwrap(currencyIn), address(vault), d.amountIn);
        require(vault.settle() == d.amountIn, "settlement");
        vault.take(currencyOut, executor, uint256(uint128(deltaOut)));
        require(vault.currencyDelta(address(this), currencyIn) == 0
            && vault.currencyDelta(address(this), currencyOut) == 0, "unsettled");
        return abi.encode(uint256(uint128(deltaOut)));
    }
}
