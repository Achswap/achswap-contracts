// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./interfaces/IShared.sol";
import "./libraries/SafeTransferLib.sol";

/**
 * @title  AchV4Adapter
 * @notice Adapter for Uniswap V4 PoolManager.
 *         Implements IUnlockCallback — all swaps go through:
 *         execute() → poolManager.unlock() → unlockCallback() → swap + settle/take
 *
 *         routeData = abi.encode(V4SwapData)
 *
 *         Quote: uses a revert-simulation trick.
 *         A view-style quotation is triggered by calling quote() (eth_call only).
 *         Internally it calls unlock() which reverts with the amountOut encoded
 *         in the revert reason, which is caught and decoded.
 */

struct V4SwapData {
    PoolKey key;
    bool    zeroForOne;
    uint160 sqrtPriceLimitX96;
    uint256 amountIn;
    address recipient;
    bool    isQuote;    // true during quote simulation — reverts with output
}

contract AchV4Adapter is IAdapter, IUnlockCallback {
    using SafeTransferLib for address;

    IPoolManager public immutable poolManager;
    address      public           owner;
    address      public           pendingOwner;
    address      public           executor;

    // Registered pools: poolId → PoolKey
    mapping(bytes32 => PoolKey)  public pools;
    mapping(bytes32 => bool)     public poolRegistered;
    mapping(bytes32 => bool)     public poolActive;
    mapping(address => bool)     public allowedHook;
    bytes32[]                    public poolIds;

    uint8 public constant MAX_POOLS = 32;

    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    modifier onlyOwner()       { require(msg.sender == owner,              "not owner");   _; }
    modifier onlyExecutor()    { require(msg.sender == executor,           "not executor"); _; }
    modifier onlyPoolManager() { require(msg.sender == address(poolManager), "not PM");    _; }

    event PoolRegistered(bytes32 indexed poolId, address currency0, address currency1, uint24 fee);
    event PoolActiveSet(bytes32 indexed poolId, bool active);
    event HookAllowedSet(address indexed hook, bool allowed);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ExecutorSet(address indexed executor);

    /// @notice Carries the simulated output out of a quote() unlock via revert.
    ///         Selector-tagged so a malicious hook cannot spoof a quote with a
    ///         same-length raw revert.
    error QuoteResult(uint256 amountOut);

    constructor(address _poolManager) {
        require(_poolManager != address(0), "zero");
        poolManager = IPoolManager(_poolManager);
        owner       = msg.sender;
    }

    function feeless() external pure override returns (bool) { return false; }

    /// @inheritdoc IAdapter
    function protocolId() external pure override returns (uint8) { return 3; }

    function supportsFeeOnTransferInput() external pure returns (bool) { return false; }

    /// @notice V4 represents the native currency as address(0) and settles value directly.
    function nativeConfig() external pure returns (uint8 mode, address asset) {
        return (2, address(0));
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

    function setExecutor(address _executor) external onlyOwner {
        require(executor == address(0) && _executor != address(0), "executor set");
        executor = _executor;
        emit ExecutorSet(_executor);
    }

    /* ── Admin: pool registry ──────────────────────────────────────── */

    /// @notice Nonzero hooks are disabled unless explicitly reviewed and allowlisted.
    function setHookAllowed(address hook, bool allowed) external onlyOwner {
        require(hook != address(0), "zero hook");
        allowedHook[hook] = allowed;
        emit HookAllowedSet(hook, allowed);
    }

    /**
     * @notice Register a V4 pool so the adapter can route through it.
     *         currency0 < currency1 as addresses (V4 requirement).
     */
    function registerPool(PoolKey calldata key) external onlyOwner {
        require(Currency.unwrap(key.currency0) < Currency.unwrap(key.currency1), "bad order");
        require(key.tickSpacing > 0, "bad spacing");
        require(poolIds.length < MAX_POOLS, "too many pools");
        address hook = address(key.hooks);
        require(hook == address(0) || allowedHook[hook], "hook not allowed");
        bytes32 pid = _poolId(key);
        require(!poolRegistered[pid], "registered");
        poolRegistered[pid] = true;
        poolActive[pid] = true;
        pools[pid]  = key;
        poolIds.push(pid);
        emit PoolRegistered(pid,
            Currency.unwrap(key.currency0),
            Currency.unwrap(key.currency1),
            key.fee
        );
    }

    function poolCount() external view returns (uint256) { return poolIds.length; }

    function setPoolActive(bytes32 poolId, bool active) external onlyOwner {
        require(poolRegistered[poolId], "pool");
        poolActive[poolId] = active;
        emit PoolActiveSet(poolId, active);
    }

    /* ── IAdapter: quote ───────────────────────────────────────────── */

    /**
     * @notice Simulate a swap across all registered pools, return best output.
     *         eth_call only — never submit as tx.
     */
    function quote(address tokenIn, address tokenOut, uint256 amountIn)
        external override returns (uint256 bestOut, bytes memory routeData)
    {
        address _in  = tokenIn;
        address _out = tokenOut;
        if (_in == _out) return (0, "");

        for (uint256 i = 0; i < poolIds.length; i++) {
            if (!poolActive[poolIds[i]]) continue;
            PoolKey memory key = pools[poolIds[i]];
            address c0 = Currency.unwrap(key.currency0);
            address c1 = Currency.unwrap(key.currency1);

            bool zeroForOne;
            if      (c0 == _in  && c1 == _out) zeroForOne = true;
            else if (c1 == _in  && c0 == _out) zeroForOne = false;
            else continue;

            uint256 o = _quotePool(key, zeroForOne, amountIn);
            if (o > bestOut) {
                bestOut   = o;
                routeData = abi.encode(V4SwapData({
                    key:               key,
                    zeroForOne:        zeroForOne,
                    sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1,
                    amountIn:          amountIn,
                    recipient:         address(0), // filled in execute()
                    isQuote:           false
                }));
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
    ) external payable override onlyExecutor returns (uint256) {
        V4SwapData memory data = abi.decode(routeData, (V4SwapData));
        address _in = data.zeroForOne ? Currency.unwrap(data.key.currency0) : Currency.unwrap(data.key.currency1);
        address _out = data.zeroForOne ? Currency.unwrap(data.key.currency1) : Currency.unwrap(data.key.currency0);
        require(tokenIn == _in, "token in");
        require(tokenOut == _out, "token out");
        if (tokenIn == address(0)) require(msg.value == amountIn, "value");
        else require(msg.value == 0, "value");
        bytes32 poolId = _poolId(data.key);
        require(poolRegistered[poolId] && poolActive[poolId], "pool");
        data.amountIn   = amountIn;
        data.recipient  = recipient;
        data.isQuote    = false;

        bytes memory result = poolManager.unlock(abi.encode(data));

        return abi.decode(result, (uint256));
    }

    /* ── IUnlockCallback ───────────────────────────────────────────── */

    function unlockCallback(bytes calldata rawData)
        external override onlyPoolManager returns (bytes memory)
    {
        V4SwapData memory data = abi.decode(rawData, (V4SwapData));

        Currency currIn  = data.zeroForOne ? data.key.currency0 : data.key.currency1;
        Currency currOut = data.zeroForOne ? data.key.currency1 : data.key.currency0;
        address  tokIn   = Currency.unwrap(currIn);

        // Execute swap
        BalanceDelta delta = poolManager.swap(
            data.key,
            IPoolManager.SwapParams({
                zeroForOne:        data.zeroForOne,
                amountSpecified:   -int256(data.amountIn), // exact input
                sqrtPriceLimitX96: data.sqrtPriceLimitX96
            }),
            ""
        );

        // Amounts from delta
        int128 d0 = BalanceDeltaLib.amount0(delta);
        int128 d1 = BalanceDeltaLib.amount1(delta);

        // amountIn owed to PM (positive delta means PM owes us, negative = we owe PM)
        int128 inputDelta = data.zeroForOne ? d0 : d1;
        int128 outputDelta = data.zeroForOne ? d1 : d0;
        require(inputDelta < 0 && outputDelta > 0, "bad delta");
        uint256 amtIn  = uint256(uint128(-inputDelta));
        uint256 amtOut = uint256(uint128(outputDelta));

        // Require the full exact-input amount during both quote and execution.
        // Otherwise the quote engine could advertise a route that execution
        // deterministically rejects, or execution could strand unconsumed input.
        require(amtIn == data.amountIn, "partial fill");

        if (data.isQuote) {
            // Revert with the output (selector-tagged) before settlement so eth_call
            // quotes do not need token balances and cannot be spoofed by a hook.
            revert QuoteResult(amtOut);
        }

        // Settle: transfer tokenIn to PM then call settle
        if (tokIn == address(0)) {
            poolManager.sync(currIn);
            poolManager.settle{value: amtIn}();
        } else {
            poolManager.sync(currIn);
            tokIn.safeTransfer(address(poolManager), amtIn);
            poolManager.settle();
        }

        // Take: pull tokenOut from PM to recipient
        poolManager.take(currOut, data.recipient, amtOut);

        return abi.encode(amtOut);
    }

    /* ── Internal ──────────────────────────────────────────────────── */

    function _quotePool(PoolKey memory key, bool zeroForOne, uint256 amountIn)
        internal returns (uint256)
    {
        V4SwapData memory data = V4SwapData({
            key:               key,
            zeroForOne:        zeroForOne,
            sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1,
            amountIn:          amountIn,
            recipient:         address(this),
            isQuote:           true
        });

        try poolManager.unlock(abi.encode(data)) {
            return 0; // should not happen
        } catch (bytes memory reason) {
            // Expect QuoteResult(uint256): 4-byte selector + 32-byte word = 36 bytes.
            // Selector validation rejects arbitrary same-length reverts. Nonzero
            // hooks are separately restricted to the audited allowlist because a
            // malicious hook can deliberately forge this exact custom error.
            if (reason.length == 36) {
                bytes4 sel;
                uint256 amt;
                assembly {
                    sel := mload(add(reason, 0x20))
                    amt := mload(add(reason, 0x24))
                }
                if (sel == QuoteResult.selector) return amt;
            }
            return 0;
        }
    }

    function _poolId(PoolKey memory key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }

    receive() external payable {}
}
