// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./interfaces/IShared.sol";

/**
 * @title  AchQuoteEngine
 * @notice Finds the best route for a swap across every registered source,
 *         including splits across independent liquidity.
 *         Returns (grossOut, routeData); routeData goes straight to
 *         AchExecutionRouter.swap().
 *
 *         routeData = abi.encode(RouteSegment[])
 *
 *         eth_call only — never submit quote() as a transaction.
 *
 * ── How the search works ────────────────────────────────────────────────────
 *
 * Splitting a trade well means answering two different questions, and they have
 * very different costs:
 *
 *   1. Which route does each source use?  (path discovery — expensive)
 *   2. How much of the trade should each source get?  (sizing — many samples)
 *
 * The previous implementation answered both at once: it enumerated every pair and
 * triple of sources against a fixed grid of split ratios, calling the full
 * `quote()` — path search included — for every combination. That is
 * O(sources^3 x ratios) full path searches: 2,024 of them across eight sources,
 * 17,296 across sixteen, and underneath each one an adapter walks its
 * intermediates or simulates its fee tiers. It could not run at scale, which is
 * why `quote()` used to fall back to single-source routing above eight sources —
 * registering more liquidity made the router pick worse routes.
 *
 * This version separates the two questions:
 *
 *   1. Discovery — one `quote()` per source, at full size. Linear in sources.
 *   2. Collapse — sources sharing a liquidity domain cannot be split against each
 *      other, so only the best source per domain survives. Combinatorics now scale
 *      with distinct liquidity, not with how many adapters point at it.
 *   3. Matrix — price each surviving route across `splitParts` sizes using
 *      `quoteOnPath`, which reuses the discovered path instead of finding it again.
 *   4. Allocate — a dynamic program over that matrix returns the exact best
 *      division of the trade for each segment count. Not a sampled grid: the
 *      optimum over the discretization.
 *   5. Finalize — re-`quote()` each chosen source at its exact size, so the
 *      returned route is that source's own best path for the size it will receive,
 *      and the quoted output is one the route can deliver.
 *
 * Cost is now `sources + candidates x splitParts` external quotes, and only step 1
 * grows with the number of registered sources. Sixteen sources at the shipped
 * settings cost fewer quotes than four did before, and the split found is finer
 * grained and optimal over the grid rather than the best of nine hand-picked
 * ratios.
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
    bool     pathQuote; // implements IAdapterPathQuote, probed once at registration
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

    /// @notice Discovery is one quote per source, so a wide mask is affordable now.
    uint8 public constant MAX_SINGLE_QUOTE_ADAPTERS = 32;
    uint8 public constant MAX_SPLIT_QUOTE_ADAPTERS = 32;

    /// @notice Segments a single route may contain. Must match AchExecutionRouter.
    uint8 public constant MAX_SEGMENTS = 4;

    uint8 public constant MAX_SPLIT_PARTS = 32;
    uint8 public constant MAX_SPLIT_CANDIDATES = 8;

    /* ── Search configuration ───────────────────────────────────────────────
     * Owner-tunable so liquidity conditions can be tracked without redeploying.
     */

    /// @notice Granularity of the split search. The trade is divided into this many
    ///         equal parts and the allocator hands whole parts to sources, so 20
    ///         parts means a source can take any multiple of 5%. Must divide 10000
    ///         exactly, otherwise segment shares would not sum back to the trade.
    uint8 public splitParts = 20;

    /// @notice How many distinct liquidity domains the split search sizes. Discovery
    ///         still ranks every source; this bounds only the expensive matrix step.
    uint8 public splitCandidates = 6;

    /// @notice Output improvement, in bps, required to justify one more segment.
    ///         Each extra segment is another adapter call — roughly 29k gas — so a
    ///         split that wins a rounding error is a loss once gas is paid. The
    ///         allocator finds the best route at every segment count and then takes
    ///         the largest one that clears this bar.
    uint16 public extraSegmentBps = 15;

    /// @notice Fraction of the trade used to re-probe a source that could not quote
    ///         the full size. A pool too thin to fill the whole trade can still be
    ///         the best home for part of it, so it gets a second, smaller look
    ///         rather than being dropped.
    uint16 public probeBps = 5000;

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
    event SearchParamsSet(
        uint8 splitParts,
        uint8 splitCandidates,
        uint16 extraSegmentBps,
        uint16 probeBps
    );
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor(address _feeController) {
        require(_feeController != address(0) && _feeController.code.length > 0, "fee controller");
        feeController = IAchFeeController(_feeController);
        owner = msg.sender;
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

        // Probed once here rather than guessed per quote: an adapter that cannot
        // price a known path still routes, it just costs a full search per size.
        bool pq;
        try IAdapterPathQuote(adapter).supportsPathQuote() returns (bool supported) {
            pq = supported;
        } catch {}

        adapters.push(AdapterInfo(IAdapter(adapter), true, fl, pq));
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

    /**
     * @notice Tune the split search.
     *
     * `parts` must divide 10000 so whole parts convert to exact bps and a route's
     * segments sum back to the trade. `extraSegment_` is the bps of extra output a
     * further segment must win to be worth its gas; setting it to 0 makes the search
     * take any improvement at all, which is rarely right on a chain where the extra
     * adapter call is not free.
     */
    function setSearchParams(
        uint8 parts,
        uint8 candidates,
        uint16 extraSegment_,
        uint16 probe_
    ) external onlyOwner {
        require(parts >= 2 && parts <= MAX_SPLIT_PARTS, "parts");
        require(10000 % uint256(parts) == 0, "parts divisor");
        require(candidates >= 2 && candidates <= MAX_SPLIT_CANDIDATES, "candidates");
        require(extraSegment_ <= 1000, "extra segment");
        require(probe_ > 0 && probe_ < 10000, "probe");
        splitParts = parts;
        splitCandidates = candidates;
        extraSegmentBps = extraSegment_;
        probeBps = probe_;
        emit SearchParamsSet(parts, candidates, extraSegment_, probe_);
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

    function protocolFeeBps() public view returns (uint16) { return feeController.feeBps(); }

    function adapterLiquidityDomain(uint256 idx) external view returns (bytes32) {
        require(idx < adapters.length, "adapter");
        return adapterMetadata[idx].liquidityDomain;
    }

    /**
     * @notice Everything AchExecutionRouter needs about one adapter, in one call.
     *
     * The router used to read `adapterCount()`, `adapterLiquidityDomain(idx)` and
     * `adapters(idx)` separately — three external calls per route segment, on a path
     * that runs for every swap. They all read state that changes only through owner
     * actions, so serving them together is exact rather than approximate, and a
     * three-way split route drops six calls.
     *
     * `count` is returned alongside so the caller can bounds-check without a
     * separate `adapterCount()`; an out-of-range index returns zeroed values and an
     * inactive adapter, which the router rejects.
     */
    function adapterExecutionInfo(uint256 idx)
        external
        view
        returns (IAdapter adapter, bool active, bytes32 liquidityDomain, uint256 count)
    {
        count = adapters.length;
        if (idx >= count) return (IAdapter(address(0)), false, bytes32(0), count);
        AdapterInfo storage info = adapters[idx];
        return (info.adapter, info.active, adapterMetadata[idx].liquidityDomain, count);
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
        return _quote(tokenIn, tokenOut, amountIn, type(uint256).max, MAX_SEGMENTS);
    }

    /* ── Search internals ──────────────────────────────────────────── */

    /// @dev Working set for one search. Grouped into a struct because the search
    ///      carries more live values than the EVM stack has room for.
    struct Search {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 parts;
        uint256 maxSplits;
        uint256 k;          // candidate domains found
        uint256[] idx;      // adapter index per candidate
        bytes[]   path;     // discovered route per candidate
        uint256[] score;    // ranking score per candidate
        uint256[] matrix;   // k x (parts+1) outputs, matrix[c*(parts+1)+p]
    }

    function _quote(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 adapterMask,
        uint8 maxSplits
    ) internal returns (uint256 bestOut, bytes memory routeData) {
        require(amountIn > 0, "zero");
        require(maxSplits >= 1 && maxSplits <= MAX_SEGMENTS, "splits");
        uint256 selected = _selectedAdapterCount(adapterMask);
        require(selected > 0, "no adapters");
        if (maxSplits == 1) require(selected <= MAX_SINGLE_QUOTE_ADAPTERS, "quote mask too wide");
        else require(selected <= MAX_SPLIT_QUOTE_ADAPTERS, "split mask too wide");

        Search memory s;
        s.tokenIn = tokenIn;
        s.tokenOut = tokenOut;
        s.amountIn = amountIn;
        s.parts = splitParts;
        s.maxSplits = maxSplits;

        // 1 + 2. Discover each source route at full size, keeping the best source per
        //        liquidity domain. Splitting across two adapters over the same pools
        //        double-counts depth that is not there, so the domain is the unit of
        //        the split search and the adapter is only how it is reached.
        (bestOut, routeData) = _discover(s, adapterMask);
        if (maxSplits == 1 || s.k < 2) return (bestOut, routeData);

        // 3. Price the strongest domains across the size grid.
        _buildMatrix(s);

        // 4 + 5. Allocate exactly, then re-quote the winners at their real sizes.
        return _allocate(s, bestOut, routeData);
    }

    /**
     * @dev One `quote()` per allowed source, collapsed to one candidate per
     *      liquidity domain, and the best single-source route as a by-product.
     *
     *      A source that cannot fill the whole trade returns nothing here, but it may
     *      still be the right home for a slice of it, so it gets a second look at
     *      `probeBps` of the size before being written off. Its ranking score is that
     *      partial output extrapolated linearly, which overstates a thin pool — but
     *      the score only decides who enters the sizing step, and the sizing step
     *      prices everyone honestly.
     */
    function _discover(Search memory s, uint256 adapterMask)
        internal
        returns (uint256 bestOut, bytes memory routeData)
    {
        uint256 n = adapters.length;
        s.idx = new uint256[](n);
        s.path = new bytes[](n);
        s.score = new uint256[](n);
        bytes32[] memory domains = new bytes32[](n);

        for (uint256 i = 0; i < n; i++) {
            if (!_adapterAllowed(i, adapterMask)) continue;

            (uint256 out, bytes memory data) = _quoteAdapter(i, s.tokenIn, s.tokenOut, s.amountIn);
            if (out > bestOut) {
                bestOut = out;
                routeData = _encodeSingle(uint8(i), data);
            }

            uint256 score = out;
            if (out == 0) {
                if (s.maxSplits == 1) continue;
                uint256 probeIn = s.amountIn * probeBps / 10000;
                (uint256 probeOut, bytes memory probeData) =
                    _quoteAdapter(i, s.tokenIn, s.tokenOut, probeIn);
                if (probeOut == 0) continue;
                data = probeData;
                score = probeOut * 10000 / probeBps;
            }

            bytes32 domain = adapterMetadata[i].liquidityDomain;
            if (domain == bytes32(0)) continue;

            uint256 slot = type(uint256).max;
            for (uint256 c = 0; c < s.k; c++) {
                if (domains[c] == domain) { slot = c; break; }
            }
            if (slot == type(uint256).max) {
                slot = s.k;
                s.k = slot + 1;
                domains[slot] = domain;
            } else if (s.score[slot] >= score) {
                continue;
            }
            s.idx[slot] = i;
            s.path[slot] = data;
            s.score[slot] = score;
        }

        // Every source is discovered and ranked; only the sizing step is capped, so
        // adding sources never costs more than one quote each.
        uint256 cap = splitCandidates;
        if (s.k > cap) {
            _rankCandidates(s);
            s.k = cap;
        }
    }

    /// @dev Selection sort by score, descending. Bounded by MAX_ADAPTERS.
    function _rankCandidates(Search memory s) internal pure {
        for (uint256 a = 0; a + 1 < s.k; a++) {
            uint256 best = a;
            for (uint256 b = a + 1; b < s.k; b++) {
                if (s.score[b] > s.score[best]) best = b;
            }
            if (best == a) continue;
            (s.score[a], s.score[best]) = (s.score[best], s.score[a]);
            (s.idx[a], s.idx[best]) = (s.idx[best], s.idx[a]);
            (s.path[a], s.path[best]) = (s.path[best], s.path[a]);
        }
    }

    /**
     * @dev Output of every candidate at every size on the grid.
     *
     *      This is the step the old search could not afford, because it re-derived
     *      each source path for every ratio it tried. Pricing a path the adapter
     *      already found is a single pool read or simulation, so the grid can be both
     *      finer and cheaper than the nine hand-picked ratios it replaces.
     */
    function _buildMatrix(Search memory s) internal {
        uint256 stride = s.parts + 1;
        s.matrix = new uint256[](s.k * stride);
        for (uint256 c = 0; c < s.k; c++) {
            uint256 base = c * stride;
            for (uint256 p = 1; p <= s.parts; p++) {
                uint256 amt = p == s.parts ? s.amountIn : s.amountIn * p / s.parts;
                s.matrix[base + p] = _priceOnPath(s.idx[c], s.path[c], s.tokenIn, s.tokenOut, amt);
            }
        }
    }

    /**
     * @dev Exact best division of the trade, for every segment count up to the cap.
     *
     *      A knapsack over parts: `dp[c][p][g]` is the most output obtainable from the
     *      first `c` candidates using `p` parts of the trade in `g` segments. Because
     *      it considers every allocation rather than a list of ratios, the answer is
     *      the optimum over the grid — nothing is assumed about the shape of the
     *      output curve, so it stays correct for concentrated liquidity where output
     *      is not a smooth function of size.
     *
     *      Extra segments are then bought only if they pay for themselves: the search
     *      steps up from one segment and takes another only when it wins at least
     *      `extraSegmentBps` more output, since each one costs another adapter call.
     */
    function _allocate(Search memory s, uint256 bestOut, bytes memory routeData)
        internal
        returns (uint256, bytes memory)
    {
        uint256 parts = s.parts;
        uint256 maxSeg = s.maxSplits;
        uint256 pStride = maxSeg + 1;
        uint256 cStride = (parts + 1) * pStride;
        uint256[] memory dp = new uint256[]((s.k + 1) * cStride);
        uint256[] memory pick = new uint256[]((s.k + 1) * cStride);

        // dp is zero-initialised, and a state is reachable when it holds output or is
        // the empty state — no allocation can produce zero output, because a candidate
        // that prices to nothing is never handed any parts.
        for (uint256 c = 0; c < s.k; c++) {
            uint256 mBase = c * (parts + 1);
            uint256 from = c * cStride;
            uint256 to = from + cStride;
            // Candidates 0..c-1 have been considered, so at most c segments are in
            // play; states above that are unreachable and not worth walking.
            uint256 segLimit = c < maxSeg ? c : maxSeg;
            for (uint256 p = 0; p <= parts; p++) {
                for (uint256 g = 0; g <= segLimit; g++) {
                    uint256 cur = dp[from + p * pStride + g];
                    if (cur == 0 && (p != 0 || g != 0)) continue;

                    uint256 skip = to + p * pStride + g;
                    if (cur > dp[skip]) { dp[skip] = cur; pick[skip] = 0; }

                    if (g == maxSeg) continue;
                    for (uint256 q = 1; p + q <= parts; q++) {
                        uint256 gain = s.matrix[mBase + q];
                        if (gain == 0) continue;
                        uint256 dest = to + (p + q) * pStride + g + 1;
                        uint256 total = cur + gain;
                        if (total > dp[dest]) { dp[dest] = total; pick[dest] = q; }
                    }
                }
            }
        }

        // Buy an extra segment only when it earns more than it costs to run.
        uint256 finalBase = s.k * cStride + parts * pStride;
        uint256 chosen;
        uint256 chosenOut;
        for (uint256 g = 1; g <= maxSeg; g++) {
            uint256 candidate = dp[finalBase + g];
            if (candidate == 0) continue;
            if (chosen == 0) { chosen = g; chosenOut = candidate; continue; }
            // Strictly better, and better by enough. The strictness matters when the
            // threshold is 0: without it, a segment count that merely ties would be
            // taken, paying for an adapter call that wins nothing.
            uint256 required = chosenOut + (chosenOut * extraSegmentBps * (g - chosen)) / 10000;
            if (candidate > chosenOut && candidate >= required) { chosen = g; chosenOut = candidate; }
        }
        if (chosen < 2 || chosenOut <= bestOut) return (bestOut, routeData);

        // Walk the choices back into an allocation.
        uint256[] memory segIdx = new uint256[](chosen);
        uint256[] memory segParts = new uint256[](chosen);
        uint256 found;
        {
            uint256 p = parts;
            uint256 g = chosen;
            for (uint256 c = s.k; c > 0 && g > 0; c--) {
                uint256 q = pick[c * cStride + p * pStride + g];
                if (q == 0) continue;
                segIdx[found] = s.idx[c - 1];
                segParts[found] = q;
                found++;
                p -= q;
                g--;
            }
        }
        // The walk must recover exactly the segments the DP counted. If it ever did
        // not, the unfilled tail would still be encoded: a zero share on a middle
        // segment, or — worse, because it inherits the leftover share — adapter index
        // zero repeated on the last one, which the execution router rejects as a
        // duplicate. That is a quote whose route cannot be swapped, so anything other
        // than an exact walk falls back to the single-source route instead.
        if (found != chosen) return (bestOut, routeData);

        return _finalize(s, segIdx, segParts, found, bestOut, routeData);
    }

    /**
     * @dev Re-quote each chosen source at the exact size it will receive.
     *
     *      The matrix prices the path found at full size, which is the right basis for
     *      choosing an allocation but not necessarily a source best path for a smaller
     *      slice — a V3 source in particular may prefer a different fee tier once the
     *      size drops. Asking each winner again at its real size costs one quote per
     *      segment and makes the returned figure one the route can actually deliver,
     *      rather than an estimate execution then has to live up to.
     *
     *      Sizes are computed the way AchExecutionRouter computes them, last segment
     *      taking the remainder, so the amount quoted is the amount swapped.
     */
    function _finalize(
        Search memory s,
        uint256[] memory segIdx,
        uint256[] memory segParts,
        uint256 count,
        uint256 bestOut,
        bytes memory routeData
    ) internal returns (uint256, bytes memory) {
        // `count` is passed rather than read off segIdx.length so the number of
        // segments encoded is always the number actually reconstructed.
        RouteSegment[] memory segs = new RouteSegment[](count);
        uint256 remaining = s.amountIn;
        uint256 shareSum;
        uint256 total;

        for (uint256 i = 0; i < count; i++) {
            uint256 share = i == count - 1
                ? 10000 - shareSum
                : segParts[i] * 10000 / s.parts;
            shareSum += share;
            uint256 amt = i == count - 1 ? remaining : s.amountIn * share / 10000;
            remaining -= amt;

            (uint256 out, bytes memory data) = _quoteAdapter(segIdx[i], s.tokenIn, s.tokenOut, amt);
            if (out == 0) return (bestOut, routeData);
            total += out;
            segs[i] = RouteSegment(uint8(segIdx[i]), uint16(share), data);
        }

        if (total <= bestOut) return (bestOut, routeData);
        return (total, abi.encode(segs));
    }

    /* ── Internal: adapter access ───────────────────────────────────── */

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

    /// @dev Price a known route at a new size, falling back to a full search for
    ///      adapters that cannot do it. The fallback is correct, only costlier.
    function _priceOnPath(
        uint256 idx,
        bytes memory path,
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) internal returns (uint256) {
        if (amountIn == 0) return 0;
        if (adapters[idx].pathQuote && path.length > 0) {
            try IAdapterPathQuote(address(adapters[idx].adapter))
                .quoteOnPath(tokenIn, tokenOut, amountIn, path)
                returns (uint256 o) { return o; }
            catch { return 0; }
        }
        (uint256 out,) = _quoteAdapter(idx, tokenIn, tokenOut, amountIn);
        return out;
    }

    function _adapterAllowed(uint256 idx, uint256 adapterMask) internal view returns (bool) {
        return adapters[idx].active && ((adapterMask & (uint256(1) << idx)) != 0);
    }

    function _selectedAdapterCount(uint256 adapterMask) internal view returns (uint256 count) {
        for (uint256 i = 0; i < adapters.length; i++) {
            if (_adapterAllowed(i, adapterMask)) count++;
        }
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

    function _encodeSingle(uint8 idx, bytes memory data) internal pure returns (bytes memory) {
        RouteSegment[] memory segs = new RouteSegment[](1);
        segs[0] = RouteSegment(idx, 10000, data);
        return abi.encode(segs);
    }
}
