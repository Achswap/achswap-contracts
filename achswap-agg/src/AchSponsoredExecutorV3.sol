// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

/// @dev The subset of Uniswap Permit2's ISignatureTransfer this executor uses.
interface IPermit2Witness {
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

    function permitWitnessTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external;

    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

/**
 * @title AchSponsoredExecutorV3
 * @notice Gasless sponsorship with ONE user signature per swap.
 * @dev The user signs a single Permit2 `PermitWitnessTransferFrom` whose
 *      witness is the swap itself (`SponsoredSwap`). Permit2 verifies, in one
 *      signature: token, amount, spender (= this executor), nonce, deadline,
 *      chain (Permit2 domain) and the witness hash. The executor recomputes
 *      the witness from the submitted order, so any field a relayer changes
 *      produces a different witness and Permit2 rejects the signature.
 *
 *      Differences from v2:
 *      - One signature instead of two; replay protection is Permit2's
 *        unordered nonce (consumed atomically). A user cancels a signed swap
 *        with Permit2.invalidateUnorderedNonces.
 *      - No standing-allowance (empty signature) path.
 *      - No raw native input (address(0)); `execute` is not payable, so a
 *        relayer can never fund a swap with its own native balance.
 *      - Output tokens are allowlisted, so the minimum-output check always
 *        reads the balance of a token the owner vetted.
 *
 *      Kept from v2: owner-curated input/target/spender/relayer allowlists,
 *      exact-amount approvals reset to zero, no delegatecall, reentrancy
 *      guard, pause, minimum output measured on the recipient's actual
 *      balance increase, unused input refunded to the user, and both Arc
 *      USDC modes (native-forward with spender 0, allowance with a spender).
 */
contract AchSponsoredExecutorV3 is Ownable, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    /// @notice Everything the relayer submits. `user`, `tokenIn`, `amountIn`,
    ///         `nonce` and `deadline` are bound by the Permit2 message itself;
    ///         the rest is bound through the witness.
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

    IPermit2Witness public immutable PERMIT2;

    /// @notice Arc canonical native-USDC ERC20 marker (6 decimals).
    address public constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    /// @notice 1 unit of 6-decimal canonical USDC = 1e12 wei of raw native.
    uint256 public constant USDC_SCALE = 1e12;

    /// @notice EIP-712 type of the witness struct.
    string public constant WITNESS_TYPE =
        "SponsoredSwap(address target,address spender,address tokenOut,uint256 minAmountOut,address recipient,uint256 value,bytes32 callDataHash)";
    bytes32 public constant WITNESS_TYPEHASH = keccak256(bytes(WITNESS_TYPE));

    /// @notice The tail Permit2 appends to its
    ///         "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,"
    ///         stub. Referenced struct types follow in alphabetical order, as EIP-712 requires.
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
    EnumerableSet.AddressSet private _allowedOutputs;
    EnumerableSet.AddressSet private _allowedTargets;
    EnumerableSet.AddressSet private _allowedSpenders;
    EnumerableSet.AddressSet private _allowedRelayers;

    /// @notice When true (default), only allowlisted relayers may submit.
    bool public relayerEnforcement = true;

    event InputTokenAdded(address indexed token);
    event InputTokenRemoved(address indexed token);
    event OutputTokenAdded(address indexed token);
    event OutputTokenRemoved(address indexed token);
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
        address target,
        uint256 nonce
    );

    error ZeroAmount();
    error ZeroAddress();
    error DeadlineExpired();
    error TokenNotAllowed();
    error OutputTokenNotAllowed();
    error TargetNotAllowed();
    error SpenderNotAllowed();
    error RelayerNotAllowed();
    error BadValue();
    error EmptyCallData();
    error InvalidRecipient();
    error SameToken();
    error TaxedInputUnsupported();
    error MinimumOutputNotMet();
    error ExternalCallFailed(bytes returnData);
    error NativeTransferFailed();
    error InvalidDependency();

    constructor(address permit2_) Ownable(msg.sender) {
        if (permit2_ == address(0) || permit2_.code.length == 0) revert InvalidDependency();
        PERMIT2 = IPermit2Witness(permit2_);
    }

    /* ── Owner / Safe configuration (relayer can never call these) ── */

    /// @notice Input tokens: ERC20s pulled through Permit2, or USDC_NATIVE.
    function addInputToken(address token) external onlyOwner {
        if (token == address(0)) revert TokenNotAllowed();
        if (!_allowedInputs.add(token)) revert TokenNotAllowed();
        emit InputTokenAdded(token);
    }

    function removeInputToken(address token) external onlyOwner {
        if (!_allowedInputs.remove(token)) revert TokenNotAllowed();
        emit InputTokenRemoved(token);
    }

    /// @notice Output tokens: ERC20s, or address(0) for native USDC output.
    ///         USDC_NATIVE is never an output (native output is address(0)).
    function addOutputToken(address token) external onlyOwner {
        if (token == USDC_NATIVE) revert OutputTokenNotAllowed();
        if (!_allowedOutputs.add(token)) revert OutputTokenNotAllowed();
        emit OutputTokenAdded(token);
    }

    function removeOutputToken(address token) external onlyOwner {
        if (!_allowedOutputs.remove(token)) revert OutputTokenNotAllowed();
        emit OutputTokenRemoved(token);
    }

    function addTarget(address target) external onlyOwner {
        if (target == address(0) || target == address(this) || target == address(PERMIT2)) revert TargetNotAllowed();
        if (!_allowedTargets.add(target)) revert TargetNotAllowed();
        emit ExecutionTargetAdded(target);
    }

    function removeTarget(address target) external onlyOwner {
        if (!_allowedTargets.remove(target)) revert TargetNotAllowed();
        emit ExecutionTargetRemoved(target);
    }

    function addApprovalTarget(address spender) external onlyOwner {
        if (spender == address(0) || spender == address(this) || spender == address(PERMIT2)) {
            revert SpenderNotAllowed();
        }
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

    /// @notice Recover dust sent here by mistake. In-flight user funds are never
    ///         held between transactions (a failed swap reverts entirely).
    function rescueTokens(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    function rescueETH() external onlyOwner {
        (bool sent,) = owner().call{value: address(this).balance}("");
        if (!sent) revert NativeTransferFailed();
    }

    /* ── Views ── */

    function isInputToken(address token) external view returns (bool) {
        return _allowedInputs.contains(token);
    }

    function isOutputToken(address token) external view returns (bool) {
        return _allowedOutputs.contains(token);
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

    function getOutputTokens() external view returns (address[] memory) {
        return _allowedOutputs.values();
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

    /// @notice The exact digest the user's wallet signs (Permit2 domain).
    ///         Off-chain signers and the relay can compare against this.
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

    /// @notice Execute a user-signed swap. Not payable: funds only ever come
    ///         from the user through Permit2.
    function execute(Order calldata order, bytes calldata signature)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 netOut)
    {
        if (relayerEnforcement && !_allowedRelayers.contains(msg.sender)) revert RelayerNotAllowed();
        _validate(order);

        bool usdcInput = order.tokenIn == USDC_NATIVE;
        bool nativeOutput = order.tokenOut == address(0);

        // Baselines before the pull, so every delta below is this swap's alone.
        uint256 inputBefore = usdcInput ? address(this).balance : IERC20(order.tokenIn).balanceOf(address(this));
        uint256 outputBefore =
            nativeOutput ? address(this).balance : IERC20(order.tokenOut).balanceOf(address(this));
        uint256 recipientBefore =
            nativeOutput ? order.recipient.balance : IERC20(order.tokenOut).balanceOf(order.recipient);

        // 1. Pull exactly amountIn. Permit2 verifies the one signature over
        //    token, amount, this spender, nonce, deadline and the witness.
        PERMIT2.permitWitnessTransferFrom(
            IPermit2Witness.PermitTransferFrom({
                permitted: IPermit2Witness.TokenPermissions({token: order.tokenIn, amount: order.amountIn}),
                nonce: order.nonce,
                deadline: order.deadline
            }),
            IPermit2Witness.SignatureTransferDetails({to: address(this), requestedAmount: order.amountIn}),
            order.user,
            witnessHash(order),
            WITNESS_TYPE_STRING,
            signature
        );
        {
            uint256 inputAfterPull =
                usdcInput ? address(this).balance : IERC20(order.tokenIn).balanceOf(address(this));
            uint256 expected = usdcInput ? order.amountIn * USDC_SCALE : order.amountIn;
            // Strict exact-input: taxed or short deliveries revert.
            if (inputAfterPull - inputBefore != expected) revert TaxedInputUnsupported();
        }

        // 2. Exact-amount approval to the allowlisted spender (ERC20 inputs and
        //    the USDC allowance mode). Native-forward USDC sets none.
        if (order.spender != address(0)) {
            IERC20(order.tokenIn).forceApprove(order.spender, order.amountIn);
        }

        // 3. Plain call to the allowlisted target with the signed calldata/value.
        (bool ok, bytes memory ret) = order.target.call{value: order.value}(order.callData);
        if (!ok) revert ExternalCallFailed(ret);

        // 4. Reset the temporary approval.
        if (order.spender != address(0)) {
            IERC20(order.tokenIn).forceApprove(order.spender, 0);
        }

        // 5. Refund unused input to the user. Input and output are never the
        //    same asset (see _validate), so this cannot touch output.
        {
            uint256 inputNow = usdcInput ? address(this).balance : IERC20(order.tokenIn).balanceOf(address(this));
            if (inputNow > inputBefore) {
                uint256 leftover = inputNow - inputBefore;
                if (usdcInput) _sendNative(order.user, leftover);
                else IERC20(order.tokenIn).safeTransfer(order.user, leftover);
            }
        }

        // 6. Forward any output the target left here, then enforce the minimum
        //    on the recipient's actual balance increase.
        uint256 outputNow = nativeOutput ? address(this).balance : IERC20(order.tokenOut).balanceOf(address(this));
        if (outputNow > outputBefore) {
            uint256 held = outputNow - outputBefore;
            if (nativeOutput) _sendNative(order.recipient, held);
            else IERC20(order.tokenOut).safeTransfer(order.recipient, held);
        }
        uint256 recipientAfter =
            nativeOutput ? order.recipient.balance : IERC20(order.tokenOut).balanceOf(order.recipient);
        if (recipientAfter < recipientBefore) revert MinimumOutputNotMet();
        netOut = recipientAfter - recipientBefore;
        if (netOut < order.minAmountOut) revert MinimumOutputNotMet();

        emit SponsoredExecuted(
            order.user,
            order.tokenIn,
            order.tokenOut,
            order.amountIn,
            netOut,
            order.recipient,
            order.target,
            order.nonce
        );
    }

    /* ── Internal ── */

    function _validate(Order calldata order) internal view {
        if (order.amountIn == 0 || order.minAmountOut == 0) revert ZeroAmount();
        if (order.user == address(0)) revert ZeroAddress();
        if (order.deadline < block.timestamp) revert DeadlineExpired();
        if (order.recipient == address(0) || order.recipient == address(this)) revert InvalidRecipient();
        if (!_allowedInputs.contains(order.tokenIn)) revert TokenNotAllowed();
        if (!_allowedOutputs.contains(order.tokenOut)) revert OutputTokenNotAllowed();
        // USDC_NATIVE input and native output are the same asset on Arc.
        if (order.tokenIn == order.tokenOut || (order.tokenIn == USDC_NATIVE && order.tokenOut == address(0))) {
            revert SameToken();
        }
        if (!_allowedTargets.contains(order.target)) revert TargetNotAllowed();
        if (order.spender != address(0) && !_allowedSpenders.contains(order.spender)) revert SpenderNotAllowed();
        if (order.callData.length == 0) revert EmptyCallData();

        if (order.tokenIn == USDC_NATIVE && order.spender == address(0)) {
            // Native-forward mode: the pulled native is forwarded in full.
            if (order.value != order.amountIn * USDC_SCALE) revert BadValue();
        } else if (order.value != 0) {
            // ERC20 input, or USDC allowance mode: nothing rides as value.
            revert BadValue();
        }
    }

    function _sendNative(address to, uint256 amount) internal {
        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert NativeTransferFailed();
    }

    receive() external payable {}
}
