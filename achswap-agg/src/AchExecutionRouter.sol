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

    uint16 public constant MAX_PROTOCOL_FEE_BPS = 15;

    uint256 private _lock = 1;
    modifier nonReentrant() { require(_lock == 1, "reentrant"); _lock = 2; _; _lock = 1; }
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
        require(protocolFeeBps() <= maxFeeBps, "fee exceeds max");
        require(amountIn > 0, "zero in");
        require(amountOutMin > 0, "zero min out");
        require(recipient != address(0), "zero recipient");
        updatedNativeRemaining = nativeRemaining;

        RouteSegment[] memory segs = abi.decode(routeData, (RouteSegment[]));
        uint256 nS = segs.length;
        require(nS >= 1 && nS <= 3, "bad route");

        // Validate the complete route before pulling user funds. A route cannot
        // repeat an adapter or split across two adapters backed by the same
        // underlying liquidity domain.
        uint256 sum;
        uint256 seenAdapters;
        bytes32[3] memory seenDomains;
        for (uint256 i = 0; i < nS; i++) {
            RouteSegment memory segment = segs[i];
            require(segment.bps > 0, "zero bps");
            require(segment.adapterIdx < quoteEngine.adapterCount(), "adapter");
            uint256 adapterBit = uint256(1) << segment.adapterIdx;
            require((seenAdapters & adapterBit) == 0, "duplicate adapter");
            seenAdapters |= adapterBit;

            bytes32 domain = quoteEngine.adapterLiquidityDomain(segment.adapterIdx);
            require(domain != bytes32(0), "liquidity domain");
            for (uint256 j = 0; j < i; j++) require(seenDomains[j] != domain, "duplicate liquidity");
            seenDomains[i] = domain;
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

        uint256 grossOut;
        uint256 remaining = swapAmountIn;

        for (uint256 i = 0; i < nS; i++) {
            RouteSegment memory seg = segs[i];
            require((sourceMask & (uint256(1) << seg.adapterIdx)) != 0, "source disabled");
            (IAdapter adapter, bool active,) = quoteEngine.adapters(seg.adapterIdx);
            require(active, "adapter inactive");
            uint256 inAmt = (i == nS - 1) ? remaining : swapAmountIn * seg.bps / 10000;
            remaining -= inAmt;

            (uint256 callValue, uint256 adapterAmountIn) = _fundAdapter(adapter, nativeIn, tokenIn, inAmt);
            if ((taxedInput || adapterAmountIn < inAmt) && !_supportsFeeOnTransferInput(adapter)) {
                revert("adapter rejects taxed input");
            }

            uint256 beforeOut = nativeOut
                ? address(this).balance - callValue
                : IERC20(tokenOut).balanceOf(address(this));

            // Adapter outputs to this contract; fee deducted after loop from actual received balance.
            adapter.execute{value: callValue}(
                tokenIn, tokenOut, adapterAmountIn, seg.data, address(this)
            );

            uint256 out = nativeOut
                ? address(this).balance - beforeOut
                : IERC20(tokenOut).balanceOf(address(this)) - beforeOut;
            grossOut += out;
        }

        // ── Fee ───────────────────────────────────────────────────────
        uint16 currentFeeBps = protocolFeeBps();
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
