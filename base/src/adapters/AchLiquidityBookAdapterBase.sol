// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface ILBFactoryV2Base {
    struct LBPairInformation {
        uint16 binStep;
        address LBPair;
        bool createdByOwner;
        bool ignoredForRouting;
    }

    function getLBPairInformation(address tokenA, address tokenB, uint256 binStep)
        external
        view
        returns (LBPairInformation memory);
}

interface IUmbraeLBFactoryBase {
    function getPair(address tokenX, address tokenY, uint16 binStep, uint16 baseFactor)
        external
        view
        returns (address pair);
}

interface ILBPairV20Base {
    function tokenX() external view returns (address);
    function tokenY() external view returns (address);
    function swap(bool swapForY, address to) external returns (uint256 amountXOut, uint256 amountYOut);
}

interface ILBPairV21Base {
    function getTokenX() external view returns (address);
    function getTokenY() external view returns (address);
    function swap(bool swapForY, address to) external returns (bytes32 amountsOut);
}

interface IUmbraeLBPairBase {
    function tokenX() external view returns (address);
    function tokenY() external view returns (address);
    function swap(bool swapForY, address to, uint256 amountIn, uint256 amountOutMin)
        external
        returns (uint256 amountOut);
}

/// @title AchLiquidityBookAdapterBase (Adapter ID 25)
/// @notice Unified zero-approval PUSH Liquidity Book adapter for SectorOne (LB v2.0), E3 (LB v2.1),
///         and Umbrae (LB v2) on Base Mainnet.
/// @dev Stores immutable per-factory mode:
///      - `MODE_LB_V20 = 1` (SectorOne): 22-byte payload (`20B factory | 2B uint16 binStep`).
///      - `MODE_LB_V21 = 2` (E3):        22-byte payload (`20B factory | 2B uint16 binStep`).
///      - `MODE_UMBRAE_V2 = 3` (Umbrae): 24-byte payload (`20B factory | 2B uint16 binStep | 2B uint16 baseFactor`).
///      Every pool is resolved strictly through its immutable allowlisted factory; tokens and direction are verified
///      directly against the pair before pushing input from the executor and confirming executor output receipt.
contract AchLiquidityBookAdapterBase is RouteAdapterBase {
    uint8 public constant MODE_LB_V20 = 1;
    uint8 public constant MODE_LB_V21 = 2;
    uint8 public constant MODE_UMBRAE_V2 = 3;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.liquiditybook.ctx.swap");

    mapping(address => uint8) public factoryMode;
    address[] private _factoryList;

    event FactoryConfigured(address indexed factory, uint8 mode);

    error InvalidConfigLength();
    error InvalidFactory();
    error InvalidMode();
    error DuplicateFactory();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error UnknownFactory();
    error PoolNotFound();
    error ZeroOutput();

    constructor(address executor_, address[] memory factories_, uint8[] memory modes_) RouteAdapterBase(executor_) {
        uint256 len = factories_.length;
        if (len == 0 || len != modes_.length) revert InvalidConfigLength();
        for (uint256 i; i < len; ++i) {
            address factory = factories_[i];
            uint8 mode = modes_[i];
            if (factory == address(0) || factory.code.length == 0 || factory == executor_ || factory == address(this)) {
                revert InvalidFactory();
            }
            if (mode < MODE_LB_V20 || mode > MODE_UMBRAE_V2) revert InvalidMode();
            if (factoryMode[factory] != 0) revert DuplicateFactory();
            factoryMode[factory] = mode;
            _factoryList.push(factory);
            emit FactoryConfigured(factory, mode);
        }
    }

    function factories() external view returns (address[] memory) {
        return _factoryList;
    }

    function poolFor(address tokenA, address tokenB, address factory, uint16 binStep, uint16 baseFactor)
        public
        view
        returns (address)
    {
        uint8 mode = factoryMode[factory];
        if (mode == 0 || binStep == 0 || tokenA == address(0) || tokenB == address(0) || tokenA == tokenB) {
            return address(0);
        }
        return _resolvePair(factory, mode, tokenA, tokenB, binStep, baseFactor);
    }

    function _resolvePair(
        address factory,
        uint8 mode,
        address tokenA,
        address tokenB,
        uint16 binStep,
        uint16 baseFactor
    ) private view returns (address pair) {
        if (mode == MODE_UMBRAE_V2) {
            if (baseFactor == 0) return address(0);
            return IUmbraeLBFactoryBase(factory).getPair(tokenA, tokenB, binStep, baseFactor);
        }
        ILBFactoryV2Base.LBPairInformation memory info =
            ILBFactoryV2Base(factory).getLBPairInformation(tokenA, tokenB, uint256(binStep));
        return info.LBPair;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();
        if (data.length != 22 && data.length != 24) revert InvalidPayload();

        address factory = address(bytes20(data[:20]));
        uint16 binStep = uint16(bytes2(data[20:22]));
        uint8 mode = factoryMode[factory];
        if (mode == 0) revert UnknownFactory();
        if (binStep == 0) revert InvalidPayload();

        uint16 baseFactor;
        if (mode == MODE_UMBRAE_V2) {
            if (data.length != 24) revert InvalidPayload();
            baseFactor = uint16(bytes2(data[22:24]));
            if (baseFactor == 0) revert InvalidPayload();
        } else {
            if (data.length != 22) revert InvalidPayload();
        }

        address pair = _resolvePair(factory, mode, tokenIn, tokenOut, binStep, baseFactor);
        if (pair == address(0) || pair.code.length == 0 || pair == executor || pair == address(this)) {
            revert PoolNotFound();
        }

        address tokenX;
        address tokenY;
        if (mode == MODE_LB_V21) {
            tokenX = ILBPairV21Base(pair).getTokenX();
            tokenY = ILBPairV21Base(pair).getTokenY();
        } else {
            tokenX = ILBPairV20Base(pair).tokenX();
            tokenY = ILBPairV20Base(pair).tokenY();
        }

        bool swapForY;
        if (tokenIn == tokenX && tokenOut == tokenY) {
            swapForY = true;
        } else if (tokenIn == tokenY && tokenOut == tokenX) {
            swapForY = false;
        } else {
            revert InvalidTokens();
        }

        _tstore(CTX_SWAP, 1);

        uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);
        _pay(tokenIn, pair, amountIn);

        uint256 reportedOut;
        if (mode == MODE_LB_V20) {
            (uint256 outX, uint256 outY) = ILBPairV20Base(pair).swap(swapForY, executor);
            reportedOut = swapForY ? outY : outX;
        } else if (mode == MODE_LB_V21) {
            bytes32 packedOut = ILBPairV21Base(pair).swap(swapForY, executor);
            reportedOut = swapForY ? uint128(uint256(packedOut) >> 128) : uint128(uint256(packedOut));
        } else {
            reportedOut = IUmbraeLBPairBase(pair).swap(swapForY, executor, amountIn, 1);
        }

        if (reportedOut == 0 || IERC20(tokenOut).balanceOf(executor) <= beforeOut) revert ZeroOutput();

        _tstore(CTX_SWAP, 0);
    }
}
