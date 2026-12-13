// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Currency, BalanceDelta, PoolKey, IPoolManager, IUnlockCallback} from "../../src/interfaces/ISharedBase.sol";
import {InfinityCLPoolKey, IInfinityCLManager, IInfinityVault, IInfinityLockCallback}
    from "../../src/interfaces/IInfinityCLBase.sol";
import {IV2FactoryBase, IV2PairBase} from "../../src/adapters/AchV2PairAdapterBase.sol";
import {IFeeKeyedPoolFactoryBase, ISpacingKeyedPoolFactoryBase, IConcentratedPoolBase}
    from "../../src/adapters/AchV3PoolAdapterBase.sol";
import {ISolidlyFactory3Arg, ISolidlyFactory2Arg, ISolidlyPoolBase} from "../../src/adapters/AchSolidlyV2AdapterBase.sol";
import {IAlgebraFactoryBase, IAlgebraPoolBase} from "../../src/adapters/AchAlgebraAdapterBase.sol";

// ── V2 Pair & Factory Mocks ─────────────────────────────────────────────────────────────────

contract MockV2Pair is IV2PairBase {
    using SafeERC20 for IERC20;

    address public immutable token0;
    address public immutable token1;
    uint32 public immutable multiplier;
    uint32 public immutable denominator;

    uint112 private _reserve0;
    uint112 private _reserve1;

    constructor(address tokenA, address tokenB, uint32 multiplier_, uint32 denominator_) {
        (token0, token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        multiplier = multiplier_;
        denominator = denominator_;
    }

    function syncReserves() external {
        _reserve0 = uint112(IERC20(token0).balanceOf(address(this)));
        _reserve1 = uint112(IERC20(token1).balanceOf(address(this)));
    }

    function getReserves() external view override returns (uint112, uint112, uint32) {
        return (_reserve0, _reserve1, uint32(block.timestamp));
    }

    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata) external override {
        require(amount0Out > 0 || amount1Out > 0, "INSUFFICIENT_OUTPUT");
        require(amount0Out < _reserve0 && amount1Out < _reserve1, "INSUFFICIENT_LIQUIDITY");
        if (amount0Out > 0) IERC20(token0).safeTransfer(to, amount0Out);
        if (amount1Out > 0) IERC20(token1).safeTransfer(to, amount1Out);

        uint256 bal0 = IERC20(token0).balanceOf(address(this));
        uint256 bal1 = IERC20(token1).balanceOf(address(this));
        uint256 amount0In = bal0 > _reserve0 - amount0Out ? bal0 - (_reserve0 - amount0Out) : 0;
        uint256 amount1In = bal1 > _reserve1 - amount1Out ? bal1 - (_reserve1 - amount1Out) : 0;
        require(amount0In > 0 || amount1In > 0, "INSUFFICIENT_INPUT");

        uint256 feeDiff = denominator - multiplier;
        uint256 bal0Adj = bal0 * denominator - amount0In * feeDiff;
        uint256 bal1Adj = bal1 * denominator - amount1In * feeDiff;
        require(bal0Adj * bal1Adj >= uint256(_reserve0) * uint256(_reserve1) * (uint256(denominator) ** 2), "K");

        _reserve0 = uint112(bal0);
        _reserve1 = uint112(bal1);
    }
}

contract MockV2Factory is IV2FactoryBase {
    mapping(address => mapping(address => address)) public getPair;

    function createPair(address tokenA, address tokenB, uint32 mult, uint32 denom) external returns (address pair) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        pair = address(new MockV2Pair(t0, t1, mult, denom));
        getPair[t0][t1] = pair;
        getPair[t1][t0] = pair;
    }
}

// ── V3 / Slipstream Pool & Factory Mocks ────────────────────────────────────────────────────

contract MockV3Pool is IConcentratedPoolBase {
    using SafeERC20 for IERC20;

    address public immutable token0;
    address public immutable token1;
    bytes4 public callbackSelector;
    uint256 public rateBps = 20000; // default 2x output rate for easy verification

    // Adversarial modes:
    // 0 = ok
    // 1 = wrong selector
    // 2 = replay callback twice
    // 3 = partial fill (owed < amountIn)
    // 4 = zero/positive paidOut (sign flip)
    // 5 = missing callback
    // 6 = reenter adapter.swap
    uint8 public mode;
    bytes public reentryPayload;

    constructor(address token0_, address token1_, bytes4 callbackSelector_) {
        token0 = token0_;
        token1 = token1_;
        callbackSelector = callbackSelector_;
    }

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function setCallbackSelector(bytes4 selector_) external {
        callbackSelector = selector_;
    }

    function setRateBps(uint256 rateBps_) external {
        rateBps = rateBps_;
    }

    function setReentryPayload(bytes calldata payload_) external {
        reentryPayload = payload_;
    }

    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160,
        bytes calldata data
    ) external override returns (int256 amount0, int256 amount1) {
        require(amountSpecified > 0, "amount");
        uint256 amountIn = uint256(amountSpecified);
        uint256 amountOut = (amountIn * rateBps) / 10000;

        address tokenIn = zeroForOne ? token0 : token1;
        address tokenOut = zeroForOne ? token1 : token0;
        IERC20(tokenOut).safeTransfer(recipient, amountOut);

        if (mode == 5) {
            return (0, 0);
        }

        int256 owed = mode == 3 ? int256(amountIn - 1) : int256(amountIn);
        int256 paidOut = mode == 4 ? int256(1) : -int256(amountOut);
        (amount0, amount1) = zeroForOne ? (owed, paidOut) : (paidOut, owed);

        bytes4 sel = mode == 1 ? bytes4(keccak256("wrongCallback(int256,int256,bytes)")) : callbackSelector;

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        (bool ok, bytes memory err) =
            msg.sender.call(abi.encodeWithSelector(sel, amount0, amount1, data));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(err, 32), mload(err))
            }
        }
        if (mode == 2) {
            (bool ok2, bytes memory err2) =
                msg.sender.call(abi.encodeWithSelector(sel, amount0, amount1, data));
            if (!ok2) {
                assembly ("memory-safe") {
                    revert(add(err2, 32), mload(err2))
                }
            }
        }
        if (mode == 6) {
            (bool ok3, bytes memory err3) = msg.sender.call(reentryPayload);
            if (!ok3) {
                assembly ("memory-safe") {
                    revert(add(err3, 32), mload(err3))
                }
            }
        }
        require(IERC20(tokenIn).balanceOf(address(this)) >= beforeIn + amountIn, "unpaid");
    }
}

contract MockV3FeeFactory is IFeeKeyedPoolFactoryBase {
    mapping(bytes32 => address) private _pools;

    function setPool(address tokenA, address tokenB, uint24 fee, address pool) external {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        _pools[keccak256(abi.encode(t0, t1, fee))] = pool;
    }

    function getPool(address tokenA, address tokenB, uint24 fee) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return _pools[keccak256(abi.encode(t0, t1, fee))];
    }
}

contract MockV3SpacingFactory is ISpacingKeyedPoolFactoryBase {
    mapping(bytes32 => address) private _pools;

    function setPool(address tokenA, address tokenB, int24 tickSpacing, address pool) external {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        _pools[keccak256(abi.encode(t0, t1, tickSpacing))] = pool;
    }

    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return _pools[keccak256(abi.encode(t0, t1, tickSpacing))];
    }
}

// ── Uniswap V4 PoolManager & Hook Mocks (supports Native ETH + ERC20) ───────────────────────

interface IMockV4Hook {
    function beforeSwap(address caller, PoolKey calldata key, bytes calldata hookData) external;
}

contract MockV4Hook is IMockV4Hook {
    address public reenterTarget;
    bytes public reenterData;
    uint256 public calls;
    bool public shouldRevert;

    function setReenter(address target_, bytes calldata data_) external {
        reenterTarget = target_;
        reenterData = data_;
    }

    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    function beforeSwap(address, PoolKey calldata, bytes calldata) external override {
        require(!shouldRevert, "hook revert");
        calls++;
        if (reenterTarget != address(0)) {
            (bool ok, bytes memory err) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(err, 32), mload(err))
                }
            }
        }
    }
}

contract MockV4PoolManager is IPoolManager {
    using SafeERC20 for IERC20;

    address public locker;
    uint256 public unsettled;
    address private _synced;
    uint256 private _reserve;
    uint256 public rateBps = 20000;

    // Adversarial modes:
    // 0 = ok
    // 1 = tamper callback data
    // 2 = skip callback
    // 3 = replay callback
    // 4 = partial fill
    // 5 = sign flip (paidOut <= 0)
    // 6 = bad settle return
    uint8 public mode;
    uint256 public lastCallbackReturnLen;
    mapping(address => mapping(address => int256)) public currencyDelta;

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function setRateBps(uint256 rateBps_) external {
        rateBps = rateBps_;
    }

    function _account(address who, address currency, int256 delta) private {
        int256 prev = currencyDelta[who][currency];
        int256 next = prev + delta;
        if (prev == 0 && next != 0) unsettled++;
        if (prev != 0 && next == 0) unsettled--;
        currencyDelta[who][currency] = next;
    }

    function unlock(bytes calldata data) external override returns (bytes memory result) {
        require(locker == address(0), "locked");
        locker = msg.sender;
        if (mode == 2) {
            locker = address(0);
            return "";
        }
        result = IUnlockCallback(msg.sender).unlockCallback(mode == 1 ? bytes.concat(data, hex"00") : data);
        lastCallbackReturnLen = result.length;
        if (mode == 3) {
            IUnlockCallback(msg.sender).unlockCallback(data);
        }
        require(unsettled == 0, "unsettled");
        locker = address(0);
    }

    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        override
        returns (BalanceDelta)
    {
        require(locker == msg.sender && params.amountSpecified < 0, "swap");
        if (key.hooks != address(0)) {
            IMockV4Hook(key.hooks).beforeSwap(msg.sender, key, hookData);
        }
        uint256 input = uint256(-params.amountSpecified);
        uint256 out = (input * rateBps) / 10000;
        int128 owed = -int128(uint128(mode == 4 ? input - 1 : input));
        int128 paid = mode == 5 ? int128(0) : int128(uint128(out));
        int128 amount0 = params.zeroForOne ? owed : paid;
        int128 amount1 = params.zeroForOne ? paid : owed;
        _account(msg.sender, Currency.unwrap(key.currency0), int256(amount0));
        _account(msg.sender, Currency.unwrap(key.currency1), int256(amount1));
        return BalanceDelta.wrap((int256(amount0) << 128) | int256(uint256(uint128(amount1))));
    }

    function sync(Currency currency) external override {
        require(locker == msg.sender, "locker");
        _synced = Currency.unwrap(currency);
        if (_synced != address(0)) {
            _reserve = IERC20(_synced).balanceOf(address(this));
        }
    }

    function settle() external payable override returns (uint256 paid) {
        require(locker == msg.sender, "locker");
        if (_synced == address(0)) {
            paid = msg.value;
        } else {
            require(msg.value == 0, "nonzero value");
            paid = IERC20(_synced).balanceOf(address(this)) - _reserve;
        }
        _account(msg.sender, _synced, int256(paid));
        _synced = address(0);
        if (mode == 6) return paid + 1;
    }

    function take(Currency currency, address to, uint256 amount) external override {
        address c = Currency.unwrap(currency);
        require(locker == msg.sender && currencyDelta[msg.sender][c] >= int256(amount), "take");
        _account(msg.sender, c, -int256(amount));
        if (c == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "eth take");
        } else {
            IERC20(c).safeTransfer(to, amount);
        }
    }

    receive() external payable {}
}

// ── PancakeSwap Infinity CL Vault & Manager Mocks (supports Native ETH + ERC20) ─────────────

contract MockInfinityVault is IInfinityVault {
    using SafeERC20 for IERC20;

    address public manager;
    address public locker;
    uint256 public unsettled;
    uint8 public mode;
    uint256 public lastCallbackReturnLen;
    address private _synced;
    uint256 private _reserve;
    mapping(address => mapping(address => int256)) private _currencyDelta;

    function currencyDelta(address settler, Currency currency) external view override returns (int256) {
        return _currencyDelta[settler][Currency.unwrap(currency)];
    }

    function setManager(address value) external {
        manager = value;
    }

    function setMode(uint8 value) external {
        mode = value;
    }

    function account(address who, address currency, int256 amount) external {
        require(msg.sender == manager && locker == who, "account");
        _account(who, currency, amount);
    }

    function _account(address who, address currency, int256 amount) private {
        int256 prev = _currencyDelta[who][currency];
        int256 next = prev + amount;
        if (prev == 0 && next != 0) unsettled++;
        if (prev != 0 && next == 0) unsettled--;
        _currencyDelta[who][currency] = next;
    }

    function lock(bytes calldata data) external override returns (bytes memory result) {
        require(locker == address(0), "locked");
        locker = msg.sender;
        if (mode == 2) {
            locker = address(0);
            return "";
        }
        result = IInfinityLockCallback(msg.sender).lockAcquired(mode == 1 ? bytes.concat(data, hex"00") : data);
        lastCallbackReturnLen = result.length;
        if (mode == 3) {
            IInfinityLockCallback(msg.sender).lockAcquired(data);
        }
        require(unsettled == 0, "vault unsettled");
        locker = address(0);
    }

    function sync(Currency currency) external override {
        require(locker == msg.sender, "locker");
        _synced = Currency.unwrap(currency);
        if (_synced != address(0)) {
            _reserve = IERC20(_synced).balanceOf(address(this));
        }
    }

    function settle() external payable override returns (uint256 paid) {
        require(locker == msg.sender, "locker");
        if (_synced == address(0)) {
            paid = msg.value;
        } else {
            require(msg.value == 0, "nonzero value");
            paid = IERC20(_synced).balanceOf(address(this)) - _reserve;
        }
        if (mode != 6) _account(msg.sender, _synced, int256(paid));
        _synced = address(0);
        if (mode == 5) return paid + 1;
    }

    function take(Currency currency, address to, uint256 amount) external override {
        address c = Currency.unwrap(currency);
        require(locker == msg.sender && _currencyDelta[msg.sender][c] >= int256(amount), "take");
        _account(msg.sender, c, -int256(amount));
        if (mode != 7) {
            if (c == address(0)) {
                (bool ok,) = to.call{value: amount}("");
                require(ok, "eth take");
            } else {
                IERC20(c).safeTransfer(to, amount);
            }
        }
    }

    receive() external payable {}
}

contract MockInfinityCLManager is IInfinityCLManager {
    address public immutable override vault;
    uint8 public mode;
    uint256 public rateBps = 20000;

    constructor(address vault_) {
        vault = vault_;
    }

    function setMode(uint8 value) external {
        mode = value;
    }

    function setRateBps(uint256 rateBps_) external {
        rateBps = rateBps_;
    }

    function swap(InfinityCLPoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        override
        returns (BalanceDelta)
    {
        require(key.poolManager == address(this) && params.amountSpecified < 0 && hookData.length == 0, "swap");
        require(MockInfinityVault(payable(vault)).locker() == msg.sender, "no lock");
        uint256 input = uint256(-params.amountSpecified);
        int128 owed = -int128(uint128(mode == 1 ? input - 1 : mode == 5 ? input + 1 : input));
        int128 output = mode == 2 ? int128(-1) : mode == 4 ? int128(0) : int128(uint128((input * rateBps) / 10000));
        int128 amount0 = params.zeroForOne ? owed : output;
        int128 amount1 = params.zeroForOne ? output : owed;
        MockInfinityVault(payable(vault)).account(msg.sender, Currency.unwrap(key.currency0), int256(amount0));
        MockInfinityVault(payable(vault)).account(
            msg.sender, Currency.unwrap(key.currency1), int256(amount1) + (mode == 3 ? int256(1) : int256(0))
        );
        return BalanceDelta.wrap((int256(amount0) << 128) | int256(uint256(uint128(amount1))));
    }
}

// ── Solidly V2 / Aerodrome Volatile & Stable Mocks ──────────────────────────────────────────

contract MockSolidlyPool is ISolidlyPoolBase {
    using SafeERC20 for IERC20;

    address public immutable override token0;
    address public immutable token1;
    bool public immutable stable;
    uint256 public immutable feeBps; // e.g., 30 for volatile (0.3%), 5 for stable (0.05%)

    uint256 public reserve0;
    uint256 public reserve1;

    constructor(address token0_, address token1_, bool stable_, uint256 feeBps_) {
        token0 = token0_;
        token1 = token1_;
        stable = stable_;
        feeBps = feeBps_;
    }

    function syncReserves() external {
        reserve0 = IERC20(token0).balanceOf(address(this));
        reserve1 = IERC20(token1).balanceOf(address(this));
    }

    function getAmountOut(uint256 amountIn, address tokenIn) public view override returns (uint256) {
        require(tokenIn == token0 || tokenIn == token1, "bad token");
        uint256 amtAfterFee = amountIn - (amountIn * feeBps) / 10000;
        (uint256 rIn, uint256 rOut) = tokenIn == token0 ? (reserve0, reserve1) : (reserve1, reserve0);
        if (!stable) {
            return (amtAfterFee * rOut) / (rIn + amtAfterFee);
        }
        // Simplified x^3*y + y^3*x >= k Newton solver (scaled to 18 decimals assuming matching decimals in mock)
        uint256 xy = _k(rIn, rOut);
        uint256 xNew = rIn + amtAfterFee;
        uint256 y = _getY(xNew, xy, rOut);
        return rOut > y ? rOut - y : 0;
    }

    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata) external override {
        require(amount0Out > 0 || amount1Out > 0, "ZERO_OUT");
        require(amount0Out < reserve0 && amount1Out < reserve1, "LIQUIDITY");
        if (amount0Out > 0) IERC20(token0).safeTransfer(to, amount0Out);
        if (amount1Out > 0) IERC20(token1).safeTransfer(to, amount1Out);

        uint256 bal0 = IERC20(token0).balanceOf(address(this));
        uint256 bal1 = IERC20(token1).balanceOf(address(this));
        uint256 in0 = bal0 > reserve0 - amount0Out ? bal0 - (reserve0 - amount0Out) : 0;
        uint256 in1 = bal1 > reserve1 - amount1Out ? bal1 - (reserve1 - amount1Out) : 0;
        require(in0 > 0 || in1 > 0, "ZERO_IN");

        uint256 fee0 = (in0 * feeBps) / 10000;
        uint256 fee1 = (in1 * feeBps) / 10000;
        uint256 adj0 = bal0 - fee0;
        uint256 adj1 = bal1 - fee1;
        if (!stable) {
            require(adj0 * adj1 >= reserve0 * reserve1, "K");
        } else {
            require(_k(adj0, adj1) >= _k(reserve0, reserve1), "STABLE_K");
        }
        reserve0 = bal0;
        reserve1 = bal1;
    }

    function _k(uint256 x, uint256 y) private pure returns (uint256) {
        uint256 _a = (x * y) / 1e18;
        uint256 _b = ((x * x) / 1e18 + (y * y) / 1e18);
        return (_a * _b) / 1e18;
    }

    function _f(uint256 x0, uint256 y) private pure returns (uint256) {
        uint256 _a = (x0 * y) / 1e18;
        uint256 _b = ((x0 * x0) / 1e18 + (y * y) / 1e18);
        return (_a * _b) / 1e18;
    }

    function _d(uint256 x0, uint256 y) private pure returns (uint256) {
        return (3 * x0 * ((y * y) / 1e18)) / 1e18 + ((((x0 * x0) / 1e18) * x0) / 1e18);
    }

    function _getY(uint256 x0, uint256 xy, uint256 y) private pure returns (uint256) {
        for (uint256 i; i < 64; ++i) {
            uint256 k = _f(x0, y);
            if (k < xy) {
                uint256 dy = ((xy - k) * 1e18) / _d(x0, y);
                if (dy == 0) return y + 1;
                y = y + dy;
            } else {
                uint256 dy = ((k - xy) * 1e18) / _d(x0, y);
                if (dy == 0) return y;
                y = y - dy;
            }
        }
        return y;
    }
}

contract MockSolidlyFactory is ISolidlyFactory3Arg {
    mapping(bytes32 => address) private _pools;

    function createPool(address tokenA, address tokenB, bool stable, uint256 feeBps, bool reverseOrder)
        external
        returns (address pool)
    {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        (address p0, address p1) = reverseOrder ? (t1, t0) : (t0, t1);
        pool = address(new MockSolidlyPool(p0, p1, stable, feeBps));
        _pools[keccak256(abi.encode(t0, t1, stable))] = pool;
    }

    function getPool(address tokenA, address tokenB, bool stable) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return _pools[keccak256(abi.encode(t0, t1, stable))];
    }
}

/// @dev Strict 2-arg Solidly factory matching live Aero Basic Volatile/Stable (3-arg getPool reverts!).
contract MockSolidly2ArgFactory is ISolidlyFactory2Arg {
    mapping(bytes32 => address) private _pools;

    function createPool(address tokenA, address tokenB, bool stable, uint256 feeBps, bool reverseOrder)
        external
        returns (address pool)
    {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        (address p0, address p1) = reverseOrder ? (t1, t0) : (t0, t1);
        pool = address(new MockSolidlyPool(p0, p1, stable, feeBps));
        _pools[keccak256(abi.encode(t0, t1))] = pool;
    }

    function getPool(address tokenA, address tokenB) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return _pools[keccak256(abi.encode(t0, t1))];
    }
}

// ── Algebra Integral Pool & Factory Mocks ───────────────────────────────────────────────────

contract MockAlgebraPool is IAlgebraPoolBase {
    using SafeERC20 for IERC20;

    address public immutable token0;
    address public immutable token1;
    bytes4 public callbackSelector;
    uint256 public rateBps = 20000;
    uint8 public mode; // 0 ok, 1 wrong selector, 2 replay, 3 partial fill, 4 sign flip, 5 missing callback

    constructor(address token0_, address token1_, bytes4 callbackSelector_) {
        token0 = token0_;
        token1 = token1_;
        callbackSelector = callbackSelector_;
    }

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function setRateBps(uint256 rateBps_) external {
        rateBps = rateBps_;
    }

    function swap(
        address recipient,
        bool zeroToOne,
        int256 amountRequired,
        uint160,
        bytes calldata data
    ) external override returns (int256 amount0, int256 amount1) {
        require(amountRequired > 0, "amount");
        uint256 amountIn = uint256(amountRequired);
        uint256 amountOut = (amountIn * rateBps) / 10000;

        address tokenIn = zeroToOne ? token0 : token1;
        address tokenOut = zeroToOne ? token1 : token0;
        IERC20(tokenOut).safeTransfer(recipient, amountOut);

        if (mode == 5) return (0, 0);

        int256 owed = mode == 3 ? int256(amountIn - 1) : int256(amountIn);
        int256 paidOut = mode == 4 ? int256(0) : -int256(amountOut);
        (amount0, amount1) = zeroToOne ? (owed, paidOut) : (paidOut, owed);

        bytes4 sel = mode == 1 ? bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)")) : callbackSelector;
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        (bool ok, bytes memory err) = msg.sender.call(abi.encodeWithSelector(sel, amount0, amount1, data));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(err, 32), mload(err))
            }
        }
        if (mode == 2) {
            (bool ok2, bytes memory err2) = msg.sender.call(abi.encodeWithSelector(sel, amount0, amount1, data));
            if (!ok2) {
                assembly ("memory-safe") {
                    revert(add(err2, 32), mload(err2))
                }
            }
        }
        require(IERC20(tokenIn).balanceOf(address(this)) >= beforeIn + amountIn, "unpaid");
    }
}

contract MockAlgebraFactory is IAlgebraFactoryBase {
    mapping(bytes32 => address) private _pools;

    function setPool(address tokenA, address tokenB, address pool) external {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        _pools[keccak256(abi.encode(t0, t1))] = pool;
    }

    function poolByPair(address tokenA, address tokenB) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return _pools[keccak256(abi.encode(t0, t1))];
    }
}
