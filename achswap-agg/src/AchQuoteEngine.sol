// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./interfaces/IShared.sol";

/**
 * @title  AchQuoteEngine
 * @notice Queries all registered adapters and finds the best route including
 *         2-leg and 3-leg splits. Returns (grossOut, routeData) where routeData
 *         is passed directly to AchExecutionRouter.swap().
 *
 *         routeData = abi.encode(RouteSegment[])
 *
 *         eth_call only — never submit quote() as a transaction.
 */

struct RouteSegment {
    uint8   adapterIdx; // index into AchQuoteEngine.adapters[]
    uint16  bps;        // share of total amountIn (all segments sum to 10000)
    bytes   data;       // adapter-specific routeData from IAdapter.quote()
}

struct AdapterInfo {
    IAdapter adapter;
    bool     active;
    bool     feeless;
}

struct AdapterMetadata {
    uint8 protocol; // 1=V2, 2=V3, 3=V4, other values reserved for future sources
    bytes32 sourceId;
    bytes32 liquidityDomain; // adapters sharing underlying pools use the same domain
    address router;
    address factory;
    address quoter;
    address wrappedNative;
}

contract AchQuoteEngine {

    AdapterInfo[] public adapters;
    mapping(uint256 => AdapterMetadata) public adapterMetadata;
    mapping(address => bool) public adapterRegistered;
    address       public owner;
    address       public pendingOwner;
    address       public router; // AchExecutionRouter — set once, for reference

    IAchFeeController public immutable feeController;

    uint8 public constant MAX_ADAPTERS = 32;
    uint8 public constant MAX_SINGLE_QUOTE_ADAPTERS = 16;
    uint8 public constant MAX_SPLIT_QUOTE_ADAPTERS = 8;

    // Split search grids are owner-configurable so new liquidity conditions/forks can be tuned without redeploying.
    uint16[] public splits2;
    uint16[] public splits3A;
    uint16[] public splits3B;

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }

    event AdapterAdded(uint256 indexed idx, address adapter);
    event AdapterDeactivated(uint256 indexed idx);
    event AdapterActiveSet(uint256 indexed idx, bool active);
    event AdapterMetadataSet(
        uint256 indexed idx,
        uint8 protocol,
        bytes32 indexed sourceId,
        bytes32 indexed liquidityDomain
    );
    event RouterSet(address indexed router);
    event SplitRatiosSet(uint256 splits2Count, uint256 splits3Count);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor(address _feeController) {
        require(_feeController != address(0) && _feeController.code.length > 0, "fee controller");
        feeController = IAchFeeController(_feeController);
        owner = msg.sender;
        splits2.push(1000);
        splits2.push(2000);
        splits2.push(3000);
        splits2.push(4000);
        splits2.push(5000);
        splits2.push(6000);
        splits2.push(7000);
        splits2.push(8000);
        splits2.push(9000);

        _pushSplit3(3334, 3333);
        _pushSplit3(5000, 2500);
        _pushSplit3(2500, 5000);
        _pushSplit3(6000, 2000);
        _pushSplit3(2000, 6000);
        _pushSplit3(2000, 4000);
        _pushSplit3(4000, 2000);
        _pushSplit3(1000, 4500);
        _pushSplit3(4500, 1000);
    }

    /* ── Admin ─────────────────────────────────────────────────────── */

    /// @notice Every source must declare its underlying liquidity domain. This
    ///         prevents two adapters over the same pools from fabricating an
    ///         optimistic split quote.
    function addAdapterWithMetadata(
        address adapter,
        uint8 protocol,
        bytes32 sourceId,
        bytes32 liquidityDomain,
        address sourceRouter,
        address sourceFactory,
        address sourceQuoter,
        address wrappedNative
    ) external onlyOwner returns (uint256 idx) {
        require(IAdapter(adapter).protocolId() == protocol, "protocol mismatch");
        idx = _addAdapter(adapter);
        _setAdapterMetadata(
            idx, protocol, sourceId, liquidityDomain,
            sourceRouter, sourceFactory, sourceQuoter, wrappedNative
        );
    }

    function _addAdapter(address adapter) internal returns (uint256 idx) {
        require(adapter != address(0) && adapter.code.length > 0, "adapter");
        require(!adapterRegistered[adapter], "adapter exists");
        require(adapters.length < MAX_ADAPTERS, "too many adapters");
        bool fl = IAdapter(adapter).feeless();
        adapters.push(AdapterInfo(IAdapter(adapter), true, fl));
        adapterRegistered[adapter] = true;
        idx = adapters.length - 1;
        emit AdapterAdded(idx, adapter);
    }

    function deactivateAdapter(uint256 idx) external onlyOwner {
        adapters[idx].active = false;
        emit AdapterDeactivated(idx);
    }

    function setAdapterActive(uint256 idx, bool active) external onlyOwner {
        adapters[idx].active = active;
        emit AdapterActiveSet(idx, active);
    }

    function setAdapterMetadata(
        uint256 idx,
        uint8 protocol,
        bytes32 sourceId,
        address sourceRouter,
        address sourceFactory,
        address sourceQuoter,
        address wrappedNative
    ) external onlyOwner {
        require(idx < adapters.length, "adapter");
        require(adapters[idx].adapter.protocolId() == protocol, "protocol mismatch");
        AdapterMetadata storage current = adapterMetadata[idx];
        _setAdapterMetadata(
            idx, protocol, sourceId, current.liquidityDomain,
            sourceRouter, sourceFactory, sourceQuoter, wrappedNative
        );
    }

    function setSplitRatios(
        uint16[] calldata newSplits2,
        uint16[] calldata newSplits3A,
        uint16[] calldata newSplits3B
    ) external onlyOwner {
        require(newSplits2.length <= 32 && newSplits3A.length <= 32, "too many");
        require(newSplits3A.length == newSplits3B.length, "length");

        delete splits2;
        delete splits3A;
        delete splits3B;

        for (uint256 i = 0; i < newSplits2.length; i++) {
            require(newSplits2[i] > 0 && newSplits2[i] < 10000, "split2");
            splits2.push(newSplits2[i]);
        }

        for (uint256 i = 0; i < newSplits3A.length; i++) {
            require(newSplits3A[i] > 0 && newSplits3B[i] > 0, "split3");
            require(uint256(newSplits3A[i]) + uint256(newSplits3B[i]) < 10000, "split3 sum");
            _pushSplit3(newSplits3A[i], newSplits3B[i]);
        }

        emit SplitRatiosSet(splits2.length, splits3A.length);
    }

    function setRouter(address _router) external onlyOwner {
        require(_router != address(0), "zero");
        require(router == address(0), "router set");
        router = _router;
        emit RouterSet(_router);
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

    function adapterCount() external view returns (uint256) { return adapters.length; }

    function split2Count() external view returns (uint256) { return splits2.length; }
    function split3Count() external view returns (uint256) { return splits3A.length; }

    function protocolFeeBps() public view returns (uint16) { return feeController.feeBps(); }

    function adapterLiquidityDomain(uint256 idx) external view returns (bytes32) {
        require(idx < adapters.length, "adapter");
        return adapterMetadata[idx].liquidityDomain;
    }

    function quoteNet(address tokenIn, address tokenOut, uint256 amountIn)
        external returns (uint256 grossOut, uint256 netOut, bytes memory routeData)
    {
        (grossOut, routeData) = this.quote(tokenIn, tokenOut, amountIn);
        netOut = grossOut - (grossOut * protocolFeeBps() / 10000);
    }

    function quoteWithOptions(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 adapterMask,
        uint8 maxSplits
    ) external returns (uint256 bestOut, bytes memory routeData) {
        return _quote(tokenIn, tokenOut, amountIn, adapterMask, maxSplits);
    }

    function quoteNetWithOptions(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 adapterMask,
        uint8 maxSplits
    ) external returns (uint256 grossOut, uint256 netOut, bytes memory routeData) {
        (grossOut, routeData) = _quote(tokenIn, tokenOut, amountIn, adapterMask, maxSplits);
        netOut = grossOut - (grossOut * protocolFeeBps() / 10000);
    }

    /// @notice Quote using only adapters that explicitly support common
    ///         fee-on-transfer input tokens (currently the V2 supporting path).
    ///         Tax rates themselves are not standardized and cannot be inferred
    ///         on-chain, so callers should still simulate and set conservative
    ///         slippage. `adapterMask` keeps the user's source preferences.
    function quoteFeeOnTransferWithOptions(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 adapterMask,
        uint8 maxSplits
    ) external returns (uint256 grossOut, uint256 netOut, bytes memory routeData) {
        uint256 capableMask = feeOnTransferAdapterMask() & adapterMask;
        (grossOut, routeData) = _quote(tokenIn, tokenOut, amountIn, capableMask, maxSplits);
        netOut = grossOut - (grossOut * protocolFeeBps() / 10000);
    }

    function feeOnTransferAdapterMask() public view returns (uint256 mask) {
        for (uint256 i = 0; i < adapters.length; i++) {
            if (!adapters[i].active) continue;
            try IFeeOnTransferAdapter(address(adapters[i].adapter)).supportsFeeOnTransferInput()
                returns (bool supported)
            {
                if (supported) mask |= uint256(1) << i;
            } catch {}
        }
    }

    /* ── Quote ─────────────────────────────────────────────────────── */

    /**
     * @notice Find the best route across all adapters with split support.
     * @return bestOut   Gross output before protocol fee
     * @return routeData Pass to AchExecutionRouter.swap() routeData param
     */
    function quote(address tokenIn, address tokenOut, uint256 amountIn)
        external returns (uint256 bestOut, bytes memory routeData)
    {
        uint256 selected = _selectedAdapterCount(type(uint256).max);
        // Search splits only across a bounded candidate set. With 9-16 active
        // sources, the safe default still returns the best single-source route;
        // callers can then split-quote a top-eight, independent-domain mask.
        uint8 maxSplits = selected <= MAX_SPLIT_QUOTE_ADAPTERS ? 3 : 1;
        return _quote(tokenIn, tokenOut, amountIn, type(uint256).max, maxSplits);
    }

    function _quote(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 adapterMask,
        uint8 maxSplits
    ) internal returns (uint256 bestOut, bytes memory routeData) {
        require(amountIn > 0, "zero");
        require(maxSplits >= 1 && maxSplits <= 3, "splits");
        uint256 n = adapters.length;
        uint256 selected = _selectedAdapterCount(adapterMask);
        require(selected > 0, "no adapters");
        if (maxSplits == 1) require(selected <= MAX_SINGLE_QUOTE_ADAPTERS, "quote mask too wide");
        else require(selected <= MAX_SPLIT_QUOTE_ADAPTERS, "split mask too wide");

        // Per-adapter best single-leg output + routeData
        uint256[] memory perOut  = new uint256[](n);
        bytes[]   memory perData = new bytes[](n);

        /* ── 1. Single leg per adapter ────────────────────────────── */
        for (uint256 i = 0; i < n; i++) {
            if (!_adapterAllowed(i, adapterMask)) continue;
            try adapters[i].adapter.quote(tokenIn, tokenOut, amountIn)
                returns (uint256 o, bytes memory d)
            {
                if (o > 0) { perOut[i] = o; perData[i] = d; }
            } catch {}

            if (perOut[i] > bestOut) {
                bestOut   = perOut[i];
                routeData = _encode1(uint8(i), perData[i]);
            }
        }

        if (maxSplits == 1) return (bestOut, routeData);

        /* ── 2. Two-leg splits across distinct sources ────────────── */
        for (uint256 a = 0; a < n; a++) {
            if (!_adapterAllowed(a, adapterMask)) continue;
            for (uint256 b = a + 1; b < n; b++) {
                if (!_adapterAllowed(b, adapterMask)) continue;
                if (!_independentLiquidity(a, b)) continue;
                for (uint256 s = 0; s < splits2.length; s++) {
                    uint16  bA  = splits2[s];
                    uint16  bB  = uint16(10000 - bA);
                    uint256 inA = amountIn * bA / 10000;
                    uint256 inB = amountIn - inA;

                    (uint256 oA, bytes memory dA) = _quoteAdapter(a, tokenIn, tokenOut, inA);
                    (uint256 oB, bytes memory dB) = _quoteAdapter(b, tokenIn, tokenOut, inB);
                    if (oA == 0 || oB == 0) continue;
                    uint256 c  = oA + oB;

                    if (c > bestOut) {
                        bestOut   = c;
                        routeData = _encode2(uint8(a), bA, dA, uint8(b), bB, dB);
                    }
                }
            }
        }

        if (maxSplits == 2) return (bestOut, routeData);

        /* ── 3. Three-leg splits across distinct sources ──────────── */
        for (uint256 a = 0; a < n; a++) {
            if (!_adapterAllowed(a, adapterMask)) continue;
            for (uint256 b = a + 1; b < n; b++) {
                if (!_adapterAllowed(b, adapterMask)) continue;
                if (!_independentLiquidity(a, b)) continue;
                for (uint256 c = b + 1; c < n; c++) {
                    if (!_adapterAllowed(c, adapterMask)) continue;
                    if (!_independentLiquidity(a, c) || !_independentLiquidity(b, c)) continue;
                    for (uint256 s = 0; s < splits3A.length; s++) {
                        uint16  bA = splits3A[s];
                        uint16  bB = splits3B[s];
                        uint16  bC = uint16(10000 - bA - bB);
                        uint256 inA = amountIn * bA / 10000;
                        uint256 inB = amountIn * bB / 10000;
                        uint256 inC = amountIn - inA - inB;

                        (uint256 oA, bytes memory dA) = _quoteAdapter(a, tokenIn, tokenOut, inA);
                        (uint256 oB, bytes memory dB) = _quoteAdapter(b, tokenIn, tokenOut, inB);
                        (uint256 oC, bytes memory dC) = _quoteAdapter(c, tokenIn, tokenOut, inC);
                        if (oA == 0 || oB == 0 || oC == 0) continue;
                        uint256 tot = oA + oB + oC;

                        if (tot > bestOut) {
                            bestOut   = tot;
                            routeData = _encode3(
                                uint8(a), bA, dA,
                                uint8(b), bB, dB,
                                uint8(c), bC, dC
                            );
                        }
                    }
                }
            }
        }
    }

    /* ── Internal: re-quote a scaled input ──────────────────────────── */

    function _quoteAdapter(
        uint256 idx,
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) internal returns (uint256 amountOut, bytes memory routeData) {
        if (amountIn == 0 || !adapters[idx].active) return (0, "");
        try adapters[idx].adapter.quote(tokenIn, tokenOut, amountIn)
            returns (uint256 o, bytes memory d) { return (o, d); }
        catch { return (0, ""); }
    }

    function _adapterAllowed(uint256 idx, uint256 adapterMask) internal view returns (bool) {
        return adapters[idx].active && ((adapterMask & (uint256(1) << idx)) != 0);
    }

    function _selectedAdapterCount(uint256 adapterMask) internal view returns (uint256 count) {
        for (uint256 i = 0; i < adapters.length; i++) {
            if (_adapterAllowed(i, adapterMask)) count++;
        }
    }

    function _independentLiquidity(uint256 a, uint256 b) internal view returns (bool) {
        bytes32 domainA = adapterMetadata[a].liquidityDomain;
        bytes32 domainB = adapterMetadata[b].liquidityDomain;
        return domainA != bytes32(0) && domainB != bytes32(0) && domainA != domainB;
    }

    function _setAdapterMetadata(
        uint256 idx,
        uint8 protocol,
        bytes32 sourceId,
        bytes32 liquidityDomain,
        address sourceRouter,
        address sourceFactory,
        address sourceQuoter,
        address wrappedNative
    ) internal {
        require(protocol != 0, "protocol");
        require(sourceId != bytes32(0), "source id");
        require(liquidityDomain != bytes32(0), "liquidity domain");
        adapterMetadata[idx] = AdapterMetadata(
            protocol,
            sourceId,
            liquidityDomain,
            sourceRouter,
            sourceFactory,
            sourceQuoter,
            wrappedNative
        );
        emit AdapterMetadataSet(idx, protocol, sourceId, liquidityDomain);
    }

    function _pushSplit3(uint16 a, uint16 b) internal {
        splits3A.push(a);
        splits3B.push(b);
    }

    /* ── Internal: routeData encoding ────────────────────────────────── */

    function _encode1(uint8 a, bytes memory dA) internal pure returns (bytes memory) {
        RouteSegment[] memory segs = new RouteSegment[](1);
        segs[0] = RouteSegment(a, 10000, dA);
        return abi.encode(segs);
    }

    function _encode2(
        uint8 a, uint16 bA, bytes memory dA,
        uint8 b, uint16 bB, bytes memory dB
    ) internal pure returns (bytes memory) {
        RouteSegment[] memory segs = new RouteSegment[](2);
        segs[0] = RouteSegment(a, bA, dA);
        segs[1] = RouteSegment(b, bB, dB);
        return abi.encode(segs);
    }

    function _encode3(
        uint8 a, uint16 bA, bytes memory dA,
        uint8 b, uint16 bB, bytes memory dB,
        uint8 c, uint16 bC, bytes memory dC
    ) internal pure returns (bytes memory) {
        RouteSegment[] memory segs = new RouteSegment[](3);
        segs[0] = RouteSegment(a, bA, dA);
        segs[1] = RouteSegment(b, bB, dB);
        segs[2] = RouteSegment(c, bC, dC);
        return abi.encode(segs);
    }
}
