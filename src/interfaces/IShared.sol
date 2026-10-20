// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

/* ═══════════════════════════════════════════════════════════════════
   Primitive token interfaces
═══════════════════════════════════════════════════════════════════ */

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

interface IWUSDC {
    function deposit() external payable;
    function withdraw(uint256) external;
    function balanceOf(address) external view returns (uint256);
}

/// @notice Optional capability interface implemented by adapters that support
///         the aggregator's canonical native token (`address(0)`).  Keeping
///         this separate from IAdapter preserves ERC20-only adapter
///         compatibility.
interface INativeAdapter {
    /// @dev 1 = wrap/unwrap `asset`; 2 = no wrapper. In mode 2 `asset` is
    ///      address(0) for native-aware protocols such as V4, or a verified
    ///      protocol-level dual native/ERC20 interface such as Arc's 0x3600...
    ///      USDC contract. System event-emitter addresses are never token assets.
    function nativeConfig() external view returns (uint8 mode, address asset);
}

/// @notice Optional execution capability. Generic V3/V4 settlement cannot
///         safely support arbitrary transfer-tax input tokens; V2-style
///         supporting routers can opt in explicitly.
interface IFeeOnTransferAdapter {
    function supportsFeeOnTransferInput() external view returns (bool);
}

interface IAchFeeController {
    function feeBps() external view returns (uint16);
    function feeRecipient() external view returns (address);
    /// @notice Fee for one account after any holder discount. Never below MIN_FEE_BPS.
    function feeBpsFor(address account) external view returns (uint16);
}

/* ═══════════════════════════════════════════════════════════════════
   V2
═══════════════════════════════════════════════════════════════════ */

interface IV2Factory {
    function getPair(address, address) external view returns (address);
}

interface IV2Router {
    function getAmountsOut(uint256, address[] calldata) external view returns (uint256[] memory);
    function swapExactTokensForTokens(uint256, uint256, address[] calldata, address, uint256)
        external returns (uint256[] memory);
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256,
        uint256,
        address[] calldata,
        address,
        uint256
    ) external;
}

/* ═══════════════════════════════════════════════════════════════════
   V3
═══════════════════════════════════════════════════════════════════ */

interface IV3Factory {
    function getPool(address, address, uint24) external view returns (address);
}

interface IV3Router {
    struct ExactInputSingleParams {
        address tokenIn; address tokenOut; uint24 fee; address recipient;
        uint256 deadline; uint256 amountIn; uint256 amountOutMinimum; uint160 sqrtPriceLimitX96;
    }
    struct ExactInputParams {
        bytes path; address recipient; uint256 deadline; uint256 amountIn; uint256 amountOutMinimum;
    }
    function exactInputSingle(ExactInputSingleParams calldata) external returns (uint256);
    function exactInput(ExactInputParams calldata) external returns (uint256);
}

/// @notice Uniswap SwapRouter02-style interface. Unlike the original V3
///         SwapRouter structs, Router02 omits the per-call deadline field.
interface IV3Router02 {
    struct ExactInputSingleParams {
        address tokenIn; address tokenOut; uint24 fee; address recipient;
        uint256 amountIn; uint256 amountOutMinimum; uint160 sqrtPriceLimitX96;
    }
    struct ExactInputParams {
        bytes path; address recipient; uint256 amountIn; uint256 amountOutMinimum;
    }
    function exactInputSingle(ExactInputSingleParams calldata) external payable returns (uint256);
    function exactInput(ExactInputParams calldata) external payable returns (uint256);
}

interface IQuoterV2 {
    struct QuoteExactInputSingleParams {
        address tokenIn; address tokenOut; uint256 amountIn; uint24 fee; uint160 sqrtPriceLimitX96;
    }
    function quoteExactInputSingle(QuoteExactInputSingleParams memory)
        external returns (uint256, uint160, uint32, uint256);
    function quoteExactInput(bytes memory, uint256)
        external returns (uint256, uint160[] memory, uint32[] memory, uint256);
}

/// @notice Original Uniswap V3 Quoter interface. Some V3 deployments retain
///         the deadline-bearing SwapRouter and this five-argument quoter.
interface IQuoterV1 {
    function quoteExactInputSingle(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        uint256 amountIn,
        uint160 sqrtPriceLimitX96
    ) external returns (uint256 amountOut);

    function quoteExactInput(bytes memory path, uint256 amountIn)
        external returns (uint256 amountOut);
}

/* ═══════════════════════════════════════════════════════════════════
   V4
═══════════════════════════════════════════════════════════════════ */

type Currency is address;

// BalanceDelta: upper 128 bits = amount0, lower 128 bits = amount1
type BalanceDelta is int256;

library BalanceDeltaLib {
    function amount0(BalanceDelta delta) internal pure returns (int128) {
        return int128(BalanceDelta.unwrap(delta) >> 128);
    }
    function amount1(BalanceDelta delta) internal pure returns (int128) {
        return int128(BalanceDelta.unwrap(delta));
    }
}

struct PoolKey {
    Currency currency0;
    Currency currency1;
    uint24   fee;
    int24    tickSpacing;
    address  hooks;
}

interface IPoolManager {
    struct SwapParams {
        bool    zeroForOne;
        int256  amountSpecified;   // negative = exact input
        uint160 sqrtPriceLimitX96;
    }

    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external returns (BalanceDelta);
    function settle() external payable returns (uint256);
    function take(Currency currency, address to, uint256 amount) external;
    function sync(Currency currency) external;
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function getSlot0(bytes32 poolId) external view returns (
        uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee
    );
}

interface IUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

/* ═══════════════════════════════════════════════════════════════════
   Adapter interface
═══════════════════════════════════════════════════════════════════ */

interface IAdapter {
    /// @notice Simulated quote — eth_call only, never submit as tx
    function quote(address tokenIn, address tokenOut, uint256 amountIn)
        external returns (uint256 amountOut, bytes memory routeData);

    /// @notice Execute swap. ERC20 tokenIn is already held by the adapter.
    ///         For tokenIn == address(0), msg.value == amountIn and the adapter
    ///         must normalize native currency internally. For tokenOut ==
    ///         address(0), the adapter must deliver raw native value to recipient.
    ///         The return value is adapter-reported; execution routers must
    ///         enforce accounting from recipient balance deltas instead.
    function execute(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData,
        address recipient
    ) external payable returns (uint256 amountOut);

    /// @notice True if this adapter charges no protocol fee on top of pool fees
    function feeless() external view returns (bool);

    /// @notice Immutable source/protocol identity: 1 = V2, 2 = V3, 3 = V4.
    ///         Native funding is adapter-owned and must not depend on mutable
    ///         registry metadata.
    function protocolId() external pure returns (uint8);
}

/**
 * @notice Optional adapter extension: price a route the adapter already found,
 *         at a different size, without searching for paths again.
 *
 * Path discovery is the expensive half of a quote — a V2 adapter walks its
 * intermediates and a V3 adapter simulates every fee tier — and it produces the
 * same answer for every size in the range a split search cares about. Separating
 * discovery from pricing lets the quote engine find each source's route once and
 * then price it across a grid of sizes, which is what makes an exact split search
 * affordable.
 *
 * Adapters that do not implement this are still routable; the engine falls back
 * to a full `quote()` per size, which is correct but costs more.
 */
interface IAdapterPathQuote {
    /// @notice True if `quoteOnPath` is implemented. Probed once at registration.
    function supportsPathQuote() external pure returns (bool);

    /// @notice Output for `amountIn` along `routeData`, a route this adapter
    ///         previously returned from `quote()`. Returns 0 if the route cannot
    ///         price that size. eth_call only.
    function quoteOnPath(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData
    ) external returns (uint256 amountOut);
}
