// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IDODOFactory {
    function _REGISTRY_(address baseToken, address quoteToken, uint256 index) external view returns (address);
}

interface IDODOPool {
    function sellBase(address to) external returns (uint256 receiveQuoteAmount);
    function sellQuote(address to) external returns (uint256 receiveBaseAmount);
}

/// @title AchDodoV2AdapterBase (Adapter ID 14)
/// @notice Direct exact-input push swaps on DODO V2 (`DPP`, `DVM`, `DSP`) pools verified via immutable
///         factory allowlist and `_REGISTRY_` lookup on Base Mainnet.
/// @dev Accepts exact 23-byte packed payload: `20B factory | 1B flags (bit0: isSellBase) | 2B uint16 poolIndex`.
///      Pushes `amountIn` directly from `executor` to the verified pool with zero approvals and enforces
///      an EIP-1153 transient reentrancy lock.
contract AchDodoV2AdapterBase is RouteAdapterBase {
    uint8 public constant FLAG_SELL_BASE = 0x01;
    bytes32 private constant CTX_SWAP = keccak256("achswap.base.dodov2.ctx.swap");

    mapping(address => bool) public isFactory;
    address[] private _factories;

    event FactoryConfigured(address indexed factory);

    error InvalidConfigLength();
    error InvalidFactory();
    error DuplicateFactory();
    error InvalidPayload();
    error InvalidAmount();
    error InvalidTokens();
    error UnknownFactory();
    error PoolNotFound();
    error ActiveSwap();
    error ZeroOutput();

    constructor(address executor_, address[] memory factories) RouteAdapterBase(executor_) {
        uint256 len = factories.length;
        if (len == 0) revert InvalidConfigLength();
        for (uint256 i; i < len; ++i) {
            address factory = factories[i];
            if (factory == address(0) || factory.code.length == 0 || factory == executor_ || factory == address(this)) {
                revert InvalidFactory();
            }
            if (isFactory[factory]) revert DuplicateFactory();
            isFactory[factory] = true;
            _factories.push(factory);
            emit FactoryConfigured(factory);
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
        if (data.length != 23) revert InvalidPayload();

        address factory = address(bytes20(data[:20]));
        uint8 flags = uint8(data[20]);
        uint16 poolIndex = uint16(bytes2(data[21:23]));

        if (!isFactory[factory]) revert UnknownFactory();
        if ((flags & ~FLAG_SELL_BASE) != 0) revert InvalidPayload();

        bool isSellBase = (flags & FLAG_SELL_BASE) != 0;
        (address base, address quote) = isSellBase ? (tokenIn, tokenOut) : (tokenOut, tokenIn);
        address pool = IDODOFactory(factory)._REGISTRY_(base, quote, uint256(poolIndex));
        if (pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)) {
            revert PoolNotFound();
        }

        _tstore(CTX_SWAP, 1);
        _pay(tokenIn, pool, amountIn);
        uint256 out = isSellBase ? IDODOPool(pool).sellBase(executor) : IDODOPool(pool).sellQuote(executor);
        if (out == 0) revert ZeroOutput();
        _tstore(CTX_SWAP, 0);
    }
}
