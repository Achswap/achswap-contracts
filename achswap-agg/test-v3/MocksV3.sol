// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IRouteAdapterV3, IRouteExecutorPayerV3} from "../src/v3/interfaces/IRouteAdapterV3.sol";
import {IPoolManager, IUnlockCallback, PoolKey, Currency, BalanceDelta, BalanceDeltaLib} from "../src/interfaces/IShared.sol";
import {InfinityCLPoolKey, IInfinityCLManager, IInfinityVault, IInfinityLockCallback}
    from "../src/interfaces/IInfinityCL.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";

interface IMintableV3 {
    function mint(address to, uint256 amount) external;
}

/// @dev V3 test adapter covering normal swaps, callback/reentry attacks, partial pay, wrong token pay, and native out.
///      Payload: abi.encode(uint256 rateBps, uint8 mode, bytes reentryCalldata).
contract MockRouteAdapterV3 is IRouteAdapterV3 {
    address public immutable override executor;
    uint256 public executions;
    address public constant SINK = address(0xdead);

    constructor(address executor_) {
        executor = executor_;
    }

    function swap(address tokenIn, address tokenOut, uint256 amount, bytes calldata data) external override {
        require(msg.sender == executor, "executor");
        (uint256 rate, uint8 mode, bytes memory reentry) = abi.decode(data, (uint256, uint8, bytes));
        require(mode != 1, "mock failure");
        if (reentry.length != 0) {
            (bool ok,) = executor.call(reentry);
            require(!ok, "reentry succeeded");
        }
        executions++;
        if (mode == 2) IRouteExecutorPayerV3(executor).pay(tokenIn, SINK, amount / 2);
        else if (mode == 3) IRouteExecutorPayerV3(executor).pay(tokenIn, SINK, amount + 1);
        else if (mode == 4) IRouteExecutorPayerV3(executor).pay(tokenOut, SINK, amount);
        else if (mode == 6) {
            IRouteExecutorPayerV3(executor).pay(tokenIn, SINK, amount / 2);
            IRouteExecutorPayerV3(executor).pay(tokenIn, SINK, amount - amount / 2);
        } else {
            IRouteExecutorPayerV3(executor).pay(tokenIn, SINK, amount);
        }

        uint256 out = (amount * rate) / 10000;
        if (mode == 5) return;
        if (mode == 7) {
            (bool ok,) = executor.call{value: out * 1e12}("");
            require(ok, "send");
        } else {
            IMintableV3(tokenOut).mint(executor, out);
        }
    }

    receive() external payable {}
}

/// @dev Pays `pairAddress` directly via `pay` so ARGUS-style surplus-tax tokens trigger tax if executor holds surplus.
contract MockPairPayingAdapterV3 is IRouteAdapterV3 {
    address public immutable override executor;
    address public immutable pairAddress;

    constructor(address executor_, address pair_) {
        executor = executor_;
        pairAddress = pair_;
    }

    function swap(address tokenIn, address tokenOut, uint256 amount, bytes calldata) external override {
        require(msg.sender == executor, "executor");
        IRouteExecutorPayerV3(executor).pay(tokenIn, pairAddress, amount);
        IMintableV3(tokenOut).mint(executor, amount);
    }
}

/// @dev Models a single-use pool/plugin that allows only one swap per execution (reverts on 2nd hit).
contract MockSingleUseAdapterV3 is IRouteAdapterV3 {
    address public immutable override executor;
    uint256 public calls;
    uint256 public constant RATE_BPS = 15000;
    bytes32 private constant USED_SLOT = keccak256("mock.singleuse.used");

    constructor(address executor_) {
        executor = executor_;
    }

    function swap(address tokenIn, address tokenOut, uint256 amount, bytes calldata) external override {
        require(msg.sender == executor, "executor");
        uint256 used;
        bytes32 slot = USED_SLOT;
        assembly ("memory-safe") { used := tload(slot) }
        require(used == 0, "singleUse: already used in tx");
        assembly ("memory-safe") { tstore(slot, 1) }
        calls++;
        IRouteExecutorPayerV3(executor).pay(tokenIn, address(0xdead), amount);
        IMintableV3(tokenOut).mint(executor, (amount * RATE_BPS) / 10000);
    }
}

/// @dev Attempts unauthorized `pay` calls against the executor.
contract MockStrangerPayerV3 {
    function steal(address executor, address token, uint256 amount) external {
        IRouteExecutorPayerV3(executor).pay(token, address(this), amount);
    }
}

/// @dev Overflow-safe V2 pair mock supporting type(uint128).max inputs and 2^111 reserves with 1e6 denominator.
contract MockOverflowSafeV2Pair {
    using SafeERC20 for IERC20;

    address public immutable token0;
    address public immutable token1;
    uint32 public immutable multiplier;
    uint32 public immutable denominator;
    uint112 private reserve0;
    uint112 private reserve1;

    constructor(address a, address b, uint32 multiplier_, uint32 denominator_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        multiplier = multiplier_;
        denominator = denominator_;
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, 0);
    }

    function setReserves(uint112 r0, uint112 r1) external {
        reserve0 = r0;
        reserve1 = r1;
    }

    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata) external {
        require(amount0Out > 0 || amount1Out > 0, "INSUFFICIENT_OUTPUT");
        require(amount0Out < reserve0 && amount1Out < reserve1, "INSUFFICIENT_LIQUIDITY");
        if (amount0Out > 0) IERC20(token0).safeTransfer(to, amount0Out);
        if (amount1Out > 0) IERC20(token1).safeTransfer(to, amount1Out);
        uint256 bal0 = IERC20(token0).balanceOf(address(this));
        uint256 bal1 = IERC20(token1).balanceOf(address(this));
        uint256 in0 = bal0 > reserve0 - amount0Out ? bal0 - (reserve0 - amount0Out) : 0;
        uint256 in1 = bal1 > reserve1 - amount1Out ? bal1 - (reserve1 - amount1Out) : 0;
        require(in0 > 0 || in1 > 0, "INSUFFICIENT_INPUT");
        if (in0 > 0) {
            uint256 maxOut = Math.mulDiv(in0 * multiplier, reserve1, uint256(reserve0) * denominator + in0 * multiplier);
            require(amount1Out <= maxOut, "K");
        }
        if (in1 > 0) {
            uint256 maxOut = Math.mulDiv(in1 * multiplier, reserve0, uint256(reserve1) * denominator + in1 * multiplier);
            require(amount0Out <= maxOut, "K");
        }
    }
}

/// @dev Virtuals Bonding mock that returns configurable `bool` on buy/sell to test `ARC-04`.
contract MockBoolVirtualsBonding {
    bool public returnOk = true;
    address public immutable router;

    constructor(address router_) {
        router = router_;
    }

    function setReturnOk(bool v) external {
        returnOk = v;
    }

    function buy(uint256, address, uint256, uint256) external payable returns (bool) {
        return returnOk;
    }

    function sell(uint256, address, uint256, uint256) external view returns (bool) {
        return returnOk;
    }
}

/// @dev Target emitting a 500 KB revert bomb to prove bounded returndata truncation in AchSponsoredExecutorV4.
contract MockRevertBombTarget {
    fallback() external payable {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0xdeadbeef)
            revert(ptr, 500000)
        }
    }
}

/// @dev Target delivering ERC-20 output while returning stray native currency to msg.sender.
contract MockStrayNativeTarget {
    function deliverWithStrayNative(
        address tokenIn,
        address tokenOut,
        address recipient,
        uint256 amountIn,
        uint256 outAmt,
        uint256 strayWei
    ) external {
        IERC20(tokenIn).transferFrom(msg.sender, address(0xdead), amountIn);
        MockERC20(tokenOut).mint(recipient, outAmt);
        (bool ok,) = msg.sender.call{value: strayWei}("");
        require(ok, "stray native");
    }

    receive() external payable {}
}

/// @dev Owner contract whose receive() attempts to reenter AchSponsoredExecutorV4.rescueETH().
contract MockReentrantRescueOwner {
    address public sponsored;
    bool public reentryAttempted;
    bool public reentrySucceeded;

    function setSponsored(address s) external {
        sponsored = s;
    }

    function callRescueETH() external {
        (bool ok,) = sponsored.call(abi.encodeWithSignature("rescueETH()"));
        require(ok, "rescueETH failed");
    }

    function callRescueTokens(address token, uint256 amount) external {
        (bool ok,) = sponsored.call(abi.encodeWithSignature("rescueTokens(address,uint256)", token, amount));
        require(ok, "rescueTokens failed");
    }

    receive() external payable {
        if (sponsored != address(0) && !reentryAttempted) {
            reentryAttempted = true;
            (bool ok,) = sponsored.call(abi.encodeWithSignature("rescueETH()"));
            reentrySucceeded = ok;
        }
    }
}

/// @dev ERC20 token attempting to reenter rescueTokens() during transfer().
contract MockReentrantRescueToken is MockERC20 {
    address public target;
    bool public reentryAttempted;
    bool public reentrySucceeded;

    constructor() MockERC20("Reent", "RNT", 18) {}

    function setTarget(address t) external {
        target = t;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        super._transfer(from, to, amount);
        if (target != address(0) && !reentryAttempted) {
            reentryAttempted = true;
            (bool ok,) = target.call(abi.encodeWithSignature("rescueTokens(address,uint256)", address(this), 1));
            reentrySucceeded = ok;
        }
    }
}

/// @dev ERC20 tracking transferFrom calls to prove malformed routes revert before token pull (ARC-12).
contract MockPullTrackingERC20 {
    string public constant name = "PullTrack";
    string public constant symbol = "PTK";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    uint256 public transferFromCalls;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        transferFromCalls++;
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev V4 PoolManager mock recording `lastCallbackReturnLen` and fractional native payouts for ARC-01 & BASE-10.
contract MockV4ManagerReturnCheck is IPoolManager {
    using SafeERC20 for IERC20;

    uint256 public rateBps = 15000;
    uint256 public lastCallbackReturnLen = type(uint256).max;

    function setRateBps(uint256 r) external {
        rateBps = r;
    }

    function unlock(bytes calldata data) external returns (bytes memory result) {
        result = IUnlockCallback(msg.sender).unlockCallback(data);
        lastCallbackReturnLen = result.length;
    }

    function swap(PoolKey memory, SwapParams memory params, bytes calldata) external view returns (BalanceDelta) {
        require(params.amountSpecified < 0, "exact in");
        uint256 amountIn = uint256(-params.amountSpecified);
        uint256 amountOut = (amountIn * rateBps) / 10000;
        if (params.zeroForOne) {
            return BalanceDelta.wrap((int256(-int128(uint128(amountIn))) << 128) | int256(uint256(uint128(amountOut))));
        }
        return BalanceDelta.wrap(
            (int256(int128(uint128(amountOut))) << 128) | int256(uint256(uint128(-int128(uint128(amountIn)))))
        );
    }

    function settle() external payable returns (uint256) {
        return msg.value;
    }

    function take(Currency currency, address to, uint256 amount) external {
        address token = Currency.unwrap(currency);
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "send");
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    function sync(Currency) external {}
    function initialize(PoolKey memory, uint160) external pure returns (int24) { return 0; }
    function getSlot0(bytes32) external pure returns (uint160, int24, uint24, uint24) { return (1, 0, 0, 0); }
    receive() external payable {}
}

/// @dev Infinity Vault mock recording `lastCallbackReturnLen` (for CROSS-03 / BASE-10) and supporting 5B/25B CL tests.
contract MockInfinityVaultReturnCheck is IInfinityVault {
    using SafeERC20 for IERC20;

    address public manager;
    address public locker;
    uint256 public unsettled;
    address private synced;
    uint256 private reserve;
    uint256 public lastCallbackReturnLen = type(uint256).max;
    mapping(address => mapping(address => int256)) private _deltas;

    function currencyDelta(address settler, Currency currency) external view returns (int256) {
        return _deltas[settler][Currency.unwrap(currency)];
    }

    function setManager(address value) external {
        manager = value;
    }

    function account(address who, address currency, int256 amount) external {
        require(msg.sender == manager && locker == who, "account");
        int256 beforeValue = _deltas[who][currency];
        int256 afterValue = beforeValue + amount;
        if (beforeValue == 0 && afterValue != 0) unsettled++;
        if (beforeValue != 0 && afterValue == 0) unsettled--;
        _deltas[who][currency] = afterValue;
    }

    function lock(bytes calldata data) external returns (bytes memory result) {
        require(locker == address(0), "locked");
        locker = msg.sender;
        result = IInfinityLockCallback(msg.sender).lockAcquired(data);
        lastCallbackReturnLen = result.length;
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
        int256 beforeValue = _deltas[msg.sender][synced];
        int256 afterValue = beforeValue + int256(paid);
        if (beforeValue == 0 && afterValue != 0) unsettled++;
        if (beforeValue != 0 && afterValue == 0) unsettled--;
        _deltas[msg.sender][synced] = afterValue;
    }

    function take(Currency currency, address to, uint256 amount) external {
        address c = Currency.unwrap(currency);
        require(locker == msg.sender && _deltas[msg.sender][c] >= int256(amount), "take");
        int256 beforeValue = _deltas[msg.sender][c];
        int256 afterValue = beforeValue - int256(amount);
        if (beforeValue == 0 && afterValue != 0) unsettled++;
        if (beforeValue != 0 && afterValue == 0) unsettled--;
        _deltas[msg.sender][c] = afterValue;
        IERC20(c).safeTransfer(to, amount);
    }
}

/// @dev Companion Infinity CL manager for MockInfinityVaultReturnCheck verifying key fields.
contract MockInfinityCLManagerCheck is IInfinityCLManager {
    address public immutable vault;
    uint24 public lastFee;
    bytes32 public lastParams;
    uint160 public lastLimit;

    constructor(address vault_) {
        vault = vault_;
    }

    function swap(InfinityCLPoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (BalanceDelta)
    {
        require(key.poolManager == address(this) && params.amountSpecified < 0 && hookData.length == 0, "swap");
        lastFee = key.fee;
        lastParams = key.parameters;
        lastLimit = params.sqrtPriceLimitX96;
        uint256 input = uint256(-params.amountSpecified);
        int128 owed = -int128(uint128(input));
        int128 output = int128(uint128(input * 2));
        int128 a0 = params.zeroForOne ? owed : output;
        int128 a1 = params.zeroForOne ? output : owed;
        MockInfinityVaultReturnCheck(vault).account(msg.sender, Currency.unwrap(key.currency0), int256(a0));
        MockInfinityVaultReturnCheck(vault).account(msg.sender, Currency.unwrap(key.currency1), int256(a1));
        return BalanceDelta.wrap((int256(a0) << 128) | int256(uint256(uint128(a1))));
    }
}
