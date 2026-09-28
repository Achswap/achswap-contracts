// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

interface IPermit2Sponsored {
    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    function permitTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes calldata signature
    ) external;

    function transferFrom(address from, address to, uint160 amount, address token) external;
}

/**
 * @title AchSponsoredExecutor
 * @notice Generic gasless sponsorship executor for manually whitelisted external contracts.
 * @dev Scope: GASLESS ONLY. This contract never touches the aggregator execution logic
 *      and must adapt around existing routers/contracts without modifying them.
 *
 *      Security model:
 *      - Every security-critical value is bound in the user's EIP-712 signature:
 *        user, tokenIn, amountIn, target, spender, tokenOut, minAmountOut,
 *        recipient, nonce, deadline, value, calldata hash, permit nonce/deadline,
 *        plus EIP-712 chainId and verifying contract (this executor).
 *      - An approved relayer may ONLY pay gas and submit the transaction. It cannot
 *        choose or alter any execution parameter. A stolen relayer key can burn the
 *        relayer's own native balance on spam but cannot move user funds.
 *      - Permit2 pulls are constructed internally from the signed request
 *        (token + amount fixed by the signature). The relayer cannot substitute a
 *        different permit. Exact-amount pull only; unlimited allowances are never
 *        spent beyond the signed amountIn.
 *      - Approvals are exact-amount, to a separately whitelisted spender, and are
 *        reset to zero after the external call.
 *      - No delegatecall. The external call is a plain `call` to a whitelisted
 *        target with user-authorized calldata and value.
 *      - Output minimum is enforced on the recipient's actual balance increase,
 *        so taxed outputs, shortfalls, or misdirected sends revert.
 *      - Arc USDC: `USDC_NATIVE` (0x3600..) is a Permit2-native marker for the
 *        6-decimal canonical interface. Pulling it delivers 18-decimal raw native
 *        (`amountIn * USDC_SCALE`). Two settlement modes, chosen by `spender`:
 *        spender == 0 forwards the full native value to the target (aggregator
 *        style); spender != 0 (whitelisted) approves the 6-decimal units for an
 *        allowance-pulling router with zero call value (Kyber/LI.FI style).
 *        It is never valid as tokenOut. Raw native input is `address(0)`.
 */
contract AchSponsoredExecutor is Ownable, ReentrancyGuard, Pausable, EIP712 {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    struct PermitData {
        uint256 nonce;
        uint256 deadline;
        bytes signature;
    }

    struct SponsoredCall {
        address user;
        address tokenIn;
        uint256 amountIn;
        address target;
        address spender;
        address tokenOut;
        uint256 minAmountOut;
        address recipient;
        uint256 nonce;
        uint256 deadline;
        uint256 value;
        bytes callData;
    }

    IPermit2Sponsored public immutable PERMIT2;

    /// @notice Arc canonical native-USDC ERC20 marker (6 decimals). Not an ERC20.
    address public constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    /// @notice Fixed conversion: 1 unit of 6-decimal canonical USDC = 1e12 wei of raw native.
    uint256 public constant USDC_SCALE = 1e12;

    EnumerableSet.AddressSet private _allowedTokens;
    EnumerableSet.AddressSet private _allowedTargets;
    EnumerableSet.AddressSet private _allowedSpenders;
    EnumerableSet.AddressSet private _allowedRelayers;

    /// @notice When true (default), only allowlisted relayers may submit.
    bool public relayerEnforcement = true;

    mapping(address => mapping(uint256 => bool)) public usedNonces;

    bytes32 private constant SPONSORED_CALL_TYPEHASH = keccak256(
        "SponsoredCall(address user,address tokenIn,uint256 amountIn,address target,address spender,address tokenOut,uint256 minAmountOut,address recipient,uint256 nonce,uint256 deadline,uint256 value,bytes32 callDataHash,uint256 permitNonce,uint256 permitDeadline)"
    );

    event GaslessTokenAdded(address indexed token);
    event GaslessTokenRemoved(address indexed token);
    event ExecutionTargetAdded(address indexed target);
    event ExecutionTargetRemoved(address indexed target);
    event ApprovalTargetAdded(address indexed spender);
    event ApprovalTargetRemoved(address indexed spender);
    event RelayerAdded(address indexed relayer);
    event RelayerRemoved(address indexed relayer);
    event RelayerEnforcementUpdated(bool enabled);
    event SponsoredExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 netOut,
        address recipient,
        address target
    );

    error ZeroAmount();
    error ZeroAddress();
    error DeadlineExpired();
    error BadSignature();
    error NonceUsed();
    error TokenNotAllowed();
    error TargetNotAllowed();
    error SpenderNotAllowed();
    error RelayerNotAllowed();
    error BadValue();
    error InvalidRecipient();
    error SameToken();
    error SelfCall();
    error InvalidOutputToken();
    error NativeSpenderForbidden();
    error TaxedInputUnsupported();
    error MinimumOutputNotMet();
    error ExternalCallFailed(bytes returnData);
    error NativeTransferFailed();
    error InvalidDependency();

    constructor(address permit2_) Ownable(msg.sender) EIP712("AchSponsoredExecutor", "1") {
        if (permit2_ == address(0) || permit2_.code.length == 0) revert InvalidDependency();
        PERMIT2 = IPermit2Sponsored(permit2_);
    }

    /* ── Owner / Safe configuration (relayer can never call these) ── */

    function addGaslessToken(address token) external onlyOwner {
        // address(0) (raw native) and USDC_NATIVE are valid entries when the
        // owner wants those input paths enabled. Everything else must be an ERC20.
        if (!_allowedTokens.add(token)) revert TokenNotAllowed();
        emit GaslessTokenAdded(token);
    }

    function removeGaslessToken(address token) external onlyOwner {
        if (!_allowedTokens.remove(token)) revert TokenNotAllowed();
        emit GaslessTokenRemoved(token);
    }

    function addTarget(address target) external onlyOwner {
        if (target == address(0) || target == address(this)) revert TargetNotAllowed();
        if (!_allowedTargets.add(target)) revert TargetNotAllowed();
        emit ExecutionTargetAdded(target);
    }

    function removeTarget(address target) external onlyOwner {
        if (!_allowedTargets.remove(target)) revert TargetNotAllowed();
        emit ExecutionTargetRemoved(target);
    }

    function addApprovalTarget(address spender) external onlyOwner {
        if (spender == address(0) || spender == address(this)) revert SpenderNotAllowed();
        if (!_allowedSpenders.add(spender)) revert SpenderNotAllowed();
        emit ApprovalTargetAdded(spender);
    }

    function removeApprovalTarget(address spender) external onlyOwner {
        if (!_allowedSpenders.remove(spender)) revert SpenderNotAllowed();
        emit ApprovalTargetRemoved(spender);
    }

    function addRelayer(address relayer) external onlyOwner {
        if (relayer == address(0)) revert RelayerNotAllowed();
        if (!_allowedRelayers.add(relayer)) revert RelayerNotAllowed();
        emit RelayerAdded(relayer);
    }

    function removeRelayer(address relayer) external onlyOwner {
        if (!_allowedRelayers.remove(relayer)) revert RelayerNotAllowed();
        emit RelayerRemoved(relayer);
    }

    function setRelayerEnforcement(bool enabled) external onlyOwner {
        relayerEnforcement = enabled;
        emit RelayerEnforcementUpdated(enabled);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Recover dust accidentally sent to this contract. In-flight user funds
    ///         are never stranded (failure reverts the whole tx), so this only
    ///         touches leftovers. Owner is expected to be a Safe.
    function rescueTokens(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    function rescueETH() external onlyOwner {
        (bool sent,) = owner().call{value: address(this).balance}("");
        if (!sent) revert NativeTransferFailed();
    }

    /* ── Views ── */

    function isGaslessToken(address token) external view returns (bool) {
        return _allowedTokens.contains(token);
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

    function getGaslessTokens() external view returns (address[] memory) {
        return _allowedTokens.values();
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

    function hashSponsoredCall(
        SponsoredCall calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) external view returns (bytes32) {
        return _hashSponsoredCall(request, permitNonce, permitDeadline);
    }

    /* ── Core execution ── */

    function execute(
        SponsoredCall calldata request,
        PermitData calldata permit,
        bytes calldata requestSignature
    ) external payable nonReentrant whenNotPaused returns (uint256 netOut) {
        if (relayerEnforcement && !_allowedRelayers.contains(msg.sender)) revert RelayerNotAllowed();
        _verify(request, permit.nonce, permit.deadline, requestSignature);
        usedNonces[request.user][request.nonce] = true;

        bool nativeInput = request.tokenIn == USDC_NATIVE || request.tokenIn == address(0);
        bool nativeOutput = request.tokenOut == address(0);

        // Baselines are taken BEFORE the Permit2 pull so leftover accounting is exact.
        uint256 inputBaseline;
        uint256 executorNativeBaseline = address(this).balance;
        if (!nativeInput) {
            inputBaseline = IERC20(request.tokenIn).balanceOf(address(this));
        } else if (request.tokenIn == address(0)) {
            // msg.value is part of this.balance already; exclude it for the baseline.
            executorNativeBaseline -= msg.value;
            inputBaseline = 0; // native input accounting uses native balances below
        }

        uint256 recipientErc20Baseline;
        uint256 recipientNativeBaseline;
        if (nativeOutput) {
            recipientNativeBaseline = request.recipient.balance;
        } else {
            recipientErc20Baseline = IERC20(request.tokenOut).balanceOf(request.recipient);
        }
        uint256 executorOutputBaseline;
        if (!nativeOutput) {
            executorOutputBaseline = IERC20(request.tokenOut).balanceOf(address(this));
        } else {
            // Pre-input native baseline (msg.value already excluded for raw
            // native; Permit2 pull not yet received for USDC_NATIVE).
            executorOutputBaseline = executorNativeBaseline;
        }

        // 1. Pull only the authorized input amount.
        if (request.tokenIn == USDC_NATIVE) {
            uint256 nativeAmount = request.amountIn * USDC_SCALE;
            _pullViaPermit2(USDC_NATIVE, request.amountIn, permit.nonce, permit.deadline, request.user, permit.signature);
            // The Permit2 pull must have delivered exactly the scaled native amount.
            if (address(this).balance < executorNativeBaseline + nativeAmount) revert TaxedInputUnsupported();
        } else if (request.tokenIn == address(0)) {
            // Funds come from the submitting relayer's msg.value; the user's
            // signature still binds amount, target, calldata, and recipient.
        } else {
            uint256 received = _pullViaPermit2(
                request.tokenIn, request.amountIn, permit.nonce, permit.deadline, request.user, permit.signature
            );
            // Strict exact-input: taxed/deflationary inputs revert rather than
            // silently executing on a smaller amount.
            if (received != request.amountIn) revert TaxedInputUnsupported();
        }

        // 2. Approve the whitelisted spender for the exact input amount.
        // Covers plain ERC20s and the USDC_NATIVE allowance mode alike;
        // the native-forward USDC mode and raw-native inputs set no approval.
        bool needsApproval = request.spender != address(0);
        if (needsApproval) {
            IERC20(request.tokenIn).forceApprove(request.spender, request.amountIn);
        }

        // 3. Call the whitelisted target with the authorized calldata and value.
        (bool ok, bytes memory ret) = request.target.call{value: request.value}(request.callData);
        if (!ok) revert ExternalCallFailed(ret);

        // 4. Reset temporary approval where appropriate (always, when set).
        if (needsApproval) {
            IERC20(request.tokenIn).forceApprove(request.spender, 0);
        }

        // 5. Refund leftover INPUT to the user (not the recipient).
        if (request.tokenIn == USDC_NATIVE) {
            // Input and native-output share one currency when tokenOut is native.
            // In that case everything remaining is output for the recipient.
            if (!nativeOutput) {
                uint256 leftover = address(this).balance - executorNativeBaseline;
                // executorNativeBaseline excludes nothing here (msg.value==0);
                // after the call, any native left is unused input.
                // But if output is ERC20, target must not have sent native;
                // leftover is purely unused input.
                if (leftover > 0) _sendNative(request.user, leftover);
            }
        } else if (request.tokenIn == address(0)) {
            if (!nativeOutput) {
                uint256 leftover = address(this).balance - executorNativeBaseline;
                if (leftover > 0) _sendNative(request.user, leftover);
            }
            // else: input+output share native; handled as output below.
        } else {
            uint256 leftover = IERC20(request.tokenIn).balanceOf(address(this)) - inputBaseline;
            if (leftover > 0) IERC20(request.tokenIn).safeTransfer(request.user, leftover);
        }

        // 6. Sweep executor-held OUTPUT to the recipient, then enforce the minimum
        //    on the recipient's actual balance increase (covers taxed outputs).
        if (nativeOutput) {
            // Only the increase above the pre-input baseline is output; this
            // avoids sweeping unrelated pre-existing dust to the recipient.
            uint256 heldNative = address(this).balance - executorOutputBaseline;
            // Anything still held is output for the recipient:
            // - ERC20 input: executor holds no input native, so all held is output.
            // - Native input + native output: input and output are one pool;
            //   forwarding everything held is the only consistent settlement.
            if (heldNative > 0) _sendNative(request.recipient, heldNative);
            netOut = request.recipient.balance - recipientNativeBaseline;
            if (netOut < request.minAmountOut) revert MinimumOutputNotMet();
        } else {
            uint256 executorHeld = IERC20(request.tokenOut).balanceOf(address(this)) - executorOutputBaseline;
            if (executorHeld > 0) IERC20(request.tokenOut).safeTransfer(request.recipient, executorHeld);
            netOut = IERC20(request.tokenOut).balanceOf(request.recipient) - recipientErc20Baseline;
            if (netOut < request.minAmountOut) revert MinimumOutputNotMet();
        }

        emit SponsoredExecuted(
            request.user,
            request.tokenIn,
            request.tokenOut,
            request.amountIn,
            netOut,
            request.recipient,
            request.target
        );
    }

    /* ── Internal ── */

    function _verify(
        SponsoredCall calldata request,
        uint256 permitNonce,
        uint256 permitDeadline,
        bytes calldata signature
    ) internal view {
        if (request.amountIn == 0 || request.minAmountOut == 0) revert ZeroAmount();
        if (request.user == address(0)) revert ZeroAddress();
        if (request.deadline < block.timestamp || permitDeadline < block.timestamp) revert DeadlineExpired();
        if (request.recipient == address(0) || request.recipient == address(this)) revert InvalidRecipient();
        if (request.tokenIn == request.tokenOut) revert SameToken();
        if (request.tokenOut == USDC_NATIVE) revert InvalidOutputToken();
        if (request.target == address(0) || request.target == address(this)) revert TargetNotAllowed();
        if (!_allowedTokens.contains(request.tokenIn)) revert TokenNotAllowed();
        if (!_allowedTargets.contains(request.target)) revert TargetNotAllowed();
        if (request.spender == address(this)) revert SpenderNotAllowed();
        if (request.spender != address(0) && !_allowedSpenders.contains(request.spender)) revert SpenderNotAllowed();
        if (usedNonces[request.user][request.nonce]) revert NonceUsed();

        if (request.tokenIn == USDC_NATIVE) {
            if (msg.value != 0) revert BadValue();
            if (request.spender == address(0)) {
                // Native-forward mode (aggregator style): amountIn is
                // 6-decimal units; value must be the exact 18-decimal
                // equivalent forwarded to a router that takes native value.
                if (request.value != request.amountIn * USDC_SCALE) revert BadValue();
            } else {
                // ERC20-allowance mode (Kyber/LI.FI style): the router pulls
                // 0x3600 units by allowance from the unified balance (spender
                // is separately whitelisted and approved generically below),
                // so no native value may ride along with the call.
                if (request.value != 0) revert BadValue();
            }
            if (request.callData.length == 0) revert BadValue();
        } else if (request.tokenIn == address(0)) {
            if (msg.value != request.amountIn || request.value != request.amountIn) revert BadValue();
            if (request.spender != address(0)) revert NativeSpenderForbidden();
            if (request.callData.length == 0) revert BadValue();
        } else {
            if (msg.value != 0 || request.value != 0) revert BadValue();
            if (request.callData.length == 0) revert BadValue();
        }

        if (ECDSA.recover(_hashSponsoredCall(request, permitNonce, permitDeadline), signature) != request.user) {
            revert BadSignature();
        }
    }

    function _hashSponsoredCall(
        SponsoredCall calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) internal view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    SPONSORED_CALL_TYPEHASH,
                    request.user,
                    request.tokenIn,
                    request.amountIn,
                    request.target,
                    request.spender,
                    request.tokenOut,
                    request.minAmountOut,
                    request.recipient,
                    request.nonce,
                    request.deadline,
                    request.value,
                    keccak256(request.callData),
                    permitNonce,
                    permitDeadline
                )
            )
        );
    }

    /// @dev Pulls exactly `amount` of `token` from `tokenOwner` to this contract
    ///      via Permit2. When `sig` is empty, falls back to a pre-approved
    ///      Permit2 allowance (`transferFrom`), still capped at `amount`.
    ///      Returns the measured balance increase (callers enforce exactness).
    function _pullViaPermit2(
        address token,
        uint256 amount,
        uint256 nonce,
        uint256 deadline,
        address tokenOwner,
        bytes calldata sig
    ) internal returns (uint256 received) {
        uint256 beforeBalance = token == USDC_NATIVE
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));

        if (sig.length == 0) {
            if (amount > type(uint160).max) revert ZeroAmount();
            PERMIT2.transferFrom(tokenOwner, address(this), uint160(amount), token);
        } else {
            PERMIT2.permitTransferFrom(
                IPermit2Sponsored.PermitTransferFrom({
                    permitted: IPermit2Sponsored.TokenPermissions({token: token, amount: amount}),
                    nonce: nonce,
                    deadline: deadline
                }),
                IPermit2Sponsored.SignatureTransferDetails({to: address(this), requestedAmount: amount}),
                tokenOwner,
                sig
            );
        }

        uint256 afterBalance = token == USDC_NATIVE
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
        received = afterBalance - beforeBalance;
        if (received == 0) revert ZeroAmount();
    }

    function _sendNative(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert NativeTransferFailed();
    }

    receive() external payable {}
}
