// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./interfaces/IShared.sol";
import "./libraries/SafeTransferLib.sol";

/**
 * @title  AchV3Adapter
 * @notice Thin wrapper around a Uniswap-V3-style router + quoter.
 *         Supports direct best-fee, fee-spread across two tiers, and multi-hop
 *         routes through curated intermediates (two pools by default, three when
 *         `maxHops` is raised).
 *         The wrapped-native token must use a 1:1 integer denomination with
 *         raw native currency; non-1:1 wrappers need a dedicated quote adapter.
 *
 *         routeData encoding:
 *           Direct single-fee  → abi.encode(address[] path, uint24[] fees, FeeSlice[] slices)
 *           Fee spread         → same, but slices.length > 1
 *           Multi-hop          → same, fees.length == path.length - 1, slices empty
 */

struct FeeSlice { uint24 fee; uint16 bps; }

contract AchV3Adapter is IAdapter, IAdapterPathQuote {
    using SafeTransferLib for address;

    address public immutable router;
    address public immutable factory;
    address public immutable quoter;
    address public immutable wusdc;

    address[] public intermediates;
    mapping(address => bool) public isIntermediate;
    address   public owner;
    address   public pendingOwner;
    address   public executor;

    uint24[] public feeTiers;
    uint16[] public feeSplitBps;
    uint256    private constant WORTH_IT = 10; // bps improvement required for spread to win
    uint8 public constant MAX_INTERMEDIATES = 8;
    uint8 public constant MAX_FEE_TIERS = 8;
    uint8 public constant MAX_FEE_SPLITS = 16;
    uint8 public constant MAX_HOPS_LIMIT = 3;
    // A single empty/pathological pool can make V3's tick scan consume all gas.
    // Bound each simulation so discovery can continue through the other pools.
    uint256 public constant SINGLE_QUOTE_GAS = 500_000;
    uint256 public constant PATH_QUOTE_GAS = 1_500_000;

    /// @notice Longest route this adapter will search, counted in pools.
    ///
    ///         Defaults to 2 — the behaviour this adapter has always had. A V3 quote
    ///         is a simulated swap rather than a reserve read, so a three-pool search
    ///         is genuinely expensive: it prices every ordered pair of intermediates
    ///         instead of every single one. The connectivity gate below throws out
    ///         pairs with no pool before any simulation, which keeps the cost near
    ///         zero on a sparse market, but on a dense one it is real. Raise it with
    ///         `setMaxHops` when the pairs being traded actually need three pools.
    uint8 public maxHops = 2;

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }
    modifier onlyExecutor() { require(msg.sender == executor, "not executor"); _; }

    event ExecutorSet(address indexed executor);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor(address _router, address _factory, address _quoter, address _wusdc) {
        require(_router != address(0) && _factory != address(0) &&
                _quoter != address(0) && _wusdc   != address(0), "zero");
        router  = _router;
        factory = _factory;
        quoter  = _quoter;
        wusdc   = _wusdc;
        owner   = msg.sender;
        feeTiers.push(100);
        feeTiers.push(500);
        feeTiers.push(3000);
        feeTiers.push(10000);
        feeTiers.push(100000);
        feeSplitBps.push(2000);
        feeSplitBps.push(3000);
        feeSplitBps.push(5000);
        feeSplitBps.push(7000);
        feeSplitBps.push(8000);
    }

    function feeless() external pure override returns (bool) { return false; }

    /// @inheritdoc IAdapter
    function protocolId() external pure override returns (uint8) { return 2; }

    /// @notice 1 = legacy deadline-bearing V3 router, 2 = SwapRouter02.
    function routerModel() external pure virtual returns (uint8) { return 1; }

    function supportsFeeOnTransferInput() external pure returns (bool) { return false; }

    /// @notice Native gas token is represented by this adapter's own wrapper.
    function nativeConfig() external view virtual returns (uint8 mode, address asset) {
        return (1, wusdc);
    }

    /* ── Admin ─────────────────────────────────────────────────────── */

    /// @notice Bind this adapter to its execution router. Set once to prevent
    ///         arbitrary callers from sweeping any token dust sent here.
    function setExecutor(address _executor) external onlyOwner {
        require(executor == address(0) && _executor != address(0), "executor set");
        executor = _executor;
        emit ExecutorSet(_executor);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero");
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner, "not pending owner");
        emit OwnershipTransferred(owner, pendingOwner);
        owner = pendingOwner;
        pendingOwner = address(0);
    }

    function addIntermediate(address token) external onlyOwner {
        require(token != address(0), "zero");
        require(!isIntermediate[token], "exists");
        require(intermediates.length < MAX_INTERMEDIATES, "too many intermediates");
        isIntermediate[token] = true;
        intermediates.push(token);
    }

    function removeIntermediate(uint256 idx) external onlyOwner {
        uint256 n = intermediates.length;
        require(idx < n, "oob");
        isIntermediate[intermediates[idx]] = false;
        intermediates[idx] = intermediates[n - 1];
        intermediates.pop();
    }

    function setFeeTiers(uint24[] calldata tiers) external onlyOwner {
        require(tiers.length > 0 && tiers.length <= MAX_FEE_TIERS, "tiers");
        delete feeTiers;
        for (uint256 i = 0; i < tiers.length; i++) {
            require(tiers[i] > 0, "fee");
            for (uint256 j = 0; j < i; j++) require(tiers[j] != tiers[i], "duplicate fee");
            feeTiers.push(tiers[i]);
        }
    }

    function setFeeSplitBps(uint16[] calldata splits) external onlyOwner {
        require(splits.length > 0 && splits.length <= MAX_FEE_SPLITS, "splits");
        delete feeSplitBps;
        for (uint256 i = 0; i < splits.length; i++) {
            require(splits[i] > 0 && splits[i] < 10000, "split");
            for (uint256 j = 0; j < i; j++) require(splits[j] != splits[i], "duplicate split");
            feeSplitBps.push(splits[i]);
        }
    }

    function setMaxHops(uint8 _maxHops) external onlyOwner {
        require(_maxHops >= 1 && _maxHops <= MAX_HOPS_LIMIT, "hops");
        maxHops = _maxHops;
    }

    function feeTierCount() external view returns (uint256) { return feeTiers.length; }
    function feeSplitCount() external view returns (uint256) { return feeSplitBps.length; }
    function intermediateCount() external view returns (uint256) { return intermediates.length; }

    /* ── IAdapter: quote ───────────────────────────────────────────── */

    function quote(address tokenIn, address tokenOut, uint256 amountIn)
        external virtual override returns (uint256 bestOut, bytes memory routeData)
    {
        address _in  = tokenIn  == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        if (_in == _out) return (0, "");

        (bestOut, routeData) = _bestDirectRoute(_in, _out, amountIn);
        (uint256 hopOut, bytes memory hopData) = _bestHopRoute(_in, _out, amountIn);
        if (hopOut > bestOut) {
            bestOut = hopOut;
            routeData = hopData;
        }
    }

    /// @inheritdoc IAdapterPathQuote
    function supportsPathQuote() external pure virtual override returns (bool) { return true; }

    /**
     * @notice Price an already-discovered route at a different size.
     *
     * Every quote from this adapter is a simulated swap, so re-deriving the route
     * for each size the split search asks about is the single most expensive thing
     * it can do. This prices exactly the route it is handed: one simulation for a
     * direct or multi-pool path, or one per slice for a fee spread, sized the same
     * way `execute` sizes them so the answer matches what the route would deliver.
     */
    function quoteOnPath(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData
    ) external virtual override returns (uint256) {
        if (amountIn == 0) return 0;
        address _in = tokenIn == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        if (_in == _out) return 0;
        return _priceRoute(_in, _out, amountIn, routeData);
    }

    function _priceRoute(address _in, address _out, uint256 amountIn, bytes memory routeData)
        internal returns (uint256)
    {
        (address[] memory path, uint24[] memory fees, FeeSlice[] memory slices) =
            abi.decode(routeData, (address[], uint24[], FeeSlice[]));
        if (path.length < 2 || path[0] != _in || path[path.length - 1] != _out) return 0;

        if (slices.length > 1) {
            if (path.length != 2) return 0;
            uint256 remaining = amountIn;
            uint256 total;
            for (uint256 i = 0; i < slices.length; i++) {
                uint256 sliceIn = i == slices.length - 1
                    ? remaining
                    : amountIn * slices[i].bps / 10000;
                remaining -= sliceIn;
                uint256 o = _quoteExactInputSingle(path[0], path[1], slices[i].fee, sliceIn);
                if (o == 0) return 0;
                total += o;
            }
            return total;
        }

        if (fees.length != path.length - 1) return 0;
        return _quoteExactInput(_pack(path, fees), amountIn);
    }

    function _bestDirectRoute(address _in, address _out, uint256 amountIn)
        internal returns (uint256 bestOut, bytes memory routeData)
    {
        (uint256 oSingle, uint24 bestFee) = _bestFee(_in, _out, amountIn);
        (uint256 oSpread, FeeSlice[] memory slices) = _spreadQ(_in, _out, amountIn, oSingle);

        if (oSpread > oSingle) return (oSpread, _encodeSpread(_in, _out, slices));
        if (oSingle > 0) return (oSingle, _encodeSingle(_in, _out, bestFee));
    }

    /// @dev Everything the hop search derives once and both passes reuse. Grouped
    ///      into a struct because the three-pool pass otherwise carries more live
    ///      values than the EVM stack has room for.
    struct HopSearch {
        address tin;
        address tout;
        uint256 amountIn;
        address[] hops;
        bool[] linkIn;
        bool[] linkOut;
        uint256[] outA;  // output of leg one into hops[i]
        uint24[] feeA;   // fee tier chosen for leg one
    }

    /**
     * @dev Best route through one or two intermediates.
     *
     *      Every quote here is a simulated swap, so the search spends its budget on
     *      connectivity before it spends it on simulation: an intermediate with no
     *      pool on one side is dropped after a handful of `getPool` reads, where the
     *      previous version would first simulate the whole leg into it and only then
     *      discover the other side was dead.
     *
     *      Fees are chosen leg by leg on the amount that leg actually receives — the
     *      first leg on `amountIn`, the second on what the first returns — and then
     *      the assembled path is priced end to end, so the figure returned is the
     *      real one rather than a sum of independently optimistic legs.
     */
    function _bestHopRoute(address _in, address _out, uint256 amountIn)
        internal returns (uint256 bestOut, bytes memory routeData)
    {
        if (maxHops < 2) return (bestOut, routeData);

        HopSearch memory c;
        c.tin = _in;
        c.tout = _out;
        c.amountIn = amountIn;
        c.hops = _buildHops(_in, _out);
        uint256 h = c.hops.length;
        if (h == 0) return (bestOut, routeData);

        c.linkIn = new bool[](h);
        c.linkOut = new bool[](h);
        c.outA = new uint256[](h);
        c.feeA = new uint24[](h);

        bool threeHop = maxHops >= 3;
        for (uint256 i = 0; i < h; i++) {
            c.linkIn[i] = _poolExists(_in, c.hops[i]);
            c.linkOut[i] = _poolExists(c.hops[i], _out);
        }

        // Leg one is shared by every route through a given intermediate, so it is
        // priced once here rather than once per candidate route.
        for (uint256 i = 0; i < h; i++) {
            if (!c.linkIn[i]) continue;
            if (!c.linkOut[i] && !threeHop) continue;
            (c.outA[i], c.feeA[i]) = _bestFee(_in, c.hops[i], amountIn);
        }

        (bestOut, routeData) = _twoHopSearch(c, bestOut, routeData);
        if (threeHop) (bestOut, routeData) = _threeHopSearch(c, bestOut, routeData);
    }

    function _twoHopSearch(HopSearch memory c, uint256 bestOut, bytes memory routeData)
        internal returns (uint256, bytes memory)
    {
        for (uint256 i = 0; i < c.hops.length; i++) {
            if (!c.linkIn[i] || !c.linkOut[i] || c.feeA[i] == 0) continue;
            for (uint256 j = 0; j < feeTiers.length; j++) {
                uint24 fB = feeTiers[j];
                if (IV3Factory(factory).getPool(c.hops[i], c.tout, fB) == address(0)) continue;
                (bestOut, routeData) = _priceHopPath(
                    _arr3(c.tin, c.hops[i], c.tout),
                    _fees2(c.feeA[i], fB),
                    c.amountIn,
                    bestOut,
                    routeData
                );
            }
        }
        return (bestOut, routeData);
    }

    function _threeHopSearch(HopSearch memory c, uint256 bestOut, bytes memory routeData)
        internal returns (uint256, bytes memory)
    {
        uint256 h = c.hops.length;
        for (uint256 i = 0; i < h; i++) {
            if (!c.linkIn[i] || c.feeA[i] == 0 || c.outA[i] == 0) continue;
            for (uint256 j = 0; j < h; j++) {
                if (i == j || !c.linkOut[j] || !_poolExists(c.hops[i], c.hops[j])) continue;
                // Leg two is priced on what leg one actually returns, so the middle
                // fee tier is chosen against the right amount rather than the size of
                // the original trade in a different token.
                (uint256 midOut, uint24 fB) = _bestFee(c.hops[i], c.hops[j], c.outA[i]);
                if (fB == 0 || midOut == 0) continue;
                (bestOut, routeData) = _threeHopTiers(
                    c, _arr4(c.tin, c.hops[i], c.hops[j], c.tout), c.feeA[i], fB, bestOut, routeData
                );
            }
        }
        return (bestOut, routeData);
    }

    function _threeHopTiers(
        HopSearch memory c,
        address[] memory path,
        uint24 fA,
        uint24 fB,
        uint256 bestOut,
        bytes memory routeData
    ) internal returns (uint256, bytes memory) {
        for (uint256 t = 0; t < feeTiers.length; t++) {
            uint24 fC = feeTiers[t];
            if (IV3Factory(factory).getPool(path[2], path[3], fC) == address(0)) continue;
            (bestOut, routeData) =
                _priceHopPath(path, _fees3(fA, fB, fC), c.amountIn, bestOut, routeData);
        }
        return (bestOut, routeData);
    }

    function _priceHopPath(
        address[] memory path,
        uint24[] memory fees,
        uint256 amountIn,
        uint256 bestOut,
        bytes memory routeData
    ) internal returns (uint256, bytes memory) {
        uint256 o = _quoteExactInput(_pack(path, fees), amountIn);
        if (o > bestOut) return (o, abi.encode(path, fees, new FeeSlice[](0)));
        return (bestOut, routeData);
    }

    /// @dev Whether any configured fee tier has a pool for this pair. Cheap enough
    ///      to run before deciding whether a simulation is worth paying for.
    function _poolExists(address a, address b) internal view returns (bool) {
        for (uint256 i = 0; i < feeTiers.length; i++) {
            if (IV3Factory(factory).getPool(a, b, feeTiers[i]) != address(0)) return true;
        }
        return false;
    }

    /* ── IAdapter: execute ─────────────────────────────────────────── */

    function execute(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData,
        address recipient
    ) external payable virtual override onlyExecutor returns (uint256 out) {
        bool nativeIn = tokenIn == address(0);
        bool nativeOut = tokenOut == address(0);
        if (nativeIn) require(msg.value == amountIn, "value");
        else require(msg.value == 0, "value");
        (address[] memory path, uint24[] memory fees, FeeSlice[] memory slices)
            = abi.decode(routeData, (address[], uint24[], FeeSlice[]));

        address _in = nativeIn ? wusdc : tokenIn;
        address _out = nativeOut ? wusdc : tokenOut;
        require(
            path.length >= 2 && path.length <= uint256(MAX_HOPS_LIMIT) + 1,
            "path"
        );
        require(path[0] == _in && path[path.length - 1] == _out, "tokens");

        uint256 sellAmount;
        if (nativeIn) {
            uint256 beforeWrapped = IERC20(_in).balanceOf(address(this));
            IWUSDC(_in).deposit{value: amountIn}();
            sellAmount = IERC20(_in).balanceOf(address(this)) - beforeWrapped;
        } else {
            sellAmount = IERC20(_in).balanceOf(address(this));
            if (sellAmount > amountIn) sellAmount = amountIn;
        }
        require(sellAmount > 0, "zero received");

        address dexRecipient = nativeOut ? address(this) : recipient;
        uint256 beforeOut = IERC20(_out).balanceOf(dexRecipient);

        // Fee spread: multiple exactInputSingle on same pair
        if (slices.length > 1) {
            require(path.length == 2, "spread path");
            // One allowance covers every slice. The loop used to approve and reset per
            // slice — up to sixteen approve/reset pairs in a single swap — for the same
            // spender and the same token.
            _in.ensureAllowance(router, sellAmount);
            uint256 rem = sellAmount;
            for (uint256 i = 0; i < slices.length; i++) {
                uint256 sIn = (i == slices.length - 1) ? rem : sellAmount * slices[i].bps / 10000;
                rem -= sIn;
                _routerExactInputSingle(
                    path[0], path[path.length - 1], slices[i].fee, dexRecipient, sIn
                );
            }
        } else {
            _in.ensureAllowance(router, sellAmount);

            if (path.length == 2) {
                require(fees.length == 1, "fees");
                _routerExactInputSingle(path[0], path[1], fees[0], dexRecipient, sellAmount);
            } else {
                require(fees.length == path.length - 1, "fees");
                _routerExactInput(_pack(path, fees), dexRecipient, sellAmount);
            }
        }

        uint256 receivedOut = IERC20(_out).balanceOf(dexRecipient) - beforeOut;
        if (!nativeOut) return receivedOut;

        uint256 beforeNative = address(this).balance;
        IWUSDC(_out).withdraw(receivedOut);
        out = address(this).balance - beforeNative;
        (bool sent,) = recipient.call{value: out}("");
        require(sent, "native out");
    }

    function _routerExactInputSingle(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        address recipient,
        uint256 amountIn
    ) internal virtual returns (uint256 amountOut) {
        amountOut = IV3Router(router).exactInputSingle(IV3Router.ExactInputSingleParams(
            tokenIn, tokenOut, fee, recipient, block.timestamp, amountIn, 0, 0
        ));
    }

    function _routerExactInput(bytes memory path, address recipient, uint256 amountIn)
        internal virtual returns (uint256 amountOut)
    {
        amountOut = IV3Router(router).exactInput(IV3Router.ExactInputParams(
            path, recipient, block.timestamp, amountIn, 0
        ));
    }

    /* ── Internal quoting helpers ──────────────────────────────────── */

    function _bestFee(address tin, address tout, uint256 ain)
        internal returns (uint256 bestO, uint24 bestF)
    {
        for (uint256 i = 0; i < feeTiers.length; i++) {
            uint24 fee = feeTiers[i];
            if (IV3Factory(factory).getPool(tin, tout, fee) == address(0)) continue;
            uint256 o = _quoteExactInputSingle(tin, tout, fee, ain);
            if (o > bestO) { bestO = o; bestF = fee; }
        }
    }

    function _spreadQ(address tin, address tout, uint256 ain, uint256 singleOut)
        internal returns (uint256 bestO, FeeSlice[] memory bestSlices)
    {
        uint256 threshold = singleOut + (singleOut * WORTH_IT / 10000);
        for (uint256 i = 0; i < feeTiers.length; i++) {
            uint24 fA = feeTiers[i];
            if (IV3Factory(factory).getPool(tin, tout, fA) == address(0)) continue;
            for (uint256 j = i + 1; j < feeTiers.length; j++) {
                uint24 fB = feeTiers[j];
                if (IV3Factory(factory).getPool(tin, tout, fB) == address(0)) continue;
                for (uint256 k = 0; k < feeSplitBps.length; k++) {
                    uint16 bA = feeSplitBps[k];
                    uint256 inA = ain * bA / 10000;
                    uint256 oA; uint256 oB;
                    oA = _quoteExactInputSingle(tin, tout, fA, inA);
                    if (oA == 0) continue;
                    oB = _quoteExactInputSingle(tin, tout, fB, ain - inA);
                    if (oB == 0) continue;
                    uint256 c = oA + oB;
                    if (c > bestO && c >= threshold) {
                        bestO = c;
                        bestSlices = new FeeSlice[](2);
                        bestSlices[0] = FeeSlice(fA, bA);
                        bestSlices[1] = FeeSlice(fB, uint16(10000 - bA));
                    }
                }
            }
        }
    }

    /// @dev QuoterV2 is the default. Deployments with the original Quoter
    ///      override these two helpers without duplicating route search logic.
    function _quoteExactInputSingle(address tin, address tout, uint24 fee, uint256 amountIn)
        internal virtual returns (uint256 amountOut)
    {
        try IQuoterV2(quoter).quoteExactInputSingle{gas: SINGLE_QUOTE_GAS}(
            IQuoterV2.QuoteExactInputSingleParams(tin, tout, amountIn, fee, 0)
        ) returns (uint256 o, uint160, uint32, uint256) { return o; }
        catch { return 0; }
    }

    function _quoteExactInput(bytes memory path, uint256 amountIn)
        internal virtual returns (uint256 amountOut)
    {
        try IQuoterV2(quoter).quoteExactInput{gas: PATH_QUOTE_GAS}(path, amountIn)
            returns (uint256 o, uint160[] memory, uint32[] memory, uint256) { return o; }
        catch { return 0; }
    }

    /* ── Internal encode helpers ───────────────────────────────────── */

    function _encodeSingle(address a, address b, uint24 fee) internal pure returns (bytes memory) {
        return abi.encode(_arr2(a, b), _fees1(fee), new FeeSlice[](0));
    }

    function _encodeSpread(address a, address b, FeeSlice[] memory slices) internal pure returns (bytes memory) {
        return abi.encode(_arr2(a, b), new uint24[](0), slices);
    }

    function _buildHops(address _in, address _out) internal view returns (address[] memory) {
        uint256 n = intermediates.length;
        address[] memory buf = new address[](1 + n);
        uint256 cnt;
        if (wusdc != _in && wusdc != _out) buf[cnt++] = wusdc;
        for (uint256 i = 0; i < n; i++) {
            address t = intermediates[i];
            if (t != _in && t != _out && t != wusdc) buf[cnt++] = t;
        }
        address[] memory hops = new address[](cnt);
        for (uint256 i = 0; i < cnt; i++) hops[i] = buf[i];
        return hops;
    }

    function _pack(address[] memory tokens, uint24[] memory fees) internal pure returns (bytes memory p) {
        p = abi.encodePacked(tokens[0]);
        for (uint256 i = 0; i < fees.length; i++)
            p = abi.encodePacked(p, fees[i], tokens[i + 1]);
    }

    function _arr2(address a, address b) internal pure returns (address[] memory p)
        { p = new address[](2); p[0] = a; p[1] = b; }

    function _arr3(address a, address b, address c) internal pure returns (address[] memory p)
        { p = new address[](3); p[0] = a; p[1] = b; p[2] = c; }

    function _fees1(uint24 f) internal pure returns (uint24[] memory a)
        { a = new uint24[](1); a[0] = f; }

    function _fees2(uint24 a, uint24 b) internal pure returns (uint24[] memory arr)
        { arr = new uint24[](2); arr[0] = a; arr[1] = b; }

    function _fees3(uint24 a, uint24 b, uint24 c) internal pure returns (uint24[] memory arr)
        { arr = new uint24[](3); arr[0] = a; arr[1] = b; arr[2] = c; }

    function _arr4(address a, address b, address c, address d) internal pure returns (address[] memory p)
        { p = new address[](4); p[0] = a; p[1] = b; p[2] = c; p[3] = d; }

    receive() external payable {}
}
