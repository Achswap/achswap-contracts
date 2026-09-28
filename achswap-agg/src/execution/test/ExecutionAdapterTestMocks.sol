// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IV3Router, IV3Router02, IPoolManager, IUnlockCallback, PoolKey, Currency, BalanceDelta} from "../../interfaces/IShared.sol";
import {IAeroExecutionRouter} from "../AchAerodromeExecutionAdapter.sol";

contract ExecutionPartialV3RouterMock {
    using SafeERC20 for IERC20;
    uint256 public fillBps = 10000;
    function setFillBps(uint256 bps) external { fillBps = bps; }
    function exactInputSingle(IV3Router.ExactInputSingleParams calldata p) external returns (uint256) {
        return _swap(p.tokenIn, p.tokenOut, p.amountIn, p.recipient);
    }
    function exactInputSingle(IV3Router02.ExactInputSingleParams calldata p) external payable returns (uint256) {
        return _swap(p.tokenIn, p.tokenOut, p.amountIn, p.recipient);
    }
    function _swap(address input, address output, uint256 amount, address recipient) private returns (uint256) {
        uint256 consumed = amount * fillBps / 10000;
        IERC20(input).safeTransferFrom(msg.sender, address(this), consumed);
        IERC20(output).safeTransfer(recipient, consumed * 2);
        return consumed * 2;
    }
}

contract ExecutionAeroRouterMock is IAeroExecutionRouter {
    using SafeERC20 for IERC20;
    mapping(bytes32 => address) public pools;
    uint256 public fillBps = 10000;
    function setFillBps(uint256 bps) external { fillBps = bps; }
    function setPool(address a, address b, bool stable, address pool) external {
        pools[keccak256(abi.encode(a, b, stable))] = pool;
        pools[keccak256(abi.encode(b, a, stable))] = pool;
    }
    function getPool(address a, address b, bool stable) external view returns (address) {
        return pools[keccak256(abi.encode(a, b, stable))];
    }
    function swapExactTokensForTokens(uint256 amountIn, uint256, Route[] calldata routes, address to, uint256 deadline)
        external returns (uint256[] memory amounts)
    {
        require(deadline >= block.timestamp, "deadline");
        uint256 consumed = amountIn * fillBps / 10000;
        IERC20(routes[0].from).safeTransferFrom(msg.sender, address(this), consumed);
        IERC20(routes[routes.length - 1].to).safeTransfer(to, consumed * 2);
        amounts = new uint256[](routes.length + 1);
        amounts[0] = consumed;
        amounts[routes.length] = consumed * 2;
    }
}

/// @dev Adversarial callback modes, with the same zero-debt exit requirement as V4.
contract ExecutionV4ManagerMock {
    using SafeERC20 for IERC20;
    uint8 public mode;
    bool private unlocked;
    uint256 private debt;
    address private syncedCurrency;
    uint256 private syncedBalance;

    function setMode(uint8 value) external { mode = value; }
    function unlock(bytes calldata data) external returns (bytes memory result) {
        require(!unlocked, "already unlocked");
        unlocked = true;
        if (mode == 2) return "";
        result = IUnlockCallback(msg.sender).unlockCallback(mode == 1 ? bytes.concat(data, hex"00") : data);
        if (mode == 3) IUnlockCallback(msg.sender).unlockCallback(data);
        require(debt == 0, "currency not settled");
        unlocked = false;
    }

    function swap(PoolKey memory, IPoolManager.SwapParams memory p, bytes calldata) external returns (BalanceDelta) {
        require(unlocked && p.amountSpecified < 0, "swap");
        uint256 input = uint256(-p.amountSpecified);
        require(input <= uint256(uint128(type(int128).max)) / 2, "amount");
        debt = input;
        int128 d0 = p.zeroForOne ? -int128(uint128(input)) : int128(uint128(input * 2));
        int128 d1 = p.zeroForOne ? int128(uint128(input * 2)) : -int128(uint128(input));
        return BalanceDelta.wrap((int256(d0) << 128) | int256(uint256(uint128(d1))));
    }

    function sync(Currency currency) external {
        syncedCurrency = Currency.unwrap(currency);
        syncedBalance = syncedCurrency == address(0) ? 0 : IERC20(syncedCurrency).balanceOf(address(this));
    }

    function settle() external payable returns (uint256 paid) {
        paid = syncedCurrency == address(0) ? msg.value : IERC20(syncedCurrency).balanceOf(address(this)) - syncedBalance;
        if (mode != 4) debt -= paid;
    }

    function take(Currency currency, address to, uint256 amount) external {
        if (Currency.unwrap(currency) == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "native");
        } else IERC20(Currency.unwrap(currency)).safeTransfer(to, amount);
    }
    receive() external payable {}
}
