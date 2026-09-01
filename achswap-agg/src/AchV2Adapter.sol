// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./interfaces/IShared.sol";
import "./libraries/SafeTransferLib.sol";

/**
 * @title  AchV2Adapter
 * @notice Thin wrapper around a Uniswap-V2-style router.
 *         Supports direct and bounded multi-hop routes through curated intermediates.
 *         routeData = abi.encode(address[] path)
 *         The configured wrapped-native token must mint and redeem 1:1 in the
 *         same integer units as raw native currency. Execution measures actual
 *         deltas, but generic wrappers expose no universal quote conversion API.
 */
contract AchV2Adapter is IAdapter, IAdapterPathQuote {
    using SafeTransferLib for address;

    address public immutable router;
    address public immutable factory;
    address public immutable wusdc;

    // Intermediate hop tokens for two-hop routing
    address[] public intermediates;
    mapping(address => bool) public isIntermediate;
    address    public owner;
    address    public pendingOwner;
    address    public executor;
    uint8      public maxHops = 4;

    uint8 public constant MAX_HOPS_LIMIT = 4;
    uint8 public constant MAX_INTERMEDIATES = 6;

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }
    modifier onlyExecutor() { require(msg.sender == executor, "not executor"); _; }

    event ExecutorSet(address indexed executor);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor(address _router, address _factory, address _wusdc) {
        require(_router != address(0) && _factory != address(0) && _wusdc != address(0), "zero");
        router   = _router;
        factory  = _factory;
        wusdc    = _wusdc;
        owner    = msg.sender;
    }

    function feeless() external pure override returns (bool) { return false; }

    /// @inheritdoc IAdapter
    function protocolId() external pure override returns (uint8) { return 1; }

    /// @notice 1 = fee-on-transfer supporting router, 2 = standard V2 router.
    function routerModel() external pure virtual returns (uint8) { return 1; }

    function supportsFeeOnTransferInput() external pure virtual returns (bool) { return true; }

    /// @notice Native gas token is represented by this adapter's own wrapper.
    ///         Different adapter deployments may therefore use different WUSDCs.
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

    function setMaxHops(uint8 _maxHops) external onlyOwner {
        require(_maxHops >= 1 && _maxHops <= MAX_HOPS_LIMIT, "hops");
        maxHops = _maxHops;
    }

    function intermediateCount() external view returns (uint256) { return intermediates.length; }

    /* ── IAdapter: quote ───────────────────────────────────────────── */

    function quote(address tokenIn, address tokenOut, uint256 amountIn)
        external view virtual override returns (uint256 bestOut, bytes memory routeData)
    {
        address _in  = tokenIn  == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        if (_in == _out) return (0, "");

        (bestOut, routeData) = _bestPath(_in, _out, amountIn);
    }

    /// @inheritdoc IAdapterPathQuote
    function supportsPathQuote() external pure virtual override returns (bool) { return true; }

    /**
     * @notice Price an already-discovered path at a different size.
     *
     * The quote engine sizes a split by asking each source what it would return for
     * a range of amounts. Re-running the whole path search for every one of those
     * would repeat work whose answer does not change, so this prices the path it is
     * handed and nothing else — one `getAmountsOut` instead of a walk over every
     * intermediate. The path is still checked to start and end where the caller
     * says, so a stale or forged route cannot quote as something it is not.
     */
    function quoteOnPath(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData
    ) external view virtual override returns (uint256) {
        if (amountIn == 0) return 0;
        address _in = tokenIn == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        address[] memory path = abi.decode(routeData, (address[]));
        if (path.length < 2 || path.length > uint256(MAX_HOPS_LIMIT) + 1) return 0;
        if (path[0] != _in || path[path.length - 1] != _out) return 0;
        return _quotePath(path, amountIn);
    }

    /**
     * @dev Best path from `_in` to `_out`, searched over the curated intermediates.
     *
     *      The enumeration is the same one as before — direct, then two, three and
     *      four hops — but it is now driven off a connectivity map built once per
     *      quote instead of re-deriving which pairs exist for every candidate path.
     *      With the maximum six intermediates, a four-hop search used to walk 120
     *      paths and ask the factory for a pair on each; the map costs at most 36
     *      `getPair` reads in total and then only paths whose every leg is known to
     *      exist reach the pricing call. Same routes considered, far fewer reads —
     *      and the reads it does make are the cheap kind, not `getAmountsOut`.
     */
    function _bestPath(address _in, address _out, uint256 amountIn)
        internal view returns (uint256 bestOut, bytes memory routeData)
    {
        address[] memory hops = _buildHops(_in, _out);
        uint256 h = hops.length;
        uint8 hopLimit = maxHops;

        bool[] memory linkIn = new bool[](h);
        bool[] memory linkOut = new bool[](h);
        bool[] memory link = new bool[](h * h); // hop-to-hop, filled symmetrically
        for (uint256 i = 0; i < h; i++) {
            linkIn[i] = _pairExists(_in, hops[i]);
            linkOut[i] = _pairExists(hops[i], _out);
        }
        if (hopLimit >= 3) {
            for (uint256 i = 0; i < h; i++) {
                for (uint256 j = i + 1; j < h; j++) {
                    bool exists = _pairExists(hops[i], hops[j]);
                    link[i * h + j] = exists;
                    link[j * h + i] = exists;
                }
            }
        }

        if (_pairExists(_in, _out)) {
            (bestOut, routeData) = _price(_arr2(_in, _out), amountIn, bestOut, routeData);
        }

        if (hopLimit >= 2) {
            for (uint256 i = 0; i < h; i++) {
                if (!linkIn[i] || !linkOut[i]) continue;
                (bestOut, routeData) = _price(_arr3(_in, hops[i], _out), amountIn, bestOut, routeData);
            }
        }

        if (hopLimit >= 3) {
            for (uint256 i = 0; i < h; i++) {
                if (!linkIn[i]) continue;
                for (uint256 j = 0; j < h; j++) {
                    if (i == j || !linkOut[j] || !link[i * h + j]) continue;
                    (bestOut, routeData) =
                        _price(_arr4(_in, hops[i], hops[j], _out), amountIn, bestOut, routeData);
                }
            }
        }

        if (hopLimit >= 4) {
            for (uint256 i = 0; i < h; i++) {
                if (!linkIn[i]) continue;
                for (uint256 j = 0; j < h; j++) {
                    if (i == j || !link[i * h + j]) continue;
                    for (uint256 k = 0; k < h; k++) {
                        if (k == i || k == j || !linkOut[k] || !link[j * h + k]) continue;
                        (bestOut, routeData) = _price(
                            _arr5(_in, hops[i], hops[j], hops[k], _out), amountIn, bestOut, routeData
                        );
                    }
                }
            }
        }
    }

    /* ── IAdapter: execute ─────────────────────────────────────────── */

    function execute(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData,
        address recipient
    ) external payable virtual override onlyExecutor returns (uint256) {
        bool nativeIn = tokenIn == address(0);
        bool nativeOut = tokenOut == address(0);
        if (nativeIn) require(msg.value == amountIn, "value");
        else require(msg.value == 0, "value");
        address[] memory path = abi.decode(routeData, (address[]));
        address _in = nativeIn ? wusdc : tokenIn;
        address _out = nativeOut ? wusdc : tokenOut;
        require(path.length >= 2 && path.length <= uint256(MAX_HOPS_LIMIT) + 1, "path");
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

        _in.ensureAllowance(router, sellAmount);
        _swapTokens(sellAmount, path, dexRecipient);

        uint256 receivedOut = IERC20(_out).balanceOf(dexRecipient) - beforeOut;
        if (!nativeOut) return receivedOut;

        uint256 beforeNative = address(this).balance;
        IWUSDC(_out).withdraw(receivedOut);
        uint256 nativeReceived = address(this).balance - beforeNative;
        (bool sent,) = recipient.call{value: nativeReceived}("");
        require(sent, "native out");
        return nativeReceived;
    }

    function _swapTokens(uint256 sellAmount, address[] memory path, address recipient)
        internal virtual
    {
        IV2Router(router).swapExactTokensForTokensSupportingFeeOnTransferTokens(
            sellAmount, 0, path, recipient, block.timestamp
        );
    }

    /* ── Internal helpers ──────────────────────────────────────────── */

    /// @dev Price a path whose legs are already known to exist and keep it if better.
    function _price(address[] memory path, uint256 amountIn, uint256 bestOut, bytes memory routeData)
        internal view returns (uint256, bytes memory)
    {
        uint256 o = _quotePath(path, amountIn);
        if (o > bestOut) return (o, abi.encode(path));
        return (bestOut, routeData);
    }

    function _pairExists(address a, address b) internal view returns (bool) {
        return IV2Factory(factory).getPair(a, b) != address(0);
    }

    function _quotePath(address[] memory path, uint256 ain) internal view returns (uint256) {
        try IV2Router(router).getAmountsOut(ain, path)
            returns (uint256[] memory out) { return out[out.length - 1]; }
        catch { return 0; }
    }

    function _buildHops(address _in, address _out) internal view returns (address[] memory) {
        uint256 n   = intermediates.length;
        address[] memory buf = new address[](1 + n);
        uint256 cnt;
        if (wusdc != _in && wusdc != _out) { buf[cnt++] = wusdc; }
        for (uint256 i = 0; i < n; i++) {
            address t = intermediates[i];
            if (t != _in && t != _out && t != wusdc) buf[cnt++] = t;
        }
        address[] memory hops = new address[](cnt);
        for (uint256 i = 0; i < cnt; i++) hops[i] = buf[i];
        return hops;
    }

    function _path2(address a, address b) internal pure returns (bytes memory) {
        address[] memory p = new address[](2); p[0] = a; p[1] = b;
        return abi.encode(p);
    }

    function _path3(address a, address b, address c) internal pure returns (bytes memory) {
        address[] memory p = new address[](3); p[0] = a; p[1] = b; p[2] = c;
        return abi.encode(p);
    }

    function _arr2(address a, address b) internal pure returns (address[] memory p)
        { p = new address[](2); p[0] = a; p[1] = b; }

    function _arr3(address a, address b, address c) internal pure returns (address[] memory p)
        { p = new address[](3); p[0] = a; p[1] = b; p[2] = c; }

    function _arr4(address a, address b, address c, address d) internal pure returns (address[] memory p)
        { p = new address[](4); p[0] = a; p[1] = b; p[2] = c; p[3] = d; }

    function _arr5(address a, address b, address c, address d, address e) internal pure returns (address[] memory p)
        { p = new address[](5); p[0] = a; p[1] = b; p[2] = c; p[3] = d; p[4] = e; }

    receive() external payable {}
}
