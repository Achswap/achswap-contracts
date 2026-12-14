// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Currency, BalanceDelta} from "../../interfaces/IShared.sol";
import {InfinityCLPoolKey, IInfinityCLManager, IInfinityLockCallback} from "../../interfaces/IInfinityCL.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";

contract InfinityVaultTaxToken is MockERC20 {
    address public taxedRecipient;
    constructor() MockERC20("Vault-tax token", "VTAX", 6) {}
    function setTaxedRecipient(address recipient) external { taxedRecipient = recipient; }
    function _transfer(address from, address to, uint256 amount) internal override {
        super._transfer(from, to, amount);
        if (to == taxedRecipient) _burn(to, amount / 100);
    }
}

/// @dev Models independent vault accounting: actual transfer deltas settle debts;
///      a lock cannot finish with an unsettled currency. Adversarial modes are test-only.
contract InfinityVaultMock {
    using SafeERC20 for IERC20;
    address public manager;
    address public locker;
    uint256 public unsettled;
    uint8 public mode;
    address private synced;
    uint256 private reserve;
    mapping(address => mapping(address => int256)) public currencyDelta;

    function setManager(address value) external { manager = value; }
    function setMode(uint8 value) external { mode = value; }
    function account(address who, address currency, int256 amount) external {
        require(msg.sender == manager && locker == who, "account");
        _account(who, currency, amount);
    }
    function _account(address who, address currency, int256 amount) private {
        int256 beforeValue = currencyDelta[who][currency];
        int256 afterValue = beforeValue + amount;
        if (beforeValue == 0 && afterValue != 0) unsettled++;
        if (beforeValue != 0 && afterValue == 0) unsettled--;
        currencyDelta[who][currency] = afterValue;
    }
    function lock(bytes calldata data) external returns (bytes memory result) {
        require(locker == address(0), "locked");
        locker = msg.sender;
        if (mode == 2) return "";
        result = IInfinityLockCallback(msg.sender).lockAcquired(mode == 1 ? bytes.concat(data, hex"00") : data);
        if (mode == 3) IInfinityLockCallback(msg.sender).lockAcquired(data);
        require(unsettled == 0, "vault unsettled");
        locker = address(0);
    }
    function sync(Currency currency) external {
        require(locker == msg.sender, "locker");
        synced = Currency.unwrap(currency);
        reserve = IERC20(synced).balanceOf(address(this));
    }
    function settle() external payable returns (uint256 paid) {
        require(locker == msg.sender && msg.value == 0, "locker");
        paid = IERC20(synced).balanceOf(address(this)) - reserve;
        if (mode != 6) _account(msg.sender, synced, int256(paid));
        if (mode == 5) return paid + 1;
    }
    function take(Currency currency, address to, uint256 amount) external {
        require(locker == msg.sender && currencyDelta[msg.sender][Currency.unwrap(currency)] >= int256(amount), "take");
        _account(msg.sender, Currency.unwrap(currency), -int256(amount));
        if (mode != 7) IERC20(Currency.unwrap(currency)).safeTransfer(to, amount);
    }
}

contract InfinityCLManagerMock is IInfinityCLManager {
    address public immutable vault;
    uint8 public mode;
    uint256 public swapCount;
    bytes32 public lastPoolId;
    uint160 public lastLimit;
    constructor(address vault_) { vault = vault_; }
    function setMode(uint8 value) external { mode = value; }
    function swap(InfinityCLPoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external returns (BalanceDelta)
    {
        require(key.poolManager == address(this) && params.amountSpecified < 0 && hookData.length == 0, "swap");
        require(InfinityVaultMock(vault).locker() == msg.sender, "no lock");
        swapCount++;
        lastPoolId = keccak256(abi.encode(key));
        lastLimit = params.sqrtPriceLimitX96;
        uint256 input = uint256(-params.amountSpecified);
        int128 owed = -int128(uint128(mode == 1 ? input - 1 : mode == 5 ? input + 1 : input));
        int128 output = mode == 2 ? int128(-1) : mode == 4 ? int128(0) : int128(uint128(input * 2));
        int128 amount0 = params.zeroForOne ? owed : output;
        int128 amount1 = params.zeroForOne ? output : owed;
        InfinityVaultMock(vault).account(msg.sender, Currency.unwrap(key.currency0), int256(amount0));
        InfinityVaultMock(vault).account(msg.sender, Currency.unwrap(key.currency1), int256(amount1) + (mode == 3 ? int256(1) : int256(0)));
        return BalanceDelta.wrap((int256(amount0) << 128) | int256(uint256(uint128(amount1))));
    }
}
