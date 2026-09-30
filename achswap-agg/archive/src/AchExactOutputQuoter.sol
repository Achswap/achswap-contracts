// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./AchQuoteEngine.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Exact-output sizing for routes discovered by an existing AchQuoteEngine.
 * @dev eth_call only. Has no custody, approvals, registry copy or admin. The result
 * is an exact-input route producing AT LEAST the target after the base protocol
 * fee. It is not an exact-output swap/refund primitive. Discovery remains with the
 * engine; this contract minimizes input on the supplied fixed route, to 1 bp or
 * 32 bisections. The returned upper bound has actually been quoted successfully.
 */
contract AchExactOutputQuoter {
    AchQuoteEngine public immutable quoteEngine;
    uint256 public constant MAX_ITERATIONS = 32;

    struct Route {
        RouteSegment[] segments;
        IAdapterPathQuote[] sources;
        uint256 feeBps;
    }

    constructor(address engine) {
        require(engine.code.length > 0, "engine");
        quoteEngine = AchQuoteEngine(engine);
        require(address(quoteEngine.feeController()).code.length > 0, "fee controller");
    }

    function quoteRouteNet(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata routeData)
        external returns (uint256 grossOut, uint256 netOut)
    {
        require(amountIn > 0 && tokenIn != tokenOut, "amount or pair");
        return _price(_load(routeData), tokenIn, tokenOut, amountIn);
    }

    function quoteExactOutputOnRoute(
        address tokenIn, address tokenOut, uint256 desiredNetOut,
        uint256 maxAmountIn, bytes calldata routeData
    ) external returns (uint256 amountIn, uint256 grossOut, uint256 netOut) {
        require(desiredNetOut > 0 && maxAmountIn > 0 && tokenIn != tokenOut, "amount or pair");
        Route memory route = _load(routeData);
        (grossOut, netOut) = _price(route, tokenIn, tokenOut, maxAmountIn);
        require(netOut >= desiredNetOut, "target unreachable");
        uint256 step = _inputStep(route, tokenIn);
        uint256 high = maxAmountIn / step;
        amountIn = high * step;
        if (amountIn != maxAmountIn) {
            (grossOut, netOut) = _price(route, tokenIn, tokenOut, amountIn);
            require(netOut >= desiredNetOut, "target unreachable");
        }
        uint256 low;
        for (uint256 i; i < MAX_ITERATIONS && high - low > 1; ++i) {
            // Bound excess input relative to the validated high, without overflow.
            if (high - low <= high / 10000) break;
            uint256 mid = low + (high - low) / 2;
            (uint256 gross, uint256 net) = _price(route, tokenIn, tokenOut, mid * step);
            if (net >= desiredNetOut) {
                high = mid;
                amountIn = mid * step;
                grossOut = gross;
                netOut = net;
            } else {
                low = mid;
            }
        }
    }

    function _gcd(uint256 a, uint256 b) internal pure returns (uint256) {
        while (b != 0) { (a, b) = (b, a % b); }
        return a;
    }

    // Arc native inputs must convert exactly to 6-decimal USDC on EVERY slice.
    // Bisection in raw wei otherwise sees nearly every midpoint as an invalid quote.
    function _inputStep(Route memory route, address tokenIn) internal view returns (uint256 step) {
        step = 1;
        if (tokenIn != address(0)) return step;
        for (uint256 i; i < route.segments.length; ++i) {
            uint256 denominator = 10000 / _gcd(route.segments[i].bps, 10000);
            step = step / _gcd(step, denominator) * denominator;
        }
        for (uint256 i; i < route.sources.length; ++i) {
            try INativeAdapter(address(route.sources[i])).nativeConfig() returns (uint8 mode, address asset) {
                if (mode != 2 || asset == address(0)) continue;
                (bool ok, bytes memory data) = address(route.sources[i]).staticcall(abi.encodeWithSignature("nativeScale()"));
                require(ok && data.length == 32, "native scale");
                uint256 scale = abi.decode(data, (uint256));
                require(scale > 0 && scale <= 1e36, "native scale");
                uint256 share = route.segments[i].bps;
                // Also works for the last remainder when all preceding shares are exact.
                uint256 quantum = scale * 10000 / _gcd(share, 10000);
                step = step / _gcd(step, quantum) * quantum;
            } catch { }
        }
    }

    function _load(bytes calldata data) internal view returns (Route memory route) {
        route.segments = abi.decode(data, (RouteSegment[]));
        uint256 n = route.segments.length;
        require(n > 0 && n <= 4, "segments");
        route.sources = new IAdapterPathQuote[](n);
        bytes32[] memory domains = new bytes32[](n);
        uint256 totalBps;
        for (uint256 i; i < n; ++i) {
            RouteSegment memory segment = route.segments[i];
            require(segment.bps > 0 && segment.data.length > 0, "empty segment");
            (IAdapter adapter, bool active, bytes32 domain, uint256 count) =
                quoteEngine.adapterExecutionInfo(segment.adapterIdx);
            require(segment.adapterIdx < count && active && domain != bytes32(0), "inactive source");
            for (uint256 j; j < i; ++j) require(domains[j] != domain, "shared liquidity");
            domains[i] = domain;
            require(IAdapterPathQuote(address(adapter)).supportsPathQuote(), "path quote unsupported");
            route.sources[i] = IAdapterPathQuote(address(adapter));
            totalBps += segment.bps;
        }
        require(totalBps == 10000, "bps mismatch");
        route.feeBps = quoteEngine.protocolFeeBps();
        require(route.feeBps < 10000, "fee");
    }

    function _price(Route memory route, address tokenIn, address tokenOut, uint256 amountIn)
        internal returns (uint256 grossOut, uint256 netOut)
    {
        uint256 remaining = amountIn;
        for (uint256 i; i < route.segments.length; ++i) {
            RouteSegment memory segment = route.segments[i];
            uint256 share = i + 1 == route.segments.length
                ? remaining : Math.mulDiv(amountIn, segment.bps, 10000);
            remaining -= share;
            if (share == 0) return (0, 0);
            // A failing quote is not evidence of insufficient output: let it revert.
            uint256 out = route.sources[i].quoteOnPath(tokenIn, tokenOut, share, segment.data);
            if (out == 0) return (0, 0);
            grossOut += out;
        }
        netOut = grossOut - Math.mulDiv(grossOut, route.feeBps, 10000);
    }
}
