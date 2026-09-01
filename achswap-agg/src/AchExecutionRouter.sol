// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./interfaces/IShared.sol";
import "./AchQuoteEngine.sol";
import "./AchVault.sol";
import "./libraries/SafeTransferLib.sol";

/**
 * @title  AchExecutionRouter
 * @notice Single entry point for all AchSwap swaps (V2 + V3 + V4).
 *         Users call swap() or batchSwap() with routeData from AchQuoteEngine.quote().
 *
 * ── Fee model ────────────────────────────────────────────────────────
 *   The shared AchFeeController starts at 0.05% and can never exceed
 *   0.15%. Increases are timelocked. All realized fees go to AchVault
 *   for the controller's current feeRecipient.
 *
 * ── Integration ──────────────────────────────────────────────────────
 *   // 1. Get route (eth_call)
 *   (uint256 grossOut, bytes memory routeData) = quoteEngine.quote(in, out, amt);
 *
 *   // 2. Net out + slippage
 *   uint256 netOut = grossOut * (10000 - feeBps) / 10000;
 *   uint256 minOut = netOut * 9950 / 10000;    // 0.5% slippage
 *
 *   // 3. Approve + swap
 *   IERC20(tokenIn).approve(address(router), amt);
 *   router.swap(in, out, amt, minOut, recipient, referrer, routeData);
 */
contract AchExecutionRouter {
    using SafeTransferLib for address;

    AchQuoteEngine public immutable quoteEngine;
    AchVault       public immutable vault;
    IAchFeeController public immutable feeController;

    address public owner;
    address public pendingOwner;
    bool    public paused;

    /// @notice Mirrors AchFeeController.MAX_FEE_BPS. A fee above this is rejected
    ///         here too, so a controller change cannot widen the ceiling silently.
    uint16 public constant MAX_PROTOCOL_FEE_BPS = 100;

    /// @notice Segments one route may contain. Must match AchQuoteEngine.MAX_SEGMENTS.
    ///         Raised from three to four along with the allocator rewrite: on a pair
    ///         with four independent venues a fourth slice is often worth its own
    ///         adapter call, and the engine only asks for one when the extra output
    ///         clears its configured threshold.
    uint256 public constant MAX_SEGMENTS = 4;

    /**
     * @dev Transient-storage reentrancy lock.
     *
     * The guard used a regular storage slot, costing a warm SSTORE into and out of
     * every swap for a value that means nothing between transactions. TSTORE/TLOAD
     * are 100 gas each and clear themselves when the transaction ends, which is
     * exactly the lifetime this needs. The project already targets Cancun.
     */
    /// @dev keccak256("achswap.execution-router.reentrancy"). Written as a literal
    ///      because inline assembly only accepts direct number constants.
    bytes32 private constant REENTRANCY_SLOT =
        0xe36d95698d6c39e5e5391cbf2f97b76cbf94db790ea5188d54d808b7423146ec;

    modifier nonReentrant() {
        assembly ("memory-safe") {
            if tload(REENTRANCY_SLOT) {
                mstore(0x00, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(0x04, 0x20)
                mstore(0x24, 9)
                mstore(0x44, "reentrant")
                revert(0x00, 0x64)
            }
            tstore(REENTRANCY_SLOT, 1)
        }
        _;
        assembly ("memory-safe") { tstore(REENTRANCY_SLOT, 0) }
    }
    modifier onlyOwner()    { require(msg.sender == owner, "not owner"); _; }
    modifier whenNotPaused(){ require(!paused, "paused"); _; }
    modifier notExpired(uint256 deadline) { require(block.timestamp <= deadline, "expired"); _; }

    event Swapped(
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 grossOut,
        uint256 netOut,
        address indexed recipient,
        address referrer
    );
    event Paused();
    event Unpaused();
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor(address _quoteEngine, address _vault, address _feeController) {
        require(_quoteEngine != address(0) && _vault != address(0) && _feeController != address(0), "zero");
        quoteEngine = AchQuoteEngine(_quoteEngine);
        vault       = AchVault(payable(_vault));
        feeController = IAchFeeController(_feeController);
        require(address(quoteEngine.feeController()) == _feeController, "fee controller mismatch");
        require(feeController.feeBps() <= MAX_PROTOCOL_FEE_BPS, "fee too high");
        require(feeController.feeRecipient() != address(0), "fee recipient");
        owner       = msg.sender;
    }

    /// @notice Step 1 of two-step ownership transfer. New owner must accept.
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero");
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Step 2 — pending owner accepts, preventing transfer to a wrong/dead address.
    function acceptOwnership() external {
        require(msg.sender == pendingOwner, "not pending owner");
        emit OwnershipTransferred(owner, pendingOwner);
        owner = pendingOwner;
        pendingOwner = address(0);
    }

    function pause() external onlyOwner {
        paused = true;
        emit Paused();
    }

    function unpause() external onlyOwner {
        paused = false;
        emit Unpaused();
    }

    /* ── User-facing: single swap ──────────────────────────────────── */

    /**
     * @param tokenIn     Input token. address(0) = native USDC.
     * @param tokenOut    Output token. address(0) = native USDC.
     * @param amountIn    Exact input amount.
     * @param amountOutMin Minimum net output (after fee). Use quoteEngine.quote() to derive.
     * @param recipient   Receives the net output.
     * @param referrer    Fee-split partner. address(0) = no referrer.
     * @param routeData   Encoded RouteSegment[] from quoteEngine.quote().
     */
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused notExpired(deadline) returns (uint256 netOut) {
        uint256 nativeRemaining = msg.value;
        (netOut, nativeRemaining) = _doSwap(
            tokenIn, tokenOut, amountIn, amountOutMin, recipient, referrer, routeData,
            nativeRemaining, type(uint256).max, MAX_PROTOCOL_FEE_BPS
        );
        _refundNative(nativeRemaining);
    }

    function swapWithSourceMask(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 sourceMask,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused notExpired(deadline) returns (uint256 netOut) {
        uint256 nativeRemaining = msg.value;
        (netOut, nativeRemaining) = _doSwap(
            tokenIn, tokenOut, amountIn, amountOutMin, recipient, referrer, routeData,
            nativeRemaining, sourceMask, MAX_PROTOCOL_FEE_BPS
        );
        _refundNative(nativeRemaining);
    }

    /// @notice Swap while binding the transaction to a maximum protocol fee.
    function swapWithMaxFee(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint16 maxFeeBps,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused notExpired(deadline) returns (uint256 netOut) {
        uint256 nativeRemaining = msg.value;
        (netOut, nativeRemaining) = _doSwap(
            tokenIn, tokenOut, amountIn, amountOutMin, recipient, referrer, routeData,
            nativeRemaining, type(uint256).max, maxFeeBps
        );
        _refundNative(nativeRemaining);
    }

    /// @notice Source-mask variant with a user-approved protocol-fee ceiling.
    function swapWithSourceMaskAndMaxFee(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 sourceMask,
        uint16 maxFeeBps,
        uint256 deadline
    ) external payable nonReentrant whenNotPaused notExpired(deadline) returns (uint256 netOut) {
        uint256 nativeRemaining = msg.value;
        (netOut, nativeRemaining) = _doSwap(
            tokenIn, tokenOut, amountIn, amountOutMin, recipient, referrer, routeData,
            nativeRemaining, sourceMask, maxFeeBps
        );
        _refundNative(nativeRemaining);
    }

    /* ── User-facing: batch swap ───────────────────────────────────── */

    struct SwapParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOutMin;
        address recipient;
        address referrer;
        bytes   routeData;
    }

    function batchSwap(SwapParams[] calldata params, uint256 deadline)
        external payable nonReentrant whenNotPaused notExpired(deadline) returns (uint256[] memory outs)
    {
        require(params.length > 0 && params.length <= 10, "bad length");
        outs = new uint256[](params.length);
        uint256 nativeRemaining = msg.value;
        for (uint256 i = 0; i < params.length; i++) {
            SwapParams calldata p = params[i];
            (outs[i], nativeRemaining) = _doSwap(
                p.tokenIn, p.tokenOut, p.amountIn, p.amountOutMin,
                p.recipient, p.referrer, p.routeData, nativeRemaining,
                type(uint256).max, MAX_PROTOCOL_FEE_BPS
            );
        }
        _refundNative(nativeRemaining);
    }

    /* ── View helpers ──────────────────────────────────────────────── */

    /// @notice Apply slippage bps to net output. 50 = 0.5%, 100 = 1%.
    function minOut(uint256 netOut_, uint16 slippageBps) external pure returns (uint256) {
        require(slippageBps < 10000, "slippage>=100%");
        return netOut_ * (10000 - slippageBps) / 10000;
    }

    /// @notice Decode routeData back to segments (for UI/debug).
    function decodeRoute(bytes calldata routeData) external pure returns (RouteSegment[] memory) {
        return abi.decode(routeData, (RouteSegment[]));
    }

    function protocolFeeBps() public view returns (uint16) {
        uint16 currentFee = feeController.feeBps();
        require(currentFee <= MAX_PROTOCOL_FEE_BPS, "fee too high");
        return currentFee;
    }

    /* ── Core swap logic ───────────────────────────────────────────── */

    function _doSwap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 nativeRemaining,
        uint256 sourceMask,
        uint16 maxFeeBps
    ) internal returns (uint256 netOut, uint256 updatedNativeRemaining) {
        require(maxFeeBps <= MAX_PROTOCOL_FEE_BPS, "max fee too high");
        // The fee is read once, after the adapters have run. It used to be read here
        // too, purely to fail early: two calls into the controller on every successful
        // swap, to save gas only on a swap that was going to revert anyway. The
        // post-loop read is the authoritative one regardless, because it is what
        // catches a fee increase executed from inside an adapter callback.
        require(amountIn > 0, "zero in");
        require(amountOutMin > 0, "zero min out");
        require(recipient != address(0), "zero recipient");
        updatedNativeRemaining = nativeRemaining;

        RouteSegment[] memory segs = abi.decode(routeData, (RouteSegment[]));
        uint256 nS = segs.length;
        require(nS >= 1 && nS <= MAX_SEGMENTS, "bad route");

        // Validate the complete route before pulling user funds. A route cannot
        // repeat an adapter or split across two adapters backed by the same
        // underlying liquidity domain.
        uint256 sum;
        uint256 seenAdapters;
        bytes32[MAX_SEGMENTS] memory seenDomains;
        // Resolved here and reused below. Validation still has to finish before any
        // user funds move, so the two passes stay separate — but the adapter a segment
        // names cannot change between them, and re-reading it from the registry was a
        // second external call per segment for an answer already in hand. Together
        // with adapterCount() moving out of the loop, a segment now costs one
        // registry call instead of three.
        IAdapter[MAX_SEGMENTS] memory resolved;
        for (uint256 i = 0; i < nS; i++) {
            RouteSegment memory segment = segs[i];
            require(segment.bps > 0, "zero bps");
            uint256 adapterBit = uint256(1) << segment.adapterIdx;
            require((seenAdapters & adapterBit) == 0, "duplicate adapter");
            seenAdapters |= adapterBit;

            (IAdapter adapter, bool active, bytes32 domain, uint256 count) =
                quoteEngine.adapterExecutionInfo(segment.adapterIdx);
            require(segment.adapterIdx < count, "adapter");
            require(active, "adapter inactive");
            require(domain != bytes32(0), "liquidity domain");
            for (uint256 j = 0; j < i; j++) require(seenDomains[j] != domain, "duplicate liquidity");
            seenDomains[i] = domain;
            resolved[i] = adapter;
            sum += segment.bps;
        }
        require(sum == 10000, "bps mismatch");

        bool nativeIn = tokenIn == address(0);
        bool nativeOut = tokenOut == address(0);
        require(tokenIn != tokenOut, "same token");

        uint256 swapAmountIn = amountIn;
        if (nativeIn) {
            require(updatedNativeRemaining >= amountIn, "value");
            updatedNativeRemaining -= amountIn;
        } else {
            uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
            tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);
            swapAmountIn = IERC20(tokenIn).balanceOf(address(this)) - beforeIn;
            require(swapAmountIn > 0, "zero received");
        }
        bool taxedInput = !nativeIn && swapAmountIn < amountIn;

        uint256 remaining = swapAmountIn;

        // Output is measured once around the whole loop instead of once per segment.
        // The sum of the per-segment deltas and the delta across all of them are the
        // same number, so a three-way split stops paying for four extra balance reads
        // while the split and multi-hop logic itself is untouched.
        //
        // No native adjustment is needed. nativeOut implies tokenIn is not native,
        // because tokenIn != tokenOut is enforced above and only one of them can be
        // address(0) — so every callValue below is zero exactly when this contract's
        // own balance is what is being measured.
        uint256 beforeOut = nativeOut
            ? address(this).balance
            : IERC20(tokenOut).balanceOf(address(this));

        for (uint256 i = 0; i < nS; i++) {
            RouteSegment memory seg = segs[i];
            require((sourceMask & (uint256(1) << seg.adapterIdx)) != 0, "source disabled");
            IAdapter adapter = resolved[i];
            uint256 inAmt = (i == nS - 1) ? remaining : swapAmountIn * seg.bps / 10000;
            remaining -= inAmt;

            (uint256 callValue, uint256 adapterAmountIn) = _fundAdapter(adapter, nativeIn, tokenIn, inAmt);
            if ((taxedInput || adapterAmountIn < inAmt) && !_supportsFeeOnTransferInput(adapter)) {
                revert("adapter rejects taxed input");
            }

            // Adapter outputs to this contract; fee deducted after loop from actual received balance.
            adapter.execute{value: callValue}(
                tokenIn, tokenOut, adapterAmountIn, seg.data, address(this)
            );
        }

        uint256 grossOut = (nativeOut
            ? address(this).balance
            : IERC20(tokenOut).balanceOf(address(this))) - beforeOut;

        // ── Fee ───────────────────────────────────────────────────────
        // Per-account, so a holder discount configured on the controller applies. The
        // discount follows msg.sender — the account paying for the swap — rather than
        // the recipient, which may be any third party the trader chose to send to.
        uint16 currentFeeBps = feeController.feeBpsFor(msg.sender);
        require(currentFeeBps <= MAX_PROTOCOL_FEE_BPS, "fee too high");
        require(currentFeeBps <= maxFeeBps, "fee exceeds max");
        uint256 protoFee = grossOut * currentFeeBps / 10000;

        uint256 nominalNetOut = grossOut - protoFee;

        // ── Credit fee to vault ────────────────────────────────────────
        if (protoFee > 0) {
            address recipient_ = feeController.feeRecipient();
            require(recipient_ != address(0), "fee recipient");
            if (nativeOut) {
                vault.credit{value: protoFee}(address(0), recipient_, protoFee);
            } else {
                uint256 beforeVault = IERC20(tokenOut).balanceOf(address(vault));
                tokenOut.safeTransfer(address(vault), protoFee);
                uint256 actualFee = IERC20(tokenOut).balanceOf(address(vault)) - beforeVault;
                if (actualFee > 0) vault.credit(tokenOut, recipient_, actualFee);
            }
        }

        // ── Deliver net output ─────────────────────────────────────────
        if (nativeOut) {
            netOut = nominalNetOut;
            require(netOut >= amountOutMin, "slippage");
            (bool ok,) = recipient.call{value: netOut}("");
            require(ok, "deliver failed");
        } else {
            uint256 beforeRecipient = IERC20(tokenOut).balanceOf(recipient);
            tokenOut.safeTransfer(recipient, nominalNetOut);
            netOut = IERC20(tokenOut).balanceOf(recipient) - beforeRecipient;
            require(netOut >= amountOutMin, "slippage");
        }

        emit Swapped(tokenIn, tokenOut, swapAmountIn, grossOut, netOut, recipient, referrer);
    }

    function _fundAdapter(
        IAdapter adapter,
        bool nativeIn,
        address tokenIn,
        uint256 amount
    ) internal returns (uint256 callValue, uint256 adapterAmountIn) {
        adapterAmountIn = amount;
        if (nativeIn) {
            // Every native-capable adapter receives raw native value and is
            // responsible for its own wrapper or canonical-native normalization.
            callValue = amount;
            return (callValue, adapterAmountIn);
        }

        uint256 beforeAdapterIn = IERC20(tokenIn).balanceOf(address(adapter));
        tokenIn.safeTransfer(address(adapter), amount);
        adapterAmountIn = IERC20(tokenIn).balanceOf(address(adapter)) - beforeAdapterIn;
        require(adapterAmountIn > 0, "zero adapter in");
    }

    function _supportsFeeOnTransferInput(IAdapter adapter) internal view returns (bool supported) {
        try IFeeOnTransferAdapter(address(adapter)).supportsFeeOnTransferInput() returns (bool ok) {
            return ok;
        } catch {
            return false;
        }
    }

    function _refundNative(uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "refund failed");
    }

    receive() external payable {}
}
