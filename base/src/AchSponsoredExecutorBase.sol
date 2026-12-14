// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {IPermit2WitnessBase} from "./interfaces/IPermit2WitnessBase.sol";

/// @title AchSponsoredExecutorBase
/// @notice Base Mainnet (8453) gasless one-signature swap executor powered by Permit2 witness transfers.
/// @dev Inputs are owner-allowlisted Base ERC-20 tokens pulled via Permit2 (`order.value` MUST be 0).
///      Outputs may be native ETH (`address(0)`) or any ERC-20 token, measured strictly by recipient delta.
contract AchSponsoredExecutorBase is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    uint256 public constant MAX_REVERT_BYTES = 512;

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

    IPermit2WitnessBase public immutable PERMIT2;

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

    // Packed into Slot 1 alongside Ownable2Step._pendingOwner (20 + 1 + 1 = 22 bytes).
    bool public paused;
    bool public relayerEnforcement = true;

    EnumerableSet.AddressSet private _allowedInputs;
    EnumerableSet.AddressSet private _allowedTargets;
    EnumerableSet.AddressSet private _allowedSpenders;
    EnumerableSet.AddressSet private _allowedRelayers;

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

    error EnforcedPause();
    error ExpectedPause();
    error ZeroAmount();
    error ZeroAddress();
    error DeadlineExpired();
    error TokenNotAllowed();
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
    error OwnershipRequired();

    constructor(address initialOwner_, address permit2_) Ownable(initialOwner_) {
        if (
            initialOwner_ == address(0) || initialOwner_ == address(this) || initialOwner_ == permit2_
                || permit2_ == address(0) || permit2_.code.length == 0
        ) revert InvalidDependency();
        PERMIT2 = IPermit2WitnessBase(permit2_);
    }

    // ── Administration ──────────────────────────────────────────────────────────────────────

    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRequired();
    }

    function addInputToken(address token) external onlyOwner {
        if (token == address(0) || token.code.length == 0) revert TokenNotAllowed();
        if (!_allowedInputs.add(token)) revert TokenNotAllowed();
        emit InputTokenAdded(token);
    }

    function removeInputToken(address token) external onlyOwner {
        if (!_allowedInputs.remove(token)) revert TokenNotAllowed();
        emit InputTokenRemoved(token);
    }

    function addTarget(address target) external onlyOwner {
        if (target == address(0) || target == address(this) || target == address(PERMIT2) || target.code.length == 0) {
            revert TargetNotAllowed();
        }
        if (!_allowedTargets.add(target)) revert TargetNotAllowed();
        emit ExecutionTargetAdded(target);
    }

    function removeTarget(address target) external onlyOwner {
        if (!_allowedTargets.remove(target)) revert TargetNotAllowed();
        emit ExecutionTargetRemoved(target);
    }

    function addApprovalTarget(address spender) external onlyOwner {
        if (
            spender == address(0) || spender == address(this) || spender == address(PERMIT2)
                || spender.code.length == 0
        ) {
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
        if (paused) revert EnforcedPause();
        paused = true;
        emit Paused(msg.sender);
    }

    function unpause() external onlyOwner {
        if (!paused) revert ExpectedPause();
        paused = false;
        emit Unpaused(msg.sender);
    }

    /// @notice Recover stray tokens sent by mistake. User funds are never held between transactions.
    function rescueTokens(address token, uint256 amount) external onlyOwner nonReentrant {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0 || IERC20(token).balanceOf(address(this)) == 0) revert ZeroAmount();
        address to = owner();
        IERC20(token).safeTransfer(to, amount);
        emit TokensRescued(token, to, amount);
    }

    function rescueETH() external onlyOwner nonReentrant {
        uint256 bal = address(this).balance;
        if (bal == 0) revert ZeroAmount();
        address to = owner();
        (bool sent,) = to.call{value: bal}("");
        if (!sent) revert NativeTransferFailed();
        emit NativeRescued(to, bal);
    }

    // ── Views ───────────────────────────────────────────────────────────────────────────────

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

    // ── Execution ───────────────────────────────────────────────────────────────────────────

    /// @notice Execute a user-signed gasless swap. Non-payable: all inputs arrive via Permit2 ERC-20 transfer.
    function execute(Order calldata order, bytes calldata signature)
        external
        nonReentrant
        returns (uint256 netOut)
    {
        if (paused) revert EnforcedPause();
        if (relayerEnforcement && !_allowedRelayers.contains(msg.sender)) revert RelayerNotAllowed();
        _validate(order);

        bool nativeOutput = order.tokenOut == address(0);
        uint256 ethBefore = address(this).balance;
        uint256 inputBefore = IERC20(order.tokenIn).balanceOf(address(this));
        uint256 outputBefore = nativeOutput ? ethBefore : IERC20(order.tokenOut).balanceOf(address(this));
        uint256 recipientBefore =
            nativeOutput ? order.recipient.balance : IERC20(order.tokenOut).balanceOf(order.recipient);

        PERMIT2.permitWitnessTransferFrom(
            IPermit2WitnessBase.PermitTransferFrom({
                permitted: IPermit2WitnessBase.TokenPermissions({token: order.tokenIn, amount: order.amountIn}),
                nonce: order.nonce,
                deadline: order.deadline
            }),
            IPermit2WitnessBase.SignatureTransferDetails({to: address(this), requestedAmount: order.amountIn}),
            order.user,
            witnessHash(order),
            WITNESS_TYPE_STRING,
            signature
        );

        if (IERC20(order.tokenIn).balanceOf(address(this)) - inputBefore != order.amountIn) {
            revert TaxedInputUnsupported();
        }

        if (order.spender != address(0)) {
            IERC20(order.tokenIn).forceApprove(order.spender, order.amountIn);
        }

        _callTargetBounded(order.target, order.callData);

        if (order.spender != address(0)) {
            IERC20(order.tokenIn).forceApprove(order.spender, 0);
        }

        uint256 inputNow = IERC20(order.tokenIn).balanceOf(address(this));
        if (inputNow > inputBefore) {
            IERC20(order.tokenIn).safeTransfer(order.user, inputNow - inputBefore);
        }

        uint256 outputNow = nativeOutput ? address(this).balance : IERC20(order.tokenOut).balanceOf(address(this));
        if (outputNow > outputBefore) {
            uint256 held = outputNow - outputBefore;
            if (nativeOutput) {
                (bool sent,) = order.recipient.call{value: held}("");
                if (!sent) revert NativeTransferFailed();
            } else {
                IERC20(order.tokenOut).safeTransfer(order.recipient, held);
            }
        }

        if (!nativeOutput) {
            uint256 ethNow = address(this).balance;
            if (ethNow > ethBefore) {
                (bool refunded,) = order.user.call{value: ethNow - ethBefore}("");
                if (!refunded) revert NativeTransferFailed();
            }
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

    function _callTargetBounded(address target, bytes calldata callData) private {
        bool ok;
        bytes memory ret;
        assembly ("memory-safe") {
            let inPtr := mload(0x40)
            calldatacopy(inPtr, callData.offset, callData.length)
            ok := call(gas(), target, 0, inPtr, callData.length, 0, 0)
            if iszero(ok) {
                let rlen := returndatasize()
                if gt(rlen, MAX_REVERT_BYTES) { rlen := MAX_REVERT_BYTES }
                ret := inPtr
                mstore(ret, rlen)
                returndatacopy(add(ret, 0x20), 0, rlen)
                mstore(0x40, add(add(ret, 0x20), and(add(rlen, 0x1f), not(0x1f))))
            }
        }
        if (!ok) revert ExternalCallFailed(ret);
    }

    function _validate(Order calldata order) private view {
        if (order.amountIn == 0 || order.minAmountOut == 0) revert ZeroAmount();
        if (order.user == address(0)) revert ZeroAddress();
        if (order.deadline < block.timestamp) revert DeadlineExpired();
        if (
            order.recipient == address(0) || order.recipient == address(this)
                || order.recipient == address(PERMIT2)
        ) revert InvalidRecipient();
        if (!_allowedInputs.contains(order.tokenIn)) revert TokenNotAllowed();
        if (order.tokenIn == order.tokenOut) revert SameToken();
        if (!_allowedTargets.contains(order.target)) revert TargetNotAllowed();
        if (order.spender != address(0) && !_allowedSpenders.contains(order.spender)) revert SpenderNotAllowed();
        if (order.callData.length == 0) revert EmptyCallData();
        if (order.value != 0) revert BadValue();
    }

    receive() external payable {}
}
