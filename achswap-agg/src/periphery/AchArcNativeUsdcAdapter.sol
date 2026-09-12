// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/* ── The contracts this adapter is allowed to talk to ───────────────────────── */

interface IV2Router {
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;

    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountADesired,
        uint256 amountBDesired,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity);
}

/// @dev The legacy deadline-bearing SwapRouter. AchSwap's V3 fork ships no Router02.
interface IV3SwapRouter {
    struct ExactInputParams {
        bytes   path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24  fee;
        int24   tickLower;
        int24   tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params)
        external payable returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
}

interface IAchExecutionRouter {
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
    ) external payable returns (uint256 netOut);
}

/**
 * @title  AchArcNativeUsdcAdapter
 * @notice Lets a user pay for an existing AchSwap operation with native USDC.
 *
 * ── What this is, and what it is not ────────────────────────────────────────
 *
 * On Arc, USDC has two interfaces onto one balance: the gas currency, spendable
 * through `msg.value` at 18 decimals, and the ERC20 at 0x3600…, which reads and
 * transfers the same balance at 6 decimals. Every router, pool, position and
 * allowance in this system speaks the 6-decimal ERC20. Nothing speaks native —
 * Uniswap's forks were deployed here with `WETH9` pointing at UnsupportedProtocol,
 * so `addLiquidityETH` and the ETH swap entry points revert on every call.
 *
 * The only thing standing between a user's gas balance and those routers is the
 * decimal shift. This contract is that shift and nothing else. It does not choose
 * routes, pools, fee tiers, ticks, or prices, and it holds no opinion about any of
 * them: whatever the caller passes through is what the router receives. Compare
 * with `AchV2NativeTokenAdapter` and `AchV3NativeTokenAdapter` in the parent
 * directory, which implement `IAdapter` and are driven by the quote engine. This
 * one implements nothing, is registered nowhere, and is called directly.
 *
 * ── Why the balance arithmetic looks the way it does ────────────────────────
 *
 * Because the two interfaces are one balance, `msg.value` arriving here has
 * *already* raised `usdc.balanceOf(address(this))` by `msg.value / 1e12`. There is
 * no deposit step and nothing to wrap. It also means a naive "spend my whole USDC
 * balance" would quietly spend anything a previous caller left behind, so every
 * operation measures against `reserved` — the balance that was here before this
 * call — and can neither spend nor refund a wei of it. A caller gets back exactly
 * what a caller put in.
 *
 * The contract is ownerless and has no rescue path, which is the other half of that
 * property: there is no key that can move a stranded balance either. Nothing here
 * accrues a balance in normal operation.
 *
 * ── Guarantees ──────────────────────────────────────────────────────────────
 *
 *  - `amount6 * 1e12 == msg.value` exactly. A value carrying sub-unit dust is
 *    rejected rather than truncated, because truncated dust is unrecoverable.
 *  - Allowances are granted for the exact amount and cleared in the same call.
 *  - Every target is an immutable set at construction. There is no call with a
 *    caller-supplied target, selector, or calldata anywhere in this file.
 *  - Output, LP tokens and position NFTs are minted or sent straight to the
 *    recipient the caller named; they never rest here.
 *  - A downstream revert propagates. There is no try/catch and no partial success.
 */
contract AchArcNativeUsdcAdapter is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice 18-decimal native units per 1 six-decimal ERC20 unit.
    uint256 public constant SCALE = 1e12;

    /// @notice The dual-interface USDC contract (0x3600… on Arc).
    IERC20  public immutable usdc;
    /// @notice AchSwap V2 Router02 — swaps and add-liquidity.
    address public immutable v2Router;
    /// @notice AchSwap V3 SwapRouter (legacy, deadline in params).
    address public immutable v3SwapRouter;
    /// @notice AchSwap V3 NonfungiblePositionManager.
    address public immutable v3PositionManager;
    /// @notice AchSwap aggregator execution router.
    address public immutable aggregator;

    /// @param usdcIn    Native USDC spent, in 6-decimal units.
    /// @param refunded  Returned to the caller unspent, in 6-decimal units.
    event NativeUsdcForwarded(
        address indexed caller,
        address indexed target,
        uint256 usdcIn,
        uint256 refunded
    );

    constructor(
        address _usdc,
        address _v2Router,
        address _v3SwapRouter,
        address _v3PositionManager,
        address _aggregator
    ) {
        require(
            _usdc != address(0) &&
            _v2Router != address(0) &&
            _v3SwapRouter != address(0) &&
            _v3PositionManager != address(0) &&
            _aggregator != address(0),
            "zero address"
        );
        usdc = IERC20(_usdc);
        v2Router = _v2Router;
        v3SwapRouter = _v3SwapRouter;
        v3PositionManager = _v3PositionManager;
        aggregator = _aggregator;
    }

    /* ── Swaps ──────────────────────────────────────────────────────────────── */

    /**
     * @notice V2 swap paying with native USDC. `path[0]` must be the USDC ERC20.
     * @dev Routed through the fee-on-transfer entry point deliberately: it enforces
     *      `amountOutMin` against the recipient's real balance delta, which is the
     *      correct check for every token and the only correct one for a taxed
     *      output. The input side is USDC, which is never taxed.
     * @return amountOut Tokens the recipient actually received.
     */
    function swapV2(
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountOut) {
        (uint256 amount6, uint256 reserved) = _receiveNative();
        _checkRecipient(to);
        require(path.length >= 2 && path[0] == address(usdc), "path");

        address tokenOut = path[path.length - 1];
        uint256 balanceBefore = IERC20(tokenOut).balanceOf(to);

        usdc.forceApprove(v2Router, amount6);
        IV2Router(v2Router).swapExactTokensForTokensSupportingFeeOnTransferTokens(
            amount6, amountOutMin, path, to, deadline
        );
        _clearAllowance(address(usdc), v2Router);

        // Only now is `tokenOut` touched, and it is an address the caller chose.
        amountOut = IERC20(tokenOut).balanceOf(to) - balanceBefore;
        _refundNative(v2Router, amount6, reserved);
    }

    /**
     * @notice V3 swap paying with native USDC. `path` is the encoded V3 path and
     *         must begin with the USDC ERC20; a single hop is a 43-byte path.
     */
    function swapV3(
        bytes calldata path,
        uint256 amountOutMin,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountOut) {
        (uint256 amount6, uint256 reserved) = _receiveNative();
        _checkRecipient(recipient);
        require(path.length >= 43 && address(bytes20(path[0:20])) == address(usdc), "path");

        usdc.forceApprove(v3SwapRouter, amount6);
        amountOut = IV3SwapRouter(v3SwapRouter).exactInput(
            IV3SwapRouter.ExactInputParams({
                path: path,
                recipient: recipient,
                deadline: deadline,
                amountIn: amount6,
                amountOutMinimum: amountOutMin
            })
        );

        _clearAllowance(address(usdc), v3SwapRouter);
        _refundNative(v3SwapRouter, amount6, reserved);
    }

    /**
     * @notice Aggregator swap paying with native USDC.
     * @dev `tokenIn` is the USDC ERC20 rather than `address(0)`, so the route is an
     *      ordinary ERC20 route. That is the point: the engine's native legs have to
     *      land on whole 1e12 multiples, which constrains how it may split, and a
     *      6-decimal input has no such constraint. `routeData` must have been quoted
     *      for the ERC20 input for the same reason.
     */
    function swapAggregator(
        address tokenOut,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 sourceMask,
        uint16  maxFeeBps,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 netOut) {
        (uint256 amount6, uint256 reserved) = _receiveNative();
        _checkRecipient(recipient);

        usdc.forceApprove(aggregator, amount6);
        netOut = IAchExecutionRouter(aggregator).swapWithSourceMaskAndMaxFee(
            address(usdc), tokenOut, amount6, amountOutMin, recipient, referrer,
            routeData, sourceMask, maxFeeBps, deadline
        );

        _clearAllowance(address(usdc), aggregator);
        _refundNative(aggregator, amount6, reserved);
    }

    /* ── Liquidity ──────────────────────────────────────────────────────────── */

    /**
     * @notice Add V2 liquidity with native USDC on one side.
     *
     * The caller supplies `token` by approving *this contract*, not the router, and
     * supplies USDC through `msg.value`. LP tokens are minted to `to`; the unused
     * remainder of both sides comes back in the same transaction.
     */
    function addLiquidityV2(
        address token,
        uint256 amountTokenDesired,
        uint256 amountTokenMin,
        uint256 amountUsdcMin,
        address to,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountToken, uint256 amountUsdc, uint256 liquidity) {
        (uint256 amount6, uint256 reserved) = _receiveNative();
        _checkRecipient(to);
        require(token != address(usdc), "token");

        (uint256 tokenIn, uint256 tokenReserved) = _pull(token, amountTokenDesired);

        usdc.forceApprove(v2Router, amount6);
        IERC20(token).forceApprove(v2Router, tokenIn);

        (amountToken, amountUsdc, liquidity) = IV2Router(v2Router).addLiquidity(
            token, address(usdc), tokenIn, amount6, amountTokenMin, amountUsdcMin, to, deadline
        );

        _clearAllowance(token, v2Router);
        _clearAllowance(address(usdc), v2Router);
        _refundToken(token, tokenReserved);
        _refundNative(v2Router, amount6, reserved);
    }

    /**
     * @notice Mint a V3 position with native USDC on one side.
     *
     * `params` is the position manager's own `MintParams`, passed through untouched
     * apart from the two desired amounts: the USDC side is replaced by the amount
     * `msg.value` actually converts to, and the paired side by the amount that
     * actually arrived, which differ only for a token charging a transfer fee. Ticks,
     * fee tier, minimums, deadline and recipient are the caller's, unread by this
     * contract beyond checking that the recipient is a third party.
     *
     * The position NFT is minted directly to `params.recipient`.
     */
    function mintV3(INonfungiblePositionManager.MintParams calldata params)
        external payable nonReentrant
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        (uint256 amount6, uint256 reserved) = _receiveNative();
        _checkRecipient(params.recipient);

        bool usdcIsToken0 = params.token0 == address(usdc);
        require(usdcIsToken0 != (params.token1 == address(usdc)), "usdc side");
        require((usdcIsToken0 ? params.amount0Desired : params.amount1Desired) == amount6, "amount");

        address paired = usdcIsToken0 ? params.token1 : params.token0;
        (uint256 pairedIn, uint256 pairedReserved) =
            _pull(paired, usdcIsToken0 ? params.amount1Desired : params.amount0Desired);

        usdc.forceApprove(v3PositionManager, amount6);
        IERC20(paired).forceApprove(v3PositionManager, pairedIn);

        (tokenId, liquidity, amount0, amount1) = INonfungiblePositionManager(v3PositionManager).mint(
            INonfungiblePositionManager.MintParams({
                token0: params.token0,
                token1: params.token1,
                fee: params.fee,
                tickLower: params.tickLower,
                tickUpper: params.tickUpper,
                amount0Desired: usdcIsToken0 ? amount6 : pairedIn,
                amount1Desired: usdcIsToken0 ? pairedIn : amount6,
                amount0Min: params.amount0Min,
                amount1Min: params.amount1Min,
                recipient: params.recipient,
                deadline: params.deadline
            })
        );

        _clearAllowance(paired, v3PositionManager);
        _clearAllowance(address(usdc), v3PositionManager);
        _refundToken(paired, pairedReserved);
        _refundNative(v3PositionManager, amount6, reserved);
    }

    /* ── Internals ──────────────────────────────────────────────────────────── */

    /**
     * @dev Converts `msg.value` and separates it from anything already here.
     * @return amount6  The caller's USDC, in 6-decimal units.
     * @return reserved The balance that predates this call, which is untouchable.
     */
    function _receiveNative() private view returns (uint256 amount6, uint256 reserved) {
        amount6 = msg.value / SCALE;
        require(amount6 > 0 && amount6 * SCALE == msg.value, "value");
        // Underflows — and so reverts — if the native credit did not land as ERC20
        // balance, which is the case on any chain where 0x3600 is not dual-interface.
        reserved = usdc.balanceOf(address(this)) - amount6;
    }

    /// @dev Pulls `amount` of a paired token, reporting what actually arrived.
    function _pull(address token, uint256 amount) private returns (uint256 received, uint256 reserved) {
        require(amount > 0, "amount");
        reserved = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        received = IERC20(token).balanceOf(address(this)) - reserved;
        require(received > 0, "zero received");
    }

    /**
     * @dev Drops an allowance the moment the call it was granted for returns.
     *
     * Ordered so that no allowance is ever outstanding while code the caller chose is
     * running — the paired token's own `transfer` during a refund, a swap output's
     * `balanceOf`, or the caller's fallback receiving the refund itself. A partially
     * used allowance is normal here: a V3 mint takes what the tick range fits and
     * leaves the rest.
     *
     * All five targets pull with `transferFrom(msg.sender, …)`, so a leftover allowance
     * is not reachable by a third party today — only by the adapter, which has no
     * function that spends one on a caller's behalf. This ordering is what keeps that
     * from being load-bearing: it holds even against a target that later takes an
     * explicit payer, which is how a permit2-style router works.
     */
    function _clearAllowance(address token, address spender) private {
        IERC20(token).forceApprove(spender, 0);
    }

    /// @dev Returns the caller's unspent USDC as native value. Always last.
    function _refundNative(address spender, uint256 amount6, uint256 reserved) private {
        uint256 left = usdc.balanceOf(address(this)) - reserved;
        if (left > 0) {
            // Native and ERC20 are one balance, so the value to send is always here.
            (bool ok, ) = msg.sender.call{value: left * SCALE}("");
            require(ok, "refund");
        }
        emit NativeUsdcForwarded(msg.sender, spender, amount6, left);
    }

    /// @dev Returns the caller's unspent share of a paired token.
    function _refundToken(address token, uint256 reserved) private {
        uint256 left = IERC20(token).balanceOf(address(this)) - reserved;
        if (left > 0) IERC20(token).safeTransfer(msg.sender, left);
    }

    /**
     * @dev A recipient of this contract would put swap output or an LP balance into
     *      the pot `_refundNative` measures against, so it is refused rather than reasoned
     *      about. address(0) is refused because several downstream calls accept it.
     */
    function _checkRecipient(address recipient) private view {
        require(recipient != address(0) && recipient != address(this), "recipient");
    }
}
