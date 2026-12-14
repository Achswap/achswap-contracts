// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface ICurveFactoryBase {
    function pool_list(uint256 index) external view returns (address);
}

interface ICurvePoolBase {
    function coins(uint256 index) external view returns (address);
}

/// @title AchCurveAdapterBase (Adapter ID 11)
/// @notice Direct exact-input swaps across Curve Base factories (StableSwapNG, Plain, TwoCryptoNG,
///         TriCryptoNG, and CryptoV2) with on-chain factory registry and coin-index verification.
/// @dev Accepts exact 25-byte packed payload: `20B factory | 3B uint24 poolIndex | 1B uint8 i | 1B uint8 j`.
///      Enforces EIP-1153 transient reentrancy lock, zero-approval reset via `forceApprove(..., 0)`,
///      exact input balance conservation, and Vyper return-data compatibility.
contract AchCurveAdapterBase is RouteAdapterBase {
    using SafeERC20 for IERC20;

    uint8 public constant MODE_STABLE_INT128_5ARG = 1;
    uint8 public constant MODE_CRYPTO_UINT256_5ARG = 2;
    uint8 public constant MODE_CRYPTO_UINT256_6ARG = 3;
    uint8 public constant MAX_COINS = 8;

    bytes4 private constant SEL_EXCHANGE_INT128_5 =
        bytes4(keccak256("exchange(int128,int128,uint256,uint256,address)"));
    bytes4 private constant SEL_EXCHANGE_UINT256_5 =
        bytes4(keccak256("exchange(uint256,uint256,uint256,uint256,address)"));
    bytes4 private constant SEL_EXCHANGE_UINT256_6 =
        bytes4(keccak256("exchange(uint256,uint256,uint256,uint256,bool,address)"));

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.curve.ctx.swap");

    struct FactorySpec {
        address factory;
        uint8 mode;
    }

    mapping(address => uint8) public factoryMode;
    address[] private _factories;

    event FactoryConfigured(address indexed factory, uint8 mode);

    error InvalidConfigLength();
    error InvalidFactory();
    error InvalidMode();
    error DuplicateFactory();
    error InvalidPayload();
    error InvalidAmount();
    error UnknownFactory();
    error InvalidCoinIndex();
    error PoolNotFound();
    error InvalidTokens();
    error ActiveSwap();
    error ExchangeFailed();
    error InvalidReturnData();
    error ZeroOutput();
    error LeftoverInput();

    constructor(address executor_, FactorySpec[] memory specs) RouteAdapterBase(executor_) {
        uint256 len = specs.length;
        if (len == 0) revert InvalidConfigLength();
        for (uint256 k; k < len; ++k) {
            address factory = specs[k].factory;
            uint8 mode = specs[k].mode;
            if (factory == address(0) || factory.code.length == 0 || factory == executor_ || factory == address(this)) {
                revert InvalidFactory();
            }
            if (mode < MODE_STABLE_INT128_5ARG || mode > MODE_CRYPTO_UINT256_6ARG) revert InvalidMode();
            if (factoryMode[factory] != 0) revert DuplicateFactory();
            factoryMode[factory] = mode;
            _factories.push(factory);
            emit FactoryConfigured(factory, mode);
        }
    }

    function factoryCount() external view returns (uint256) {
        return _factories.length;
    }

    function factoryAt(uint256 index) external view returns (address) {
        return _factories[index];
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == tokenOut || tokenIn == address(0) || tokenOut == address(0)) revert InvalidTokens();
        if (data.length != 25) revert InvalidPayload();

        address factory = address(bytes20(data[:20]));
        uint24 poolIndex = uint24(bytes3(data[20:23]));
        uint8 i = uint8(data[23]);
        uint8 j = uint8(data[24]);

        uint8 mode = factoryMode[factory];
        if (mode == 0) revert UnknownFactory();
        if (i == j || i >= MAX_COINS || j >= MAX_COINS) revert InvalidCoinIndex();

        address pool = ICurveFactoryBase(factory).pool_list(uint256(poolIndex));
        if (pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)) {
            revert PoolNotFound();
        }
        if (ICurvePoolBase(pool).coins(uint256(i)) != tokenIn || ICurvePoolBase(pool).coins(uint256(j)) != tokenOut) {
            revert InvalidTokens();
        }

        _tstore(CTX_SWAP, 1);

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);
        _pay(tokenIn, address(this), amountIn);
        IERC20(tokenIn).forceApprove(pool, amountIn);

        bytes memory callData;
        if (mode == MODE_STABLE_INT128_5ARG) {
            callData = abi.encodeWithSelector(
                SEL_EXCHANGE_INT128_5, int128(uint128(i)), int128(uint128(j)), amountIn, uint256(1), executor
            );
        } else if (mode == MODE_CRYPTO_UINT256_5ARG) {
            callData = abi.encodeWithSelector(
                SEL_EXCHANGE_UINT256_5, uint256(i), uint256(j), amountIn, uint256(1), executor
            );
        } else {
            callData = abi.encodeWithSelector(
                SEL_EXCHANGE_UINT256_6, uint256(i), uint256(j), amountIn, uint256(1), false, executor
            );
        }

        bool ok;
        uint256 retSize;
        uint256 retWord;
        assembly ("memory-safe") {
            ok := call(gas(), pool, 0, add(callData, 32), mload(callData), 0, 32)
            retSize := returndatasize()
            if ok {
                retWord := mload(0)
            }
            if iszero(ok) {
                if gt(retSize, 0) {
                    let copyLen := retSize
                    if gt(copyLen, 512) { copyLen := 512 }
                    let ptr := mload(0x40)
                    returndatacopy(ptr, 0, copyLen)
                    revert(ptr, copyLen)
                }
            }
        }
        if (!ok) revert ExchangeFailed();
        if (retSize >= 32) {
            if (retWord == 0) revert ZeroOutput();
        } else if (retSize != 0) {
            revert InvalidReturnData();
        }
        if (IERC20(tokenOut).balanceOf(executor) <= beforeOut) revert ZeroOutput();

        IERC20(tokenIn).forceApprove(pool, 0);
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();

        _tstore(CTX_SWAP, 0);
    }
}
