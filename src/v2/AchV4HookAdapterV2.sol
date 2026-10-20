// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IPoolManager, IUnlockCallback, PoolKey, Currency, BalanceDelta, BalanceDeltaLib} from "../interfaces/IShared.sol";
import {RouteAdapterV2Base} from "./RouteAdapterV2Base.sol";

/// @notice V4 execution for pools with or without hooks, under one immutable manager, for AchRouteExecutorV2.
/// @dev Payload: abi.encode(PoolKey key, bool zeroForOne, uint160 priceLimit, bytes hookData), as
///      AchV4HookExecutionAdapter, with the same hook policy: any hook may execute unless the owner denies it; the
///      input must be consumed exactly (a hook that changes the specified amount reverts the swap), the output must be
///      positive and is measured at the executor, and the executor's net minimum decides the whole route.
///      Routes carry USDC as its ERC20 (`nativeAlias`). A pool on the native currency (address(0)) is settled with the
///      same balance seen natively: the executor pays the ERC20 to this adapter, which then holds it as native and
///      settles `amountIn * nativeScale`; native output is taken straight to the executor.
contract AchV4HookAdapterV2 is RouteAdapterV2Base, Ownable2Step, IUnlockCallback {
    IPoolManager public immutable poolManager;
    address public immutable nativeAlias;
    uint256 public immutable nativeScale;
    mapping(address => bool) public deniedHook;
    uint256 public constant MAX_HOOK_DATA = 1024;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    bytes32 private constant CTX_CALLBACK = keccak256("achswap.v4hook2.ctx.callback");

    event HookDenied(address indexed hook, bool denied);

    struct CallbackData {
        PoolKey key;
        bool zeroForOne;
        uint160 limit;
        bytes hookData;
        uint256 amountIn; // the ERC20's units for USDC
        address tokenIn;
    }

    constructor(address executor_, address manager_, address nativeAlias_, uint256 nativeScale_, address initialOwner)
        RouteAdapterV2Base(executor_) Ownable(initialOwner)
    {
        require(manager_.code.length != 0, "manager");
        require(nativeAlias_ != address(0) && nativeScale_ != 0, "native");
        poolManager = IPoolManager(manager_);
        nativeAlias = nativeAlias_;
        nativeScale = nativeScale_;
    }

    /// @notice Incident response: denying a hook takes effect on the next swap.
    function setHookDenied(address hook, bool denied) external onlyOwner {
        require(hook != address(0), "hook");
        deniedHook[hook] = denied;
        emit HookDenied(hook, denied);
    }

    /// @notice Hook incident response must remain available; use two-step ownership transfer.
    function renounceOwnership() public override onlyOwner {
        revert("ownership required");
    }

    /// @dev The route token for a pool currency: USDC is carried as its ERC20.
    function _token(Currency currency) private view returns (address) {
        address c = Currency.unwrap(currency);
        return c == address(0) ? nativeAlias : c;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        (PoolKey memory key, bool direction, uint160 limit, bytes memory hookData) =
            abi.decode(data, (PoolKey, bool, uint160, bytes));
        require(Currency.unwrap(key.currency0) < Currency.unwrap(key.currency1), "order");
        require(key.tickSpacing > 0 && key.tickSpacing <= type(int16).max, "spacing");
        require(key.hooks == address(0) || !deniedHook[key.hooks], "hook denied");
        require(hookData.length <= MAX_HOOK_DATA && (key.hooks != address(0) || hookData.length == 0), "hook data");
        require(tokenIn == _token(direction ? key.currency0 : key.currency1), "input");
        require(tokenOut == _token(direction ? key.currency1 : key.currency0), "output");
        uint256 specified = Currency.unwrap(direction ? key.currency0 : key.currency1) == address(0) ? amountIn * nativeScale : amountIn;
        require(amountIn != 0 && specified <= uint256(uint128(type(int128).max)), "amount");
        if (limit == 0) limit = direction ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1;
        bytes memory callback = abi.encode(CallbackData(key, direction, limit, hookData, amountIn, tokenIn));
        _tstore(CTX_CALLBACK, uint256(keccak256(callback)));
        poolManager.unlock(callback);
        require(_tload(CTX_CALLBACK) == 0, "missing callback");
    }

    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "not manager");
        uint256 expected = _tload(CTX_CALLBACK);
        require(expected != 0 && uint256(keccak256(rawData)) == expected, "callback context");
        _tstore(CTX_CALLBACK, 0); // Reject any replay, including during hook/token interactions.
        CallbackData memory d = abi.decode(rawData, (CallbackData));
        require(d.key.hooks == address(0) || !deniedHook[d.key.hooks], "hook denied");
        Currency currencyIn = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency currencyOut = d.zeroForOne ? d.key.currency1 : d.key.currency0;
        bool nativeIn = Currency.unwrap(currencyIn) == address(0);
        uint256 specified = nativeIn ? d.amountIn * nativeScale : d.amountIn;
        BalanceDelta delta = poolManager.swap(d.key, IPoolManager.SwapParams(d.zeroForOne, -int256(specified), d.limit), d.hookData);
        int128 deltaIn = d.zeroForOne ? BalanceDeltaLib.amount0(delta) : BalanceDeltaLib.amount1(delta);
        int128 deltaOut = d.zeroForOne ? BalanceDeltaLib.amount1(delta) : BalanceDeltaLib.amount0(delta);
        require(deltaIn < 0 && deltaOut > 0 && uint256(-int256(deltaIn)) == specified, "partial fill");
        poolManager.sync(currencyIn);
        if (nativeIn) {
            // The ERC20 paid here is this adapter's native balance on Arc.
            _pay(d.tokenIn, address(this), d.amountIn);
            poolManager.settle{value: specified}();
        } else {
            _pay(d.tokenIn, address(poolManager), d.amountIn);
            poolManager.settle();
        }
        poolManager.take(currencyOut, executor, uint256(uint128(deltaOut)));
        return abi.encode(uint256(uint128(deltaOut)));
        // PoolManager.unlock additionally enforces that every currency delta is settled.
    }
}
