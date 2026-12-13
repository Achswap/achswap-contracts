// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {IPermit2WitnessV3} from "./interfaces/IPermit2WitnessV3.sol";

/// @notice Circle FiatTokenV2.2 EIP-1271 compatible permit overload (`bytes signature`).
interface IERC20PermitBytes {
    function permit(address owner, address spender, uint256 value, uint256 deadline, bytes calldata signature) external;
}

/**
 * @title AchSponsoredExecutorV5
 * @notice Arc Mainnet (5042) truly-gasless swap executor supporting:
 *         1) `execute(order, signature)` — 1-signature Permit2 witness swap when Permit2 allowance already exists.
 *         2) `executeWithPermit(order, signature, permitSignature)` — 0-approval-tx, 0-gas-required atomic
 *            exact-amount EIP-2612 `permit` + Permit2 witness swap.
 *
 *         Security invariants:
 *         - Atomic 1-tx constructor wiring: allowlists and relayers are populated at deployment with zero
 *           unsealed bootstrap window. All additive governance and `unpause()` are strictly `onlyOwner` (Safe)
 *           from block 0; `operator` is containment-only (`pause()`, `remove*`).
 *         - `permit` spender is hardcoded to canonical `PERMIT2` (never caller-supplied).
 *         - `permit` value is hardcoded to exact `order.amountIn` (zero standing/unlimited allowance left after swap).
 *         - `permit` deadline is hardcoded to `order.deadline` (never outlives the swap authorization).
 *         - EOA permit signatures require canonical 65-byte EIP-2 low-s form (`v` in {27, 28}); contract wallets
 *           route to FiatTokenV2.2's EIP-1271 `permit(..., bytes)` overload (with canonical ECDSA fallback for
 *           EIP-7702 EOAs with EIP-1271 delegates on tokens lacking `permit(..., bytes)`).
 *         - `permit` is wrapped in `try/catch` for mempool front-run DoS immunity, followed immediately by an
 *           explicit `allowance(order.user, PERMIT2) >= order.amountIn` invariant check (`PermitFailed()`).
 *         - Whole 6-decimal Arc native USDC payouts/refunds use `USDC_NATIVE.safeTransfer(...)` instead of raw
 *           `.call{value}` to prevent malicious EIP-7702 `receive()` gas-drain bombs.
 *         - `SponsoredExecuted` emits actual `spentIn` (net of any refunded leftover input).
 *         - Safe-first two-step ownership (`Ownable2Step`), EIP-1153 transient reentrancy guard, 512-byte revert
 *           cap, exact balance-delta verification, and disabled `renounceOwnership()`.
 */
contract AchSponsoredExecutorV5 is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    /// @notice Packed into Slot 1 alongside Ownable2Step._pendingOwner (20 + 1 + 1 = 22 bytes).
    bool public paused;
    /// @notice When true (default), only allowlisted relayers may submit.
    bool public relayerEnforcement = true;

    struct Order {
        address user;
        address tokenIn;
        uint256 amountIn;
        uint256 nonce;
        uint256 deadline;
        address target;
        address spender;
        address tokenOut;
        uint256 minAmountOut;
        address recipient;
        uint256 value;
        bytes callData;
    }

    IPermit2WitnessV3 public immutable PERMIT2;

    /// @notice Arc canonical native-USDC ERC20 marker (6 decimals).
    address public constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    /// @notice 1 unit of 6-decimal canonical USDC = 1e12 wei of raw native.
    uint256 public constant USDC_SCALE = 1e12;
    /// @notice Cap returndata copied from failed targets to prevent return-data memory bombs.
    uint256 public constant MAX_REVERT_BYTES = 512;
    /// @notice EIP-2 upper bound on ECDSA `s` value (`secp256k1n / 2`).
    uint256 private constant SECP256K1_HALF_N =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    string public constant WITNESS_TYPE =
        "SponsoredSwap(address target,address spender,address tokenOut,uint256 minAmountOut,address recipient,uint256 value,bytes32 callDataHash)";
    bytes32 public constant WITNESS_TYPEHASH = keccak256(bytes(WITNESS_TYPE));

    string public constant WITNESS_TYPE_STRING =
        "SponsoredSwap witness)SponsoredSwap(address target,address spender,address tokenOut,uint256 minAmountOut,address recipient,uint256 value,bytes32 callDataHash)TokenPermissions(address token,uint256 amount)";

    bytes32 private constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes32 private constant PERMIT_WITNESS_TYPEHASH = keccak256(
        abi.encodePacked(
            "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
            WITNESS_TYPE_STRING
        )
    );

    EnumerableSet.AddressSet private _allowedInputs;
    EnumerableSet.AddressSet private _allowedTargets;
    EnumerableSet.AddressSet private _allowedSpenders;
    EnumerableSet.AddressSet private _allowedRelayers;
    address public operator;

    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event Paused(address account);
    event Unpaused(address account);
    event InputTokenAdded(address indexed token);
    event InputTokenRemoved(address indexed token);
    event ExecutionTargetAdded(address indexed target);
    event ExecutionTargetRemoved(address indexed target);
    event ApprovalTargetAdded(address indexed spender);
    event ApprovalTargetRemoved(address indexed spender);
    event RelayerAdded(address indexed relayer);
    event RelayerRemoved(address indexed relayer);
    event RelayerEnforcementUpdated(bool enabled);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event NativeRescued(address indexed to, uint256 amount);
    event SponsoredExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 netOut,
        address recipient,
        address target,
        uint256 nonce
    );

    error Unauthorized();
    error ZeroAmount();
    error ZeroAddress();
    error OwnershipRequired();
    error DeadlineExpired();
    error TokenNotAllowed();
    error InvalidOutputToken();
    error TargetNotAllowed();
    error SpenderNotAllowed();
    error RelayerNotAllowed();
    error BadValue();
    error EmptyCallData();
    error InvalidUser();
    error InvalidRecipient();
    error SameToken();
    error TaxedInputUnsupported();
    error MinimumOutputNotMet();
    error ExternalCallFailed(bytes returnData);
    error NativeTransferFailed();
    error InvalidDependency();
    error InvalidPermitSignature();
    error PermitFailed();
    error EnforcedPause();
    error ExpectedPause();

    modifier onlyOwnerOrOperator() {
        if (msg.sender != owner() && (operator == address(0) || msg.sender != operator)) revert Unauthorized();
        _;
    }

    constructor(
        address permit2_,
        address initialOwner_,
        address initialOperator_,
        address[] memory initialInputs_,
        address[] memory initialTargets_,
        address[] memory initialSpenders_,
        address[] memory initialRelayers_
    ) Ownable(initialOwner_) {
        if (
            initialOwner_ == address(this) || initialOwner_ == permit2_
                || initialOperator_ == address(this) || initialOperator_ == permit2_
                || permit2_ == address(0) || permit2_ == address(this) || permit2_.code.length == 0
                || initialInputs_.length == 0 || initialTargets_.length == 0 || initialRelayers_.length == 0
        ) {
            revert InvalidDependency();
        }
        PERMIT2 = IPermit2WitnessV3(permit2_);
        operator = initialOperator_;
        if (initialOperator_ != address(0)) {
            emit OperatorUpdated(address(0), initialOperator_);
        }

        for (uint256 i; i < initialInputs_.length; ++i) {
            _addInputToken(initialInputs_[i]);
        }
        for (uint256 i; i < initialTargets_.length; ++i) {
            _addTarget(initialTargets_[i]);
        }
        for (uint256 i; i < initialSpenders_.length; ++i) {
            _addApprovalTarget(initialSpenders_[i]);
        }
        for (uint256 i; i < initialRelayers_.length; ++i) {
            _addRelayer(initialRelayers_[i]);
        }
    }

    /* ── Owner / Safe configuration (additive changes & unpause strictly Safe-only from block 0) ── */

    function setOperator(address newOperator) external onlyOwner {
        if (newOperator == address(this) || newOperator == address(PERMIT2)) {
            revert InvalidDependency();
        }
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRequired();
    }

    /// @notice Input tokens: ERC20s pulled through Permit2 (optionally onboarded via EIP-2612 permit), or `USDC_NATIVE`.
    function addInputToken(address token) external onlyOwner {
        _addInputToken(token);
    }

    function removeInputToken(address token) external onlyOwnerOrOperator {
        if (!_allowedInputs.remove(token)) revert TokenNotAllowed();
        emit InputTokenRemoved(token);
    }

    function addTarget(address target) external onlyOwner {
        _addTarget(target);
    }

    function removeTarget(address target) external onlyOwnerOrOperator {
        if (!_allowedTargets.remove(target)) revert TargetNotAllowed();
        emit ExecutionTargetRemoved(target);
    }

    function addApprovalTarget(address spender) external onlyOwner {
        _addApprovalTarget(spender);
    }

    function removeApprovalTarget(address spender) external onlyOwnerOrOperator {
        if (!_allowedSpenders.remove(spender)) revert SpenderNotAllowed();
        emit ApprovalTargetRemoved(spender);
    }

    function addRelayer(address relayer) external onlyOwner {
        _addRelayer(relayer);
    }

    function removeRelayer(address relayer) external onlyOwnerOrOperator {
        if (!_allowedRelayers.remove(relayer)) revert RelayerNotAllowed();
        emit RelayerRemoved(relayer);
    }

    function setRelayerEnforcement(bool enabled) external onlyOwner {
        relayerEnforcement = enabled;
        emit RelayerEnforcementUpdated(enabled);
    }

    /// @notice Emergency pause callable by Safe owner or containment operator.
    function pause() external onlyOwnerOrOperator {
        if (paused) revert EnforcedPause();
        paused = true;
        emit Paused(msg.sender);
    }

    /// @notice Unpause strictly restricted to `owner()` (Safe multisig).
    function unpause() external onlyOwner {
        if (!paused) revert ExpectedPause();
        paused = false;
        emit Unpaused(msg.sender);
    }

    /// @notice Recover accidental dust sent directly to this executor; always delivers to `owner()` (non-zero).
    function rescueTokens(address token, uint256 amount) external onlyOwner nonReentrant {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        address to = owner();
        IERC20(token).safeTransfer(to, amount);
        emit TokensRescued(token, to, amount);
    }

    function rescueETH() external onlyOwner nonReentrant {
        uint256 balance = address(this).balance;
        if (balance == 0) revert ZeroAmount();
        address to = owner();
        _sendNative(to, balance);
        emit NativeRescued(to, balance);
    }

    /* ── Views ── */

    function isInputToken(address token) external view returns (bool) {
        return _allowedInputs.contains(token);
    }

    function isExecutionTarget(address target) external view returns (bool) {
        return _allowedTargets.contains(target);
    }

    function isApprovalTarget(address spender) external view returns (bool) {
        return _allowedSpenders.contains(spender);
    }

    function isRelayer(address relayer) external view returns (bool) {
        return _allowedRelayers.contains(relayer);
    }

    function getInputTokens() external view returns (address[] memory) {
        return _allowedInputs.values();
    }

    function getExecutionTargets() external view returns (address[] memory) {
        return _allowedTargets.values();
    }

    function getApprovalTargets() external view returns (address[] memory) {
        return _allowedSpenders.values();
    }

    function getRelayers() external view returns (address[] memory) {
        return _allowedRelayers.values();
    }

    /// @notice EIP-712 struct hash of the order's witness.
    function witnessHash(Order calldata order) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                WITNESS_TYPEHASH,
                order.target,
                order.spender,
                order.tokenOut,
                order.minAmountOut,
                order.recipient,
                order.value,
                keccak256(order.callData)
            )
        );
    }

    /// @notice Exact EIP-712 digest signed by the user's wallet under Permit2's domain.
    function signingDigest(Order calldata order) external view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_WITNESS_TYPEHASH,
                keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, order.tokenIn, order.amountIn)),
                address(this),
                order.nonce,
                order.deadline,
                witnessHash(order)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", PERMIT2.DOMAIN_SEPARATOR(), structHash));
    }

    /* ── Core execution ── */

    /// @notice Execute a user-signed swap when Permit2 already has sufficient allowance.
    ///         Non-payable so relayers can never attach native value.
    function execute(Order calldata order, bytes calldata signature)
        external
        nonReentrant
        returns (uint256 netOut)
    {
        if (paused) revert EnforcedPause();
        if (relayerEnforcement && !_allowedRelayers.contains(msg.sender)) revert RelayerNotAllowed();
        _validate(order);
        return _executeValidated(order, signature);
    }

    /// @notice Execute a truly gasless swap with ZERO prior approval transactions.
    ///         Atomically submits an exact-amount (`order.amountIn`), order-deadline-bound EIP-2612
    ///         permit to canonical `PERMIT2`, then pulls and swaps through Permit2 in the same tx,
    ///         leaving zero lingering allowance afterward.
    function executeWithPermit(
        Order calldata order,
        bytes calldata signature,
        bytes calldata permitSignature
    ) external nonReentrant returns (uint256 netOut) {
        if (paused) revert EnforcedPause();
        if (relayerEnforcement && !_allowedRelayers.contains(msg.sender)) revert RelayerNotAllowed();
        _validate(order);
        _applyExactPermit(order, permitSignature);
        return _executeValidated(order, signature);
    }

    /* ── Internal ── */

    function _addInputToken(address token) internal {
        if (
            token == address(0) || token == address(this) || token == address(PERMIT2)
                || (token != USDC_NATIVE && token.code.length == 0)
        ) {
            revert TokenNotAllowed();
        }
        if (!_allowedInputs.add(token)) revert TokenNotAllowed();
        emit InputTokenAdded(token);
    }

    function _addTarget(address target) internal {
        if (target == address(0) || target == address(this) || target == address(PERMIT2) || target.code.length == 0) {
            revert TargetNotAllowed();
        }
        if (!_allowedTargets.add(target)) revert TargetNotAllowed();
        emit ExecutionTargetAdded(target);
    }

    function _addApprovalTarget(address spender) internal {
        if (
            spender == address(0) || spender == address(this) || spender == address(PERMIT2)
                || spender.code.length == 0
        ) {
            revert SpenderNotAllowed();
        }
        if (!_allowedSpenders.add(spender)) revert SpenderNotAllowed();
        emit ApprovalTargetAdded(spender);
    }

    function _addRelayer(address relayer) internal {
        if (relayer == address(0) || relayer == address(this) || relayer == address(PERMIT2)) {
            revert RelayerNotAllowed();
        }
        if (!_allowedRelayers.add(relayer)) revert RelayerNotAllowed();
        emit RelayerAdded(relayer);
    }

    function _applyExactPermit(Order calldata order, bytes calldata permitSignature) internal {
        uint256 len = permitSignature.length;
        if (len == 0) revert InvalidPermitSignature();

        address permit2Addr = address(PERMIT2);

        if (order.user.code.length == 0) {
            (bool ok, uint8 v, bytes32 r, bytes32 s) = _tryParseCanonicalEcdsa(permitSignature);
            if (!ok) revert InvalidPermitSignature();
            // try/catch immunizes against mempool permit front-running DoS.
            try IERC20Permit(order.tokenIn).permit(
                order.user, permit2Addr, order.amountIn, order.deadline, v, r, s
            ) {} catch {}
        } else {
            // Contract wallets (EIP-1271) use FiatTokenV2.2's `bytes signature` permit overload.
            try IERC20PermitBytes(order.tokenIn).permit(
                order.user, permit2Addr, order.amountIn, order.deadline, permitSignature
            ) {} catch {}
            // Fallback for EIP-7702 EOAs with EIP-1271 delegates trading ERC20Permit tokens lacking `permit(..., bytes)`.
            // Non-canonical 65-byte contract signatures (e.g. Safe v=0/1/31) skip this and surface `PermitFailed()`.
            if (len == 65 && IERC20(order.tokenIn).allowance(order.user, permit2Addr) < order.amountIn) {
                (bool ok, uint8 v, bytes32 r, bytes32 s) = _tryParseCanonicalEcdsa(permitSignature);
                if (ok) {
                    try IERC20Permit(order.tokenIn).permit(
                        order.user, permit2Addr, order.amountIn, order.deadline, v, r, s
                    ) {} catch {}
                }
            }
        }

        if (IERC20(order.tokenIn).allowance(order.user, permit2Addr) < order.amountIn) {
            revert PermitFailed();
        }
    }

    function _tryParseCanonicalEcdsa(bytes calldata sig)
        internal
        pure
        returns (bool ok, uint8 v, bytes32 r, bytes32 s)
    {
        if (sig.length != 65) return (false, 0, bytes32(0), bytes32(0));
        assembly ("memory-safe") {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 0x20))
            v := byte(0, calldataload(add(sig.offset, 0x40)))
        }
        if ((v != 27 && v != 28) || uint256(s) > SECP256K1_HALF_N || r == bytes32(0) || s == bytes32(0)) {
            return (false, 0, bytes32(0), bytes32(0));
        }
        return (true, v, r, s);
    }

    function _executeValidated(Order calldata order, bytes calldata signature) internal returns (uint256 netOut) {
        bool usdcInput = order.tokenIn == USDC_NATIVE;
        bool nativeOutput = order.tokenOut == address(0);

        uint256 inputBefore = usdcInput ? address(this).balance : IERC20(order.tokenIn).balanceOf(address(this));
        uint256 outputBefore =
            nativeOutput ? address(this).balance : IERC20(order.tokenOut).balanceOf(address(this));
        uint256 recipientBefore =
            nativeOutput ? order.recipient.balance : IERC20(order.tokenOut).balanceOf(order.recipient);

        PERMIT2.permitWitnessTransferFrom(
            IPermit2WitnessV3.PermitTransferFrom({
                permitted: IPermit2WitnessV3.TokenPermissions({token: order.tokenIn, amount: order.amountIn}),
                nonce: order.nonce,
                deadline: order.deadline
            }),
            IPermit2WitnessV3.SignatureTransferDetails({to: address(this), requestedAmount: order.amountIn}),
            order.user,
            witnessHash(order),
            WITNESS_TYPE_STRING,
            signature
        );

        {
            uint256 inputAfterPull =
                usdcInput ? address(this).balance : IERC20(order.tokenIn).balanceOf(address(this));
            uint256 expected = usdcInput ? order.amountIn * USDC_SCALE : order.amountIn;
            if (inputAfterPull < inputBefore || inputAfterPull - inputBefore != expected) {
                revert TaxedInputUnsupported();
            }
        }

        if (order.spender != address(0)) {
            IERC20(order.tokenIn).forceApprove(order.spender, order.amountIn);
        }

        uint256 ethBefore = (!usdcInput && !nativeOutput) ? address(this).balance : 0;
        {
            bool ok;
            bytes memory ret;
            address target = order.target;
            uint256 val = order.value;
            bytes calldata callData = order.callData;
            assembly ("memory-safe") {
                let ptr := mload(0x40)
                calldatacopy(ptr, callData.offset, callData.length)
                ok := call(gas(), target, val, ptr, callData.length, 0, 0)
                if iszero(ok) {
                    let rlen := returndatasize()
                    if gt(rlen, MAX_REVERT_BYTES) { rlen := MAX_REVERT_BYTES }
                    ret := ptr
                    mstore(ret, rlen)
                    returndatacopy(add(ret, 0x20), 0, rlen)
                    mstore(0x40, add(add(ret, 0x20), and(add(rlen, 0x1f), not(0x1f))))
                }
            }
            if (!ok) revert ExternalCallFailed(ret);
        }

        if (order.spender != address(0)) {
            IERC20(order.tokenIn).forceApprove(order.spender, 0);
        }

        if (!usdcInput && !nativeOutput) {
            uint256 ethNow = address(this).balance;
            if (ethNow > ethBefore) {
                unchecked { _sendUsdcOrNative(order.user, ethNow - ethBefore); }
            }
        }

        uint256 spentIn = order.amountIn;
        {
            uint256 inputNow = usdcInput ? address(this).balance : IERC20(order.tokenIn).balanceOf(address(this));
            if (inputNow > inputBefore) {
                uint256 leftover;
                unchecked { leftover = inputNow - inputBefore; }
                uint256 refundedUnits = usdcInput ? leftover / USDC_SCALE : leftover;
                spentIn = refundedUnits >= spentIn ? 0 : spentIn - refundedUnits;
                if (usdcInput) _sendUsdcOrNative(order.user, leftover);
                else IERC20(order.tokenIn).safeTransfer(order.user, leftover);
            }
        }

        uint256 outputNow = nativeOutput ? address(this).balance : IERC20(order.tokenOut).balanceOf(address(this));
        if (outputNow > outputBefore) {
            uint256 held;
            unchecked { held = outputNow - outputBefore; }
            if (nativeOutput) _sendUsdcOrNative(order.recipient, held);
            else IERC20(order.tokenOut).safeTransfer(order.recipient, held);
        }

        uint256 recipientAfter =
            nativeOutput ? order.recipient.balance : IERC20(order.tokenOut).balanceOf(order.recipient);
        if (recipientAfter < recipientBefore) revert MinimumOutputNotMet();
        unchecked { netOut = recipientAfter - recipientBefore; }
        if (netOut < order.minAmountOut) revert MinimumOutputNotMet();

        emit SponsoredExecuted(
            order.user,
            order.tokenIn,
            order.tokenOut,
            spentIn,
            netOut,
            order.recipient,
            order.target,
            order.nonce
        );
    }

    function _validate(Order calldata order) internal view {
        if (order.amountIn == 0 || order.minAmountOut == 0) revert ZeroAmount();
        if (order.user == address(0)) revert ZeroAddress();
        if (order.user == address(this) || order.user == address(PERMIT2)) revert InvalidUser();
        if (order.deadline < block.timestamp) revert DeadlineExpired();
        if (
            order.recipient == address(0) || order.recipient == address(this)
                || order.recipient == address(PERMIT2)
        ) {
            revert InvalidRecipient();
        }
        if (!_allowedInputs.contains(order.tokenIn)) revert TokenNotAllowed();
        if (order.tokenOut == USDC_NATIVE) revert InvalidOutputToken();
        if (order.tokenIn == order.tokenOut || (order.tokenIn == USDC_NATIVE && order.tokenOut == address(0))) {
            revert SameToken();
        }
        if (!_allowedTargets.contains(order.target)) revert TargetNotAllowed();
        if (order.spender != address(0) && !_allowedSpenders.contains(order.spender)) revert SpenderNotAllowed();
        if (order.callData.length == 0) revert EmptyCallData();

        if (order.tokenIn == USDC_NATIVE && order.amountIn > type(uint256).max / USDC_SCALE) {
            revert BadValue();
        }
        if (order.tokenIn == USDC_NATIVE && order.spender == address(0)) {
            if (order.value != order.amountIn * USDC_SCALE) revert BadValue();
        } else if (order.value != 0) {
            revert BadValue();
        }
    }

    /// @dev On Arc, whole 6-decimal USDC transfers through `0x3600.safeTransfer` credit the unified native USDC
    ///      balance without executing recipient `receive()` (eliminating malicious EIP-7702 `receive()` gas bombs).
    ///      Falls back to raw native transfer for sub-micro-USDC wei dust or non-Arc mock environments.
    function _sendUsdcOrNative(address to, uint256 amountWei) internal {
        if (amountWei % USDC_SCALE == 0 && USDC_NATIVE.code.length != 0) {
            IERC20(USDC_NATIVE).safeTransfer(to, amountWei / USDC_SCALE);
        } else {
            _sendNative(to, amountWei);
        }
    }

    function _sendNative(address to, uint256 amount) internal {
        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert NativeTransferFailed();
    }

    receive() external payable {}
}
