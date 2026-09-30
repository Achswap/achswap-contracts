// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {ExecutionAdapterBase, IERC20, SafeERC20} from "./ExecutionAdapterBase.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IPoolManager, IUnlockCallback, PoolKey, Currency, BalanceDelta, BalanceDeltaLib} from "../interfaces/IShared.sol";

/// @notice V4 execution for pools with or without hooks, under one immutable manager.
/// @dev Payload: abi.encode(PoolKey key, bool zeroForOne, uint160 priceLimit, bytes hookData).
///      Same exact-input, settlement and measured-output rules as AchV4ExecutionAdapter; the
///      difference is the hook policy. Any hook may execute unless the owner denies it. What a
///      hook can do to a swap is bounded here: the input must be consumed exactly (a hook that
///      changes the specified amount reverts the swap), the output must be positive and is
///      measured at the executor, and the executor's net minimum decides the whole route.
///      Hook eligibility for quoting (simulation, fee behaviour) lives in the off-chain router.
contract AchV4HookExecutionAdapter is ExecutionAdapterBase, Ownable2Step, IUnlockCallback {
    using SafeERC20 for IERC20;
    IPoolManager public immutable poolManager;
    mapping(address => bool) public deniedHook;
    uint256 public constant MAX_HOOK_DATA = 1024;
    bytes32 private activeCallback;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    event HookDenied(address indexed hook, bool denied);

    struct CallbackData {
        PoolKey key;
        bool zeroForOne;
        uint160 limit;
        bytes hookData;
        uint256 amountIn;
        address recipient;
    }

    constructor(address executor_, address manager_, address initialOwner)
        ExecutionAdapterBase(executor_) Ownable(initialOwner)
    {
        require(manager_.code.length != 0, "manager");
        poolManager = IPoolManager(manager_);
    }

    /// @notice Incident response: denying a hook takes effect on the next swap.
    function setHookDenied(address hook, bool denied) external onlyOwner nonReentrant {
        require(hook != address(0), "hook");
        deniedHook[hook] = denied;
        emit HookDenied(hook, denied);
    }

    /// @notice Hook incident response must remain available; use two-step ownership transfer.
    function renounceOwnership() public override onlyOwner {
        revert("ownership required");
    }

    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable onlyExecutor nonReentrant returns (uint256 amountOut)
    {
        _validate(tokenIn, tokenOut, amountIn, recipient);
        require(amountIn <= uint256(uint128(type(int128).max)), "amount");
        (PoolKey memory key, bool direction, uint160 limit, bytes memory hookData) =
            abi.decode(data, (PoolKey, bool, uint160, bytes));
        require(Currency.unwrap(key.currency0) < Currency.unwrap(key.currency1), "order");
        require(key.tickSpacing > 0 && key.tickSpacing <= type(int16).max, "spacing");
        require(key.hooks == address(0) || !deniedHook[key.hooks], "hook denied");
        require(hookData.length <= MAX_HOOK_DATA && (key.hooks != address(0) || hookData.length == 0), "hook data");
        require(tokenIn == Currency.unwrap(direction ? key.currency0 : key.currency1), "input");
        require(tokenOut == Currency.unwrap(direction ? key.currency1 : key.currency0), "output");
        require(tokenIn == address(0) ? msg.value == amountIn : msg.value == 0, "value");
        if (tokenIn != address(0)) require(tokenIn.code.length != 0, "token in");
        if (tokenOut != address(0)) require(tokenOut.code.length != 0, "token out");
        if (limit == 0) limit = direction ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1;
        uint256 beforeIn = _balance(tokenIn, address(this));
        require(beforeIn >= amountIn, "funding");
        uint256 beforeOut = _balance(tokenOut, recipient);
        bytes memory callback = abi.encode(CallbackData(key, direction, limit, hookData, amountIn, recipient));
        activeCallback = keccak256(callback);
        poolManager.unlock(callback);
        require(activeCallback == bytes32(0), "missing callback");
        require(_balance(tokenIn, address(this)) == beforeIn - amountIn, "partial input");
        amountOut = _balance(tokenOut, recipient) - beforeOut;
        require(amountOut != 0, "zero output");
    }

    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "not manager");
        require(activeCallback != bytes32(0) && keccak256(rawData) == activeCallback, "callback context");
        delete activeCallback; // Reject any replay, including during hook/token interactions.
        CallbackData memory d = abi.decode(rawData, (CallbackData));
        require(d.key.hooks == address(0) || !deniedHook[d.key.hooks], "hook denied");
        BalanceDelta delta = poolManager.swap(d.key, IPoolManager.SwapParams(
            d.zeroForOne, -int256(d.amountIn), d.limit
        ), d.hookData);
        int128 deltaIn = d.zeroForOne ? BalanceDeltaLib.amount0(delta) : BalanceDeltaLib.amount1(delta);
        int128 deltaOut = d.zeroForOne ? BalanceDeltaLib.amount1(delta) : BalanceDeltaLib.amount0(delta);
        require(deltaIn < 0 && deltaOut > 0 && uint256(-int256(deltaIn)) == d.amountIn, "partial fill");
        Currency currencyIn = d.zeroForOne ? d.key.currency0 : d.key.currency1;
        Currency currencyOut = d.zeroForOne ? d.key.currency1 : d.key.currency0;
        poolManager.sync(currencyIn);
        if (Currency.unwrap(currencyIn) == address(0)) {
            poolManager.settle{value: d.amountIn}();
        } else {
            IERC20(Currency.unwrap(currencyIn)).safeTransfer(address(poolManager), d.amountIn);
            poolManager.settle();
        }
        poolManager.take(currencyOut, d.recipient, uint256(uint128(deltaOut)));
        return abi.encode(uint256(uint128(deltaOut)));
        // PoolManager.unlock additionally enforces that every currency delta is settled.
    }

    function _balance(address token, address account) private view returns (uint256) {
        return token == address(0) ? account.balance : IERC20(token).balanceOf(account);
    }

    receive() external payable { require(msg.sender == address(poolManager), "native sender"); }
}
