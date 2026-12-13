// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IWETH9} from "../interfaces/IWETH9.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IFluidDexFactory {
    function getDexAddress(uint256 dexId_) external view returns (address);
    function isDex(address dex_) external view returns (bool);
}

interface IFluidDexT1 {
    struct Implementations {
        address shift;
        address admin;
        address colOperations;
        address debtOperations;
        address perfectOperationsAndSwapOut;
    }

    struct ConstantViews {
        uint256 dexId;
        address liquidity;
        address factory;
        Implementations implementations;
        address deployerContract;
        address token0;
        address token1;
        bytes32 supplyToken0Slot;
        bytes32 borrowToken0Slot;
        bytes32 supplyToken1Slot;
        bytes32 borrowToken1Slot;
        bytes32 exchangePriceToken0Slot;
        bytes32 exchangePriceToken1Slot;
        uint256 oracleMapping;
    }

    function constantsView() external view returns (ConstantViews memory);
    function swapIn(bool swap0to1_, uint256 amountIn_, uint256 amountOutMin_, address to_)
        external
        payable
        returns (uint256 amountOut_);
    function swapInWithCallback(bool swap0to1_, uint256 amountIn_, uint256 amountOutMin_, address to_)
        external
        returns (uint256 amountOut_);
}

interface IFluidDexCallback {
    function dexCallback(address token_, uint256 amount_) external;
}

/// @title AchFluidDexT1AdapterBase (Adapter ID 12)
/// @notice Direct exact-input swaps on Instadapp Fluid DEX T1 pools on Base Mainnet, supporting zero-approval
///         ERC-20 callback settlement directly into FluidLiquidity and native ETH (`0xEeee...EEeE`) WETH9
///         unwrap/wrap bridging.
/// @dev Accepts exact 2-byte packed payload: `2B uint16 dexId`.
///      `IFluidDexT1.ConstantViews` matches the live 18-word (576-byte) Base Mainnet ABI layout verified
///      against deployed FluidDexT1 pools (`dexId` 1, 2, 3).
contract AchFluidDexT1AdapterBase is RouteAdapterBase, IFluidDexCallback {
    using SafeERC20 for IERC20;

    address public constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.fluid.ctx.swap");
    bytes32 private constant CTX_DEX = keccak256("achswap.base.fluid.ctx.dex");
    bytes32 private constant CTX_TOKEN_IN = keccak256("achswap.base.fluid.ctx.tokenIn");
    bytes32 private constant CTX_AMOUNT = keccak256("achswap.base.fluid.ctx.amount");

    IFluidDexFactory public immutable dexFactory;
    address public immutable liquidity;
    IWETH9 public immutable WETH;

    error InvalidDependency();
    error InvalidPayload();
    error InvalidAmount();
    error PoolNotFound();
    error InvalidLiquidity();
    error InvalidTokens();
    error ActiveCallback();
    error MissingCallback();
    error InvalidCallbackSender();
    error InvalidCallbackData();
    error ZeroOutput();
    error UnexpectedEthBalance();
    error InvalidNativeSender();

    constructor(address executor_, address dexFactory_, address liquidity_, address weth_)
        RouteAdapterBase(executor_)
    {
        if (
            dexFactory_ == address(0) || dexFactory_.code.length == 0 || liquidity_ == address(0)
                || liquidity_.code.length == 0 || weth_ == address(0) || weth_.code.length == 0
                || dexFactory_ == executor_ || dexFactory_ == address(this) || liquidity_ == executor_
                || liquidity_ == address(this) || weth_ == executor_ || weth_ == address(this)
                || dexFactory_ == liquidity_ || dexFactory_ == weth_ || liquidity_ == weth_
        ) revert InvalidDependency();
        dexFactory = IFluidDexFactory(dexFactory_);
        liquidity = liquidity_;
        WETH = IWETH9(weth_);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0 || _tload(CTX_DEX) != 0) revert ActiveCallback();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0)) revert InvalidTokens();
        if (data.length != 2) revert InvalidPayload();

        uint16 dexId = uint16(bytes2(data[:2]));
        if (dexId == 0) revert InvalidPayload();

        address dex = dexFactory.getDexAddress(uint256(dexId));
        if (dex == address(0) || dex.code.length == 0 || !dexFactory.isDex(dex)) revert PoolNotFound();

        IFluidDexT1.ConstantViews memory cv = IFluidDexT1(dex).constantsView();
        if (cv.liquidity != liquidity || cv.factory != address(dexFactory) || cv.dexId != uint256(dexId)) {
            revert InvalidLiquidity();
        }

        bool native0 = cv.token0 == NATIVE_TOKEN;
        bool native1 = cv.token1 == NATIVE_TOKEN;
        address token0Eff = native0 ? address(WETH) : cv.token0;
        address token1Eff = native1 ? address(WETH) : cv.token1;

        bool swap0to1;
        bool nativeIn;
        bool nativeOut;
        if (tokenIn == token0Eff && tokenOut == token1Eff) {
            swap0to1 = true;
            nativeIn = native0;
            nativeOut = native1;
        } else if (tokenIn == token1Eff && tokenOut == token0Eff) {
            swap0to1 = false;
            nativeIn = native1;
            nativeOut = native0;
        } else {
            revert InvalidTokens();
        }

        address recipient = nativeOut ? address(this) : executor;
        uint256 beforeEth = address(this).balance;
        _tstore(CTX_SWAP, 1);

        uint256 out;
        if (nativeIn) {
            _pay(address(WETH), address(this), amountIn);
            WETH.withdraw(amountIn);
            out = IFluidDexT1(dex).swapIn{value: amountIn}(swap0to1, amountIn, 1, recipient);
            if (out == 0) revert ZeroOutput();
            if (address(this).balance != beforeEth) revert UnexpectedEthBalance();
        } else {
            _tstore(CTX_DEX, uint256(uint160(dex)));
            _tstore(CTX_TOKEN_IN, uint256(uint160(tokenIn)));
            _tstore(CTX_AMOUNT, amountIn);
            out = IFluidDexT1(dex).swapInWithCallback(swap0to1, amountIn, 1, recipient);
            if (_tload(CTX_DEX) != 0) revert MissingCallback();
            if (out == 0) revert ZeroOutput();
        }

        if (nativeOut) {
            uint256 ethReceived = address(this).balance - beforeEth;
            if (ethReceived == 0) revert ZeroOutput();
            if (ethReceived < out) revert UnexpectedEthBalance();
            WETH.deposit{value: ethReceived}();
            IERC20(address(WETH)).safeTransfer(executor, ethReceived);
        }

        _tstore(CTX_SWAP, 0);
    }

    function dexCallback(address token_, uint256 amount_) external override {
        address expectedDex = address(uint160(_tload(CTX_DEX)));
        if (expectedDex == address(0) || msg.sender != expectedDex) revert InvalidCallbackSender();
        if (token_ != address(uint160(_tload(CTX_TOKEN_IN))) || amount_ != _tload(CTX_AMOUNT)) {
            revert InvalidCallbackData();
        }
        _tstore(CTX_DEX, 0);
        _tstore(CTX_TOKEN_IN, 0);
        _tstore(CTX_AMOUNT, 0);
        _pay(token_, liquidity, amount_);
    }

    receive() external payable {
        if (msg.sender != address(WETH) && msg.sender != liquidity) revert InvalidNativeSender();
    }
}
