// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "../interfaces/IShared.sol";
import "../libraries/SafeTransferLib.sol";

/**
 * @title  MockCurveAdapter
 * @notice A source backed by a real constant-product curve, for testing routing.
 *
 * MockAdapter answers from a table keyed by size, which is enough to check that a
 * route is encoded and executed correctly but says nothing about whether a split is
 * a good one: a table has no shape, so any allocation looks as good as any other.
 * This one prices `x*y=k` with a configurable fee, so output really does fall off
 * as a slice grows and a split across two pools of different depth really is worth
 * more than sending everything to the deeper one. That makes it possible to compare
 * what the engine picks against the true optimum computed off-chain.
 *
 * Reserves do not move when `execute` runs. Tests quote and then swap against the
 * same state, which is what makes a quoted figure and a delivered figure comparable.
 *
 * `quoteCalls` and `pathQuoteCalls` count the external calls the engine makes, so a
 * benchmark can report search cost as a number rather than an estimate.
 */
contract MockCurveAdapter is IAdapter, IAdapterPathQuote {
    using SafeTransferLib for address;

    address public immutable outputToken;

    uint256 public reserveIn;
    uint256 public reserveOut;
    uint256 public poolFeeBps;

    /// @notice Largest input this source will price at all; 0 means no limit.
    ///         A constant-product curve never actually refuses a size — it just
    ///         approaches the reserve — but real sources do: a V3 quoter reverts
    ///         when it runs out of initialised ticks, and a V4 pool that can only
    ///         partially fill an exact input is rejected outright. This models that,
    ///         so the split search can be tested against a source that is useful for
    ///         a slice and useless for the whole trade.
    uint256 public maxAmountIn;

    uint256 public quoteCalls;
    uint256 public pathQuoteCalls;

    constructor(address _outputToken) {
        outputToken = _outputToken;
    }

    function setPool(uint256 _reserveIn, uint256 _reserveOut, uint256 _poolFeeBps) external {
        require(_poolFeeBps < 10000, "fee");
        reserveIn = _reserveIn;
        reserveOut = _reserveOut;
        poolFeeBps = _poolFeeBps;
    }

    function setMaxAmountIn(uint256 _maxAmountIn) external {
        maxAmountIn = _maxAmountIn;
    }

    function resetCounters() external {
        quoteCalls = 0;
        pathQuoteCalls = 0;
    }

    function feeless() external pure returns (bool) { return false; }

    function protocolId() external pure returns (uint8) { return 1; }

    function supportsFeeOnTransferInput() external pure returns (bool) { return false; }

    function supportsPathQuote() external pure returns (bool) { return true; }

    function amountOut(uint256 amountIn) public view virtual returns (uint256) {
        if (amountIn == 0 || reserveIn == 0 || reserveOut == 0) return 0;
        if (maxAmountIn != 0 && amountIn > maxAmountIn) return 0;
        uint256 inAfterFee = amountIn * (10000 - poolFeeBps) / 10000;
        uint256 out = reserveOut * inAfterFee / (reserveIn + inAfterFee);
        // A pool cannot hand over more than it holds, and a curve this simple would
        // happily quote the whole reserve for an enormous input.
        return out >= reserveOut ? 0 : out;
    }

    function quote(address, address, uint256 amountIn)
        external returns (uint256 out, bytes memory routeData)
    {
        quoteCalls++;
        out = amountOut(amountIn);
        if (out == 0) return (0, "");
        routeData = abi.encode(reserveIn, reserveOut, poolFeeBps);
    }

    function quoteOnPath(address, address, uint256 amountIn, bytes calldata)
        external returns (uint256)
    {
        pathQuoteCalls++;
        return amountOut(amountIn);
    }

    function execute(address tokenIn, address, uint256 amountIn, bytes calldata, address recipient)
        external payable returns (uint256 out)
    {
        if (tokenIn == address(0)) require(msg.value == amountIn, "value");
        else require(msg.value == 0, "value");
        out = amountOut(amountIn);
        require(out > 0, "no output");
        outputToken.safeTransfer(recipient, out);
    }

    receive() external payable {}
}

/**
 * @title  MockNoPathQuoteAdapter
 * @notice The same curve without IAdapterPathQuote, standing in for an adapter
 *         registered before that extension existed. The engine has to route it
 *         through the full-search fallback rather than skipping it.
 */
contract MockNoPathQuoteAdapter is IAdapter {
    using SafeTransferLib for address;

    address public immutable outputToken;
    uint256 public reserveIn;
    uint256 public reserveOut;
    uint256 public poolFeeBps;
    uint256 public quoteCalls;

    constructor(address _outputToken) { outputToken = _outputToken; }

    function setPool(uint256 _reserveIn, uint256 _reserveOut, uint256 _poolFeeBps) external {
        require(_poolFeeBps < 10000, "fee");
        reserveIn = _reserveIn;
        reserveOut = _reserveOut;
        poolFeeBps = _poolFeeBps;
    }

    function feeless() external pure returns (bool) { return false; }

    function protocolId() external pure returns (uint8) { return 1; }

    function amountOut(uint256 amountIn) public view returns (uint256) {
        if (amountIn == 0 || reserveIn == 0 || reserveOut == 0) return 0;
        uint256 inAfterFee = amountIn * (10000 - poolFeeBps) / 10000;
        uint256 out = reserveOut * inAfterFee / (reserveIn + inAfterFee);
        return out >= reserveOut ? 0 : out;
    }

    function quote(address, address, uint256 amountIn)
        external returns (uint256 out, bytes memory routeData)
    {
        quoteCalls++;
        out = amountOut(amountIn);
        if (out == 0) return (0, "");
        routeData = abi.encode(reserveIn, reserveOut, poolFeeBps);
    }

    function execute(address tokenIn, address, uint256 amountIn, bytes calldata, address recipient)
        external payable returns (uint256 out)
    {
        if (tokenIn == address(0)) require(msg.value == amountIn, "value");
        else require(msg.value == 0, "value");
        out = amountOut(amountIn);
        require(out > 0, "no output");
        outputToken.safeTransfer(recipient, out);
    }

    receive() external payable {}
}

/**
 * @title  MockGasBomb
 * @notice A "token" whose balanceOf burns every drop of gas it is given.
 *
 * Stands in for a discount asset that is hostile, or an upgradeable one that becomes
 * hostile after a tier is already configured. AchFeeController reads balanceOf inside
 * every swap, so without a gas ceiling on that call this contract would consume the
 * 63/64 of remaining gas a plain staticcall forwards and leave the swap unable to
 * finish — one bad tier bricking all trading.
 */
contract MockGasBomb {
    uint256 public sink;

    function balanceOf(address) external returns (uint256) {
        // Unbounded on purpose: runs until whatever gas it was given is gone.
        while (true) sink++;
        return 0;
    }
}
