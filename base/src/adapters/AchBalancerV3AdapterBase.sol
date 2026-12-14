// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

interface IBalancerV3Vault {
    enum SwapKind {
        EXACT_IN,
        EXACT_OUT
    }

    struct VaultSwapParams {
        SwapKind kind;
        address pool;
        IERC20 tokenIn;
        IERC20 tokenOut;
        uint256 amountGivenRaw;
        uint256 limitRaw;
        bytes userData;
    }

    function unlock(bytes calldata data) external returns (bytes memory result);
    function swap(VaultSwapParams memory vaultSwapParams)
        external
        returns (uint256 amountCalculated, uint256 amountIn, uint256 amountOut);
    function settle(IERC20 token, uint256 amountHint) external returns (uint256 credit);
    function sendTo(IERC20 token, address to, uint256 amount) external;
}

/// @title AchBalancerV3AdapterBase (Adapter ID 18)
/// @notice Zero-approval transient `unlock()` swaps on allowlisted Balancer V3 vaults (Balancer V3 and
///         Frontier Finance) on Base Mainnet.
/// @dev Accepts a compact 40-byte payload (`20B vault | 20B pool`). EIP-1153 transient slots pin the
///      active vault and keccak256 hash of callback data so `balancerV3Callback` executes at most once
///      per unlock and settles strictly via `executor.pay` + `vault.settle` + `vault.sendTo`.
contract AchBalancerV3AdapterBase is RouteAdapterBase {
    bytes32 private constant CTX_LOCK = keccak256("achswap.base.balancerv3.ctx.lock");
    bytes32 private constant CTX_VAULT = keccak256("achswap.base.balancerv3.ctx.vault");
    bytes32 private constant CTX_HASH = keccak256("achswap.base.balancerv3.ctx.hash");

    mapping(address => bool) public isVault;
    address[] private _vaults;

    struct CallbackData {
        address pool;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
    }

    event VaultConfigured(address indexed vault);

    error InvalidConfigLength();
    error InvalidVault();
    error DuplicateVault();
    error ActiveCallback();
    error MissingCallback();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error UnknownVault();
    error InvalidPool();
    error InvalidCallbackSender();
    error InvalidCallbackContext();
    error PartialFill();
    error SettlementFailed();

    constructor(address executor_, address[] memory vaults) RouteAdapterBase(executor_) {
        uint256 len = vaults.length;
        if (len == 0) revert InvalidConfigLength();
        for (uint256 i; i < len; ++i) {
            address v = vaults[i];
            if (v == address(0) || v.code.length == 0 || v == executor_ || v == address(this)) {
                revert InvalidVault();
            }
            if (isVault[v]) revert DuplicateVault();
            isVault[v] = true;
            _vaults.push(v);
            emit VaultConfigured(v);
        }
    }

    function vaultCount() external view returns (uint256) {
        return _vaults.length;
    }

    function vaultAt(uint256 index) external view returns (address) {
        return _vaults[index];
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_LOCK) != 0 || _tload(CTX_VAULT) != 0) revert ActiveCallback();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();
        if (data.length != 40) revert InvalidPayload();

        address vault = address(bytes20(data[:20]));
        address pool = address(bytes20(data[20:40]));
        if (!isVault[vault]) revert UnknownVault();
        if (pool == address(0) || pool.code.length == 0 || pool == executor || pool == address(this)) {
            revert InvalidPool();
        }

        bytes memory cb = abi.encode(CallbackData({pool: pool, tokenIn: tokenIn, tokenOut: tokenOut, amountIn: amountIn}));

        _tstore(CTX_LOCK, 1);
        _tstore(CTX_VAULT, uint256(uint160(vault)));
        _tstore(CTX_HASH, uint256(keccak256(cb)));

        IBalancerV3Vault(vault).unlock(abi.encodeCall(this.balancerV3Callback, (cb)));

        if (_tload(CTX_VAULT) != 0 || _tload(CTX_HASH) != 0) revert MissingCallback();
        _tstore(CTX_LOCK, 0);
    }

    function balancerV3Callback(bytes calldata raw) external returns (bytes memory) {
        address activeVault = address(uint160(_tload(CTX_VAULT)));
        if (activeVault == address(0) || msg.sender != activeVault) revert InvalidCallbackSender();
        if (keccak256(raw) != bytes32(_tload(CTX_HASH))) revert InvalidCallbackContext();

        _tstore(CTX_VAULT, 0);
        _tstore(CTX_HASH, 0);

        CallbackData memory d = abi.decode(raw, (CallbackData));
        (, uint256 amtIn, uint256 amtOut) = IBalancerV3Vault(msg.sender).swap(
            IBalancerV3Vault.VaultSwapParams({
                kind: IBalancerV3Vault.SwapKind.EXACT_IN,
                pool: d.pool,
                tokenIn: IERC20(d.tokenIn),
                tokenOut: IERC20(d.tokenOut),
                amountGivenRaw: d.amountIn,
                limitRaw: 1,
                userData: ""
            })
        );
        if (amtIn != d.amountIn || amtOut == 0) revert PartialFill();

        _pay(d.tokenIn, msg.sender, d.amountIn);
        uint256 credit = IBalancerV3Vault(msg.sender).settle(IERC20(d.tokenIn), d.amountIn);
        if (credit != d.amountIn) revert SettlementFailed();

        IBalancerV3Vault(msg.sender).sendTo(IERC20(d.tokenOut), executor, amtOut);
        return "";
    }
}
