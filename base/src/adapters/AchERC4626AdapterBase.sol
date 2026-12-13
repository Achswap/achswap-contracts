// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {RouteAdapterBase} from "./RouteAdapterBase.sol";

/// @title AchERC4626AdapterBase (Adapter ID 20)
/// @notice Safe-allowlisted ERC-4626 deposit/redeem routing adapter for Base Mainnet.
/// @dev Accepts a compact 20-byte payload (`address vault`). Owner (Safe) manages vault allowlist and
///      per-direction flags via `setVault`; Operator has emergency disable-only access via `disableVault`.
contract AchERC4626AdapterBase is RouteAdapterBase, Ownable2Step {
    using SafeERC20 for IERC20;

    bytes32 private constant CTX_SWAP = keccak256("achswap.base.erc4626.ctx.swap");

    struct VaultConfig {
        address asset;
        bool allowDeposit;
        bool allowRedeem;
    }

    struct VaultSpec {
        address vault;
        bool allowDeposit;
        bool allowRedeem;
    }

    mapping(address => VaultConfig) public vaultConfigs;
    address public operator;

    event VaultConfigured(address indexed vault, address indexed asset, bool allowDeposit, bool allowRedeem);
    event VaultDisabled(address indexed vault, address indexed caller);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);

    error Unauthorized();
    error InvalidDependency();
    error OwnershipRequired();
    error InvalidVault();
    error DuplicateVault();
    error InvalidAsset();
    error UnknownVault();
    error ActiveSwap();
    error InvalidAmount();
    error InvalidTokens();
    error InvalidPayload();
    error DepositDisabled();
    error RedeemDisabled();
    error ZeroOutput();
    error LeftoverInput();

    constructor(
        address executor_,
        address initialOwner_,
        address initialOperator_,
        VaultSpec[] memory initialVaults
    ) RouteAdapterBase(executor_) Ownable(initialOwner_) {
        if (
            initialOwner_ == address(0) || initialOwner_ == address(this) || initialOwner_ == executor_
                || initialOperator_ == address(this) || initialOperator_ == executor_
        ) revert InvalidDependency();

        if (initialOperator_ != address(0)) {
            operator = initialOperator_;
            emit OperatorUpdated(address(0), initialOperator_);
        }

        uint256 len = initialVaults.length;
        for (uint256 i; i < len; ++i) {
            VaultSpec memory spec = initialVaults[i];
            address vault = spec.vault;
            if (vault == address(0) || vault.code.length == 0 || vault == executor_ || vault == address(this)) {
                revert InvalidVault();
            }
            if (vaultConfigs[vault].asset != address(0)) revert DuplicateVault();

            address asset = IERC4626(vault).asset();
            if (
                asset == address(0) || asset == vault || asset == executor_ || asset == address(this)
                    || asset.code.length == 0
            ) revert InvalidAsset();

            vaultConfigs[vault] = VaultConfig({
                asset: asset,
                allowDeposit: spec.allowDeposit,
                allowRedeem: spec.allowRedeem
            });
            emit VaultConfigured(vault, asset, spec.allowDeposit, spec.allowRedeem);
        }
    }

    function setVault(address vault, bool allowDeposit, bool allowRedeem) external onlyOwner {
        if (vault == address(0) || vault == executor || vault == address(this)) revert InvalidVault();

        if (allowDeposit || allowRedeem) {
            if (vault.code.length == 0) revert InvalidVault();
            address asset = IERC4626(vault).asset();
            if (
                asset == address(0) || asset == vault || asset == executor || asset == address(this)
                    || asset.code.length == 0
            ) revert InvalidAsset();

            vaultConfigs[vault] = VaultConfig({
                asset: asset,
                allowDeposit: allowDeposit,
                allowRedeem: allowRedeem
            });
            emit VaultConfigured(vault, asset, allowDeposit, allowRedeem);
        } else {
            VaultConfig storage cfg = vaultConfigs[vault];
            address asset = cfg.asset;
            if (asset == address(0)) {
                if (vault.code.length == 0) revert InvalidVault();
                asset = IERC4626(vault).asset();
                if (
                    asset == address(0) || asset == vault || asset == executor || asset == address(this)
                        || asset.code.length == 0
                ) revert InvalidAsset();
                cfg.asset = asset;
            }
            cfg.allowDeposit = false;
            cfg.allowRedeem = false;
            emit VaultConfigured(vault, asset, false, false);
        }
    }

    function disableVault(address vault) external {
        if (msg.sender != owner()) {
            if (operator == address(0) || msg.sender != operator) revert Unauthorized();
        }
        VaultConfig storage cfg = vaultConfigs[vault];
        address asset = cfg.asset;
        if (asset == address(0)) revert UnknownVault();

        cfg.allowDeposit = false;
        cfg.allowRedeem = false;
        emit VaultDisabled(vault, msg.sender);
        emit VaultConfigured(vault, asset, false, false);
    }

    function setOperator(address newOperator) external onlyOwner {
        if (newOperator == address(this) || newOperator == executor) revert InvalidDependency();
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRequired();
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external onlyExecutor {
        if (_tload(CTX_SWAP) != 0) revert ActiveSwap();
        if (amountIn == 0) revert InvalidAmount();
        if (tokenIn == address(0) || tokenOut == address(0) || tokenIn == tokenOut) revert InvalidTokens();
        if (data.length != 20) revert InvalidPayload();

        address vault = address(bytes20(data[:20]));
        VaultConfig memory cfg = vaultConfigs[vault];
        if (cfg.asset == address(0)) revert UnknownVault();

        _tstore(CTX_SWAP, 1);

        if (tokenIn == cfg.asset && tokenOut == vault) {
            if (!cfg.allowDeposit) revert DepositDisabled();

            uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
            uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);
            _pay(tokenIn, address(this), amountIn);
            IERC20(tokenIn).forceApprove(vault, amountIn);

            uint256 shares = IERC4626(vault).deposit(amountIn, executor);

            IERC20(tokenIn).forceApprove(vault, 0);
            if (shares == 0 || IERC20(tokenOut).balanceOf(executor) <= beforeOut) revert ZeroOutput();
            if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();
        } else if (tokenIn == vault && tokenOut == cfg.asset) {
            if (!cfg.allowRedeem) revert RedeemDisabled();

            uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
            uint256 beforeOut = IERC20(tokenOut).balanceOf(executor);
            _pay(tokenIn, address(this), amountIn);

            uint256 assets = IERC4626(vault).redeem(amountIn, executor, address(this));

            if (assets == 0 || IERC20(tokenOut).balanceOf(executor) <= beforeOut) revert ZeroOutput();
            if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn) revert LeftoverInput();
        } else {
            revert InvalidTokens();
        }

        _tstore(CTX_SWAP, 0);
    }
}
