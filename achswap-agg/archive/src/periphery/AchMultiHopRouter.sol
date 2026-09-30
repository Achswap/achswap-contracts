// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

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
 * @title  AchMultiHopRouter
 * @notice Chains aggregator swaps so one hop can use a source the next hop does not.
 *
 * ── The gap this closes ─────────────────────────────────────────────────────
 *
 * AchQuoteEngine splits a trade *across* sources in parallel, but each split's whole
 * path has to live inside a single adapter: a RouteSegment names one adapter and that
 * adapter walks the entire tokenIn->tokenOut path itself. So a pair whose two halves
 * sit on two different protocols is unreachable, however deep both halves are.
 *
 * Measured on Arc, with USDC as the intermediate:
 *
 *   EURC -> 401K    no route      8,817 via Uniswap V3 then Uniswap V2
 *   EURC -> pUSDC   no route      9,229 via the same pairing
 *   EURC -> KTEST   no route  4,567,005 via the same pairing
 *
 * Not "a worse price" — no price at all. This contract executes such a route as a
 * sequence of ordinary aggregator swaps, each of which keeps its own split search,
 * source mask and fee ceiling.
 *
 * ── Why it is a separate contract ───────────────────────────────────────────
 *
 * Because every adapter's `setExecutor` is set-once. Teaching AchExecutionRouter to
 * chain legs itself would mean redeploying it, and with it all three adapters, the
 * quote engine and the native adapter — replacing the entire live aggregator with
 * new, unaudited code. Nothing here touches a deployed contract: this calls the
 * existing router through its ordinary public entry point, exactly as a user would.
 *
 * ── The cost, stated plainly ────────────────────────────────────────────────
 *
 * Each leg is a full aggregator swap, so **the protocol fee is charged once per leg**.
 * Two legs at the current 30 bps cost about 60 bps rather than 30. That is the price
 * of reusing the core. The frontend compares final net output against end-to-end
 * routes, so an extra leg must justify its fee. A single-fee version requires a
 * different core entry point.
 *
 * ── Accounting ──────────────────────────────────────────────────────────────
 *
 * Every amount that moves between legs is a measured balance delta, never a quoted
 * figure: a leg's real output is what the next leg spends. That is what makes a
 * transfer-taxed intermediate safe, and it is also why a balance sitting here from a
 * previous caller can never be spent. The immutable execution router measures each
 * leg recipient's balance delta and returns that exact amount.
 *
 * ── Slippage ────────────────────────────────────────────────────────────────
 *
 * Every leg is bounded, and not by choice: AchExecutionRouter rejects a zero minimum
 * outright, so a leg with unbounded slippage cannot be expressed through this contract
 * at all. The last leg's minimum is the user's own bound and is re-checked here against
 * the recipient's real balance delta, which also covers a shortfall anywhere earlier —
 * less out of leg one is less out of leg two.
 */
contract AchMultiHopRouter is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice Legs a route may contain. Each is a full aggregator swap.
    uint8 public constant MAX_LEGS = 3;

    /// @notice The deployed AchExecutionRouter. Immutable: the only contract called.
    address public immutable executionRouter;

    /// @param tokenOut     This leg's output. The next leg's input, or the trade's.
    /// @param amountOutMin Floor for this leg alone. The final leg's floor is the
    ///                     user's slippage bound and is re-checked here afterwards.
    /// @param routeData    RouteSegment[] from AchQuoteEngine, quoted for this leg.
    /// @param sourceMask   Sources this leg may use. Legs may name different ones.
    struct Leg {
        address tokenOut;
        uint256 amountOutMin;
        bytes   routeData;
        uint256 sourceMask;
    }

    event MultiHopSwap(
        address indexed caller,
        address indexed recipient,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint8   legs
    );

    constructor(address _executionRouter) {
        require(_executionRouter != address(0), "zero address");
        executionRouter = _executionRouter;
    }

    /**
     * @notice Swap `tokenIn` to the last leg's `tokenOut` through intermediate hops.
     *
     * `tokenIn` may be `address(0)` for native currency, in which case `msg.value`
     * must equal `amountIn` exactly — the execution router refunds any excess to its
     * caller, and this contract deliberately cannot receive native currency.
     *
     * An ERC20 `tokenIn` must be approved to *this* contract, not to the router.
     *
     * @return amountOut What `recipient` actually received, by balance delta.
     */
    function swapMultiHop(
        address tokenIn,
        uint256 amountIn,
        Leg[] calldata legs,
        address recipient,
        address referrer,
        uint16  maxFeeBps,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountOut) {
        require(legs.length >= 2 && legs.length <= MAX_LEGS, "legs");
        require(amountIn > 0, "amount");
        require(recipient != address(0) && recipient != address(this), "recipient");

        address finalToken = legs[legs.length - 1].tokenOut;

        // Every intermediate must be a real ERC20 this contract can hold and re-spend.
        // Native currency as an intermediate would need a receive(), which would let
        // value arrive here outside a swap; the final leg may still deliver native
        // because it goes straight to the recipient.
        for (uint256 i = 0; i < legs.length - 1; i++) {
            require(legs[i].tokenOut != address(0), "native hop");
        }

        uint256 carried = _takeInput(tokenIn, amountIn);
        address carriedToken = tokenIn;

        // Legs before the last settle here, so their output can fund the next one.
        for (uint256 i = 0; i < legs.length - 1; i++) {
            // AchExecutionRouter already returns its recipient's actual balance
            // delta (including transfer taxes), not the adapter's reported output.
            // Reuse it instead of paying for the same two balanceOf calls again.
            carried = _runLeg(carriedToken, carried, legs[i], address(this), referrer, maxFeeBps, deadline);
            require(carried > 0, "empty hop");
            carriedToken = legs[i].tokenOut;
        }

        // The last leg pays the recipient directly, so nothing rests here.
        Leg calldata last = legs[legs.length - 1];
        uint256 recipientBefore = _balanceOf(finalToken, recipient);
        _runLeg(carriedToken, carried, last, recipient, referrer, maxFeeBps, deadline);
        amountOut = _balanceOf(finalToken, recipient) - recipientBefore;

        // The router enforced this floor on its own reported figure; this re-checks it
        // against what the recipient's balance actually grew by, which is the only
        // number that is true for a token that taxes its transfers.
        require(amountOut >= last.amountOutMin, "slippage");

        emit MultiHopSwap(
            msg.sender, recipient, tokenIn, finalToken, amountIn, amountOut, uint8(legs.length)
        );
    }

    /* ── Internals ──────────────────────────────────────────────────────────── */

    /**
     * @dev Brings the caller's input under this contract's control.
     *      Returns what actually arrived, which is less than `amountIn` for a token
     *      that taxes transfers.
     */
    function _takeInput(address tokenIn, uint256 amountIn) private returns (uint256 received) {
        if (tokenIn == address(0)) {
            // Exactly, not at least: excess would be refunded to this contract by the
            // router, and this contract has no way to receive it.
            require(msg.value == amountIn, "value");
            return amountIn;
        }

        require(msg.value == 0, "value");
        uint256 before = IERC20(tokenIn).balanceOf(address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        received = IERC20(tokenIn).balanceOf(address(this)) - before;
        require(received > 0, "zero received");
    }

    /**
     * @dev One aggregator swap. The allowance is granted for exactly this leg's input
     *      and cleared before returning, so no allowance is ever outstanding while a
     *      later leg — or a token contract the caller chose — has control.
     */
    function _runLeg(
        address tokenIn,
        uint256 amountIn,
        Leg calldata leg,
        address legRecipient,
        address referrer,
        uint16  maxFeeBps,
        uint256 deadline
    ) private returns (uint256 netOut) {
        uint256 value;
        if (tokenIn == address(0)) {
            value = amountIn;
        } else {
            IERC20(tokenIn).forceApprove(executionRouter, amountIn);
        }

        netOut = IAchExecutionRouter(executionRouter).swapWithSourceMaskAndMaxFee{value: value}(
            tokenIn,
            leg.tokenOut,
            amountIn,
            leg.amountOutMin,
            legRecipient,
            referrer,
            leg.routeData,
            leg.sourceMask,
            maxFeeBps,
            deadline
        );

        if (tokenIn != address(0)) IERC20(tokenIn).forceApprove(executionRouter, 0);
    }

    /// @dev Balance of `token`, or native balance when `token` is address(0).
    function _balanceOf(address token, address account) private view returns (uint256) {
        return token == address(0) ? account.balance : IERC20(token).balanceOf(account);
    }
}
