// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {INonfungiblePositionManager} from "../periphery/AchArcNativeUsdcAdapter.sol";
import {AchArcNativeUsdcAdapter} from "../periphery/AchArcNativeUsdcAdapter.sol";
import {MockERC20} from "./MockERC20.sol";

/**
 * @title MockArcUsdc
 * @notice Arc's dual-interface USDC, close enough to test against.
 *
 * The property that matters — and the one an ordinary ERC20 mock cannot express — is
 * that the 6-decimal ERC20 balance and the 18-decimal native balance are one balance
 * seen two ways. Value arriving as `msg.value` raises `balanceOf` with no deposit
 * call, which is the whole reason the adapter under test is shaped as it is.
 *
 * So `balanceOf` reads the account's native balance and applies a signed adjustment
 * for everything this contract has moved:
 *
 *     balanceOf(a) = a.balance / 1e12 + adjustment[a]
 *
 * A transfer moves the adjustment rather than the native balance, which a contract
 * cannot do for an account it does not control. That leaves one visible divergence
 * from Arc: a contract that spends its USDC keeps the matching native balance here,
 * where on Arc both would fall together. It is invisible to the adapter, which reads
 * `balanceOf` for every decision and never its own `address(this).balance`, and the
 * two views stay consistent with each other across any sequence of calls — spending
 * drives the adjustment negative by exactly what the retained native balance adds
 * back. The refund path is therefore exercised for real: the value sent out is value
 * the mock genuinely holds.
 */
contract MockArcUsdc {
    string public constant name = "USD Coin";
    string public constant symbol = "USDC";
    uint8  public constant decimals = 6;
    uint256 public constant SCALE = 1e12;

    mapping(address => int256) public adjustment;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);

    function balanceOf(address account) public view returns (uint256) {
        int256 total = int256(account.balance / SCALE) + adjustment[account];
        return total > 0 ? uint256(total) : 0;
    }

    /// @notice Test-only: credit USDC without a matching native transfer.
    function deal(address to, uint256 amount) external {
        adjustment[to] += int256(amount);
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "allowance");
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(balanceOf(from) >= amount, "balance");
        adjustment[from] -= int256(amount);
        adjustment[to] += int256(amount);
        emit Transfer(from, to, amount);
    }
}

/* ── Downstream targets ─────────────────────────────────────────────────────── */

interface IMintableERC20 {
    function mint(address to, uint256 amount) external;
    function balanceOf(address) external view returns (uint256);
    function transferFrom(address, address, uint256) external returns (bool);
}

/**
 * @notice V2 router stand-in covering the two entry points the adapter uses.
 *
 * `spendBps` makes the swap pull less than it was offered. A real V2 swap always
 * spends the full input, but the adapter's refund path has to work on every flow,
 * and this is the only way to reach it from a swap.
 *
 * `stealBps` makes it pull *more* than `amountIn`, which is how the exactness of the
 * approval is tested: with an exact approval the extra pull has to fail.
 */
contract MockV2LiquidityRouter {
    uint256 public rateBps = 10000;
    uint16  public spendBps = 10000;
    uint16  public stealBps;
    bool    public shouldRevert;

    uint256 public reserveA;
    uint256 public reserveB;
    address public lpToken;

    uint256 public lastDeadline;
    address public lastRecipient;

    function setRateBps(uint256 v) external { rateBps = v; }
    function setSpendBps(uint16 v) external { spendBps = v; }
    function setStealBps(uint16 v) external { stealBps = v; }
    function setShouldRevert(bool v) external { shouldRevert = v; }
    function setLpToken(address v) external { lpToken = v; }
    function setReserves(uint256 a, uint256 b) external { reserveA = a; reserveB = b; }

    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external {
        require(!shouldRevert, "MockV2: forced failure");
        require(deadline >= block.timestamp, "EXPIRED");
        lastDeadline = deadline;
        lastRecipient = to;

        uint256 pull = (amountIn * spendBps) / 10000;
        if (stealBps > 0) pull = (amountIn * (10000 + uint256(stealBps))) / 10000;
        IMintableERC20(path[0]).transferFrom(msg.sender, address(this), pull);

        uint256 amountOut = (pull * rateBps) / 10000;
        require(amountOut >= amountOutMin, "INSUFFICIENT_OUTPUT_AMOUNT");
        IMintableERC20(path[path.length - 1]).mint(to, amountOut);
    }

    /// @dev Mirrors Uniswap's optimal-amount arithmetic so the change really is change.
    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountADesired,
        uint256 amountBDesired,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity) {
        require(!shouldRevert, "MockV2: forced failure");
        require(deadline >= block.timestamp, "EXPIRED");
        lastDeadline = deadline;
        lastRecipient = to;

        if (reserveA == 0 || reserveB == 0) {
            (amountA, amountB) = (amountADesired, amountBDesired);
        } else {
            uint256 bOptimal = (amountADesired * reserveB) / reserveA;
            if (bOptimal <= amountBDesired) {
                require(bOptimal >= amountBMin, "INSUFFICIENT_B_AMOUNT");
                (amountA, amountB) = (amountADesired, bOptimal);
            } else {
                uint256 aOptimal = (amountBDesired * reserveA) / reserveB;
                require(aOptimal <= amountADesired, "EXCESSIVE_A");
                require(aOptimal >= amountAMin, "INSUFFICIENT_A_AMOUNT");
                (amountA, amountB) = (aOptimal, amountBDesired);
            }
        }

        IMintableERC20(tokenA).transferFrom(msg.sender, address(this), amountA);
        IMintableERC20(tokenB).transferFrom(msg.sender, address(this), amountB);

        liquidity = amountA + amountB;
        IMintableERC20(lpToken).mint(to, liquidity);
    }
}

/// @notice Legacy V3 SwapRouter stand-in: `exactInput` with the deadline in params.
contract MockV3ExactInputRouter {
    struct ExactInputParams {
        bytes   path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    uint256 public rateBps = 10000;
    uint16  public spendBps = 10000;
    bool    public shouldRevert;
    uint256 public lastDeadline;
    bytes   public lastPath;

    function setRateBps(uint256 v) external { rateBps = v; }
    function setSpendBps(uint16 v) external { spendBps = v; }
    function setShouldRevert(bool v) external { shouldRevert = v; }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut) {
        require(!shouldRevert, "MockV3: forced failure");
        require(params.deadline >= block.timestamp, "Transaction too old");
        lastDeadline = params.deadline;
        lastPath = params.path;

        address tokenIn = address(bytes20(params.path[0:20]));
        address tokenOut = address(bytes20(params.path[params.path.length - 20:]));

        uint256 pull = (params.amountIn * spendBps) / 10000;
        IMintableERC20(tokenIn).transferFrom(msg.sender, address(this), pull);

        amountOut = (pull * rateBps) / 10000;
        require(amountOut >= params.amountOutMinimum, "Too little received");
        IMintableERC20(tokenOut).mint(params.recipient, amountOut);
    }
}

/// @notice NonfungiblePositionManager stand-in. `useBps` leaves change to refund.
contract MockPositionManager {
    uint16 public useBps = 10000;
    bool   public shouldRevert;

    uint256 public nextTokenId = 1;
    mapping(uint256 => address) public ownerOf;
    INonfungiblePositionManager.MintParams public lastParams;

    function setUseBps(uint16 v) external { useBps = v; }
    function setShouldRevert(bool v) external { shouldRevert = v; }

    function mint(INonfungiblePositionManager.MintParams calldata params)
        external payable returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        require(!shouldRevert, "MockNPM: forced failure");
        require(params.deadline >= block.timestamp, "Transaction too old");
        lastParams = params;

        amount0 = (params.amount0Desired * useBps) / 10000;
        amount1 = (params.amount1Desired * useBps) / 10000;
        require(amount0 >= params.amount0Min, "Price slippage check");
        require(amount1 >= params.amount1Min, "Price slippage check");

        IMintableERC20(params.token0).transferFrom(msg.sender, address(this), amount0);
        IMintableERC20(params.token1).transferFrom(msg.sender, address(this), amount1);

        tokenId = nextTokenId++;
        ownerOf[tokenId] = params.recipient;
        liquidity = uint128(amount0 + amount1);
    }
}

/// @notice Aggregator execution-router stand-in that records what it was handed.
contract MockAggregatorRouter {
    uint256 public rateBps = 10000;
    bool    public shouldRevert;

    address public lastTokenIn;
    address public lastReferrer;
    uint256 public lastSourceMask;
    uint16  public lastMaxFeeBps;
    uint256 public lastDeadline;
    bytes   public lastRouteData;

    function setRateBps(uint256 v) external { rateBps = v; }
    function setShouldRevert(bool v) external { shouldRevert = v; }

    function swapWithSourceMaskAndMaxFee(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 sourceMask,
        uint16  maxFeeBps,
        uint256 deadline
    ) external payable returns (uint256 netOut) {
        require(!shouldRevert, "MockAgg: forced failure");
        require(deadline >= block.timestamp, "expired");
        lastTokenIn = tokenIn;
        lastReferrer = referrer;
        lastSourceMask = sourceMask;
        lastMaxFeeBps = maxFeeBps;
        lastDeadline = deadline;
        lastRouteData = routeData;

        IMintableERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        netOut = (amountIn * rateBps) / 10000;
        require(netOut >= amountOutMin, "slippage");
        IMintableERC20(tokenOut).mint(recipient, netOut);
    }
}

/* ── Attackers ──────────────────────────────────────────────────────────────── */

/**
 * @notice Re-enters the adapter from the refund it is being paid.
 *
 * The reentry is wrapped in try/catch so the outer call still succeeds: a bare
 * reentry would revert the refund send, and "the whole transaction reverted" is weak
 * evidence that the guard is what stopped it. Catching lets the test read the actual
 * revert selector.
 */
contract ReentrantCaller {
    AchArcNativeUsdcAdapter public immutable adapter;
    address[] public path;

    bool public armed;
    bool public reentryAttempted;
    bytes4 public reentryError;

    constructor(AchArcNativeUsdcAdapter _adapter) {
        adapter = _adapter;
    }

    function attack(address[] calldata _path, uint256 value) external payable {
        path = _path;
        armed = true;
        adapter.swapV2{value: value}(0, _path, address(this), type(uint256).max);
        armed = false;
    }

    receive() external payable {
        if (!armed || reentryAttempted) return;
        reentryAttempted = true;
        try adapter.swapV2{value: 1e18}(0, path, address(this), type(uint256).max) {
            reentryError = bytes4(0);
        } catch (bytes memory reason) {
            bytes4 selector;
            if (reason.length >= 4) {
                assembly ("memory-safe") { selector := mload(add(reason, 0x20)) }
            }
            reentryError = selector;
        }
    }
}

/// @notice A caller that cannot accept the refund, to prove the refund is required.
contract RefusingCaller {
    AchArcNativeUsdcAdapter public immutable adapter;

    constructor(AchArcNativeUsdcAdapter _adapter) {
        adapter = _adapter;
    }

    function swap(address[] calldata path, uint256 value) external payable {
        adapter.swapV2{value: value}(0, path, address(this), type(uint256).max);
    }

    // Deliberately no receive().
}

interface IAllowanceView {
    function allowance(address owner, address spender) external view returns (uint256);
}

/**
 * @notice A paired token that looks at the adapter's allowances while it has control.
 *
 * `_refundToken` calls `transfer` on a token address the caller supplied, so this is a
 * real moment where caller-chosen code runs inside the adapter. It records what the
 * adapter still has approved at that instant. Both readings must be zero: the adapter
 * clears every allowance before any refund goes out.
 */
contract WatchfulToken is MockERC20 {
    address public adapter;
    address public spender;
    IAllowanceView public usdc;

    uint256 public usdcAllowanceSeen;
    uint256 public selfAllowanceSeen;
    bool    public observed;

    constructor() MockERC20("Watchful", "WATCH", 18) {}

    function watch(address _adapter, address _spender, address _usdc) external {
        adapter = _adapter;
        spender = _spender;
        usdc = IAllowanceView(_usdc);
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        // Only the refund: during the mint itself `to` is the spender, and the
        // allowance is legitimately still standing then.
        if (from == adapter && adapter != address(0) && to != spender && !observed) {
            observed = true;
            usdcAllowanceSeen = usdc.allowance(adapter, spender);
            selfAllowanceSeen = allowance[adapter][spender];
        }
        super._transfer(from, to, amount);
    }
}

interface IMultiHop {
    struct Leg {
        address tokenOut;
        uint256 amountOutMin;
        bytes   routeData;
        uint256 sourceMask;
    }

    function swapMultiHop(
        address tokenIn,
        uint256 amountIn,
        Leg[] calldata legs,
        address recipient,
        address referrer,
        uint16  maxFeeBps,
        uint256 deadline
    ) external payable returns (uint256);
}

/**
 * @notice An input token that re-enters the hop router while it has control.
 *
 * `_takeInput` calls `transferFrom` on a token address the caller chose, which is the
 * one place inside AchMultiHopRouter where caller-supplied code runs as a full call
 * rather than a staticcall. The re-entry is caught so the test can read the revert
 * selector instead of inferring the guard from a failed transaction.
 */
contract ReentrantMultiHopToken is MockERC20 {
    IMultiHop public immutable hop;

    IMultiHop.Leg[] private legs;
    address public recipient;
    bool public armed;
    bool public reentryAttempted;
    bytes4 public reentryError;

    constructor(IMultiHop _hop) MockERC20("Reentrant", "RE", 18) {
        hop = _hop;
    }

    function arm(IMultiHop.Leg[] calldata _legs, address _recipient) external {
        delete legs;
        for (uint256 i = 0; i < _legs.length; i++) legs.push(_legs[i]);
        recipient = _recipient;
        armed = true;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        super._transfer(from, to, amount);
        if (!armed || to != address(hop) || reentryAttempted) return;
        reentryAttempted = true;
        try hop.swapMultiHop(address(this), 1e18, legs, recipient, address(0), 100, type(uint256).max) {
            reentryError = bytes4(0);
        } catch (bytes memory reason) {
            bytes4 selector;
            if (reason.length >= 4) {
                assembly ("memory-safe") { selector := mload(add(reason, 0x20)) }
            }
            reentryError = selector;
        }
    }
}
