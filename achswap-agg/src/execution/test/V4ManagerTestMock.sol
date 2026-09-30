// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager, IUnlockCallback, PoolKey, Currency, BalanceDelta} from "../../interfaces/IShared.sol";

/// @dev A V4 PoolManager with adversarial callback modes, for AchV4HookExecutionAdapter tests.
///      Same zero-debt exit requirement as the real manager: 1 tampered callback data,
///      2 no callback, 3 replayed callback, 4 settle without paying.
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
