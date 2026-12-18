// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AchPQVerifier} from "./AchPQVerifier.sol";

/// @notice Minimal Gnosis Safe v1.4.1 interfaces required by AchPQSafeGuard.
library SafeOperation {
    enum Operation {
        Call,
        DelegateCall
    }
}

interface ISafeV141 {
    function nonce() external view returns (uint256);

    function getStorageAt(uint256 offset, uint256 length) external view returns (bytes memory);

    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        SafeOperation.Operation operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 _nonce
    ) external view returns (bytes32);
}

interface ISafeGuardV141 {
    function checkTransaction(
        address to,
        uint256 value,
        bytes memory data,
        SafeOperation.Operation operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes memory signatures,
        address msgSender
    ) external;

    function checkAfterExecution(bytes32 txHash, bool success) external;
}

/// @title AchPQSafeGuard
/// @author AchSwap Research
/// @notice Default-deny Safe v1.4.1 Guard enforcing a 2-of-3 cold SLH-DSA-SHA2-128s
///         post-quantum quorum on EVERY Safe transaction, with an explicit recovery
///         state machine protected by an independently secured cancellation authority.
/// @dev Security Architecture (Gate G6):
///      1. DEFAULT-DENY: Every Safe Call transaction (protocol admin calls, transfers,
///         owner/threshold updates, fallback handler updates, guard replacements) MUST
///         hold a live, unexpired 2-of-3 PQ quorum approval bound to
///         (safeTxHash, chainId, safe, guard, keyEpoch, deadline).
///      2. DELEGATECALL FORBIDDEN: Operation.DelegateCall is unconditionally blocked
///         (eliminating MultiSend / delegatecall guard-bypass surfaces).
///      3. SAFE v1.4.1 MODULE DEFENSE: Because Safe v1.4.1 has no ModuleGuard,
///         `enableModule(address)` (0x610b5925) is unconditionally blocked so no Safe
///         module can ever be attached to bypass `checkTransaction`.
///      4. RECOVERY STATE MACHINE (NON-DEADLOCKING, NON-ABUSABLE):
///         If the 2-of-3 PQ quorum is permanently lost, the Safe's ECDSA quorum can ONLY
///         call `queueEmergencyDisable()` on this guard, starting a mandatory delay
///         (`recoveryDelay`, 3..30 days, recommended 7 days) and emitting a public alert.
///         During the delay, EITHER the independently secured `recoveryCanceler` OR any
///         2-of-3 PQ quorum can cancel immediately. Only after the full delay may the
///         Safe call `executeEmergencyDisable()`, which unlocks ONLY `safe.setGuard(address(0))`
///         (and NEVER arbitrary target calls or fund transfers).
///      5. HONEST TRADE-OFF DISCLOSURE: If BOTH the 2-of-3 PQ quorum AND the Safe's
///         ECDSA owners are lost, or if an attacker compromises BOTH ECDSA owners and
///         `recoveryCanceler` (while PQ holders fail to cancel during the delay),
///         security/recovery cannot be guaranteed.
contract AchPQSafeGuard is ISafeGuardV141 {
    bytes4 public constant ERC165_INTERFACE_ID = 0x01ffc9a7;
    // Safe v1.4.1 Guard ERC-165 interface ID:
    // bytes4(keccak256("checkTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes,address)"))
    // ^ bytes4(keccak256("checkAfterExecution(bytes32,bool)")) == 0xe6d7a83a
    bytes4 public constant SAFE_GUARD_INTERFACE_ID = 0xe6d7a83a;

    bytes4 public constant ENABLE_MODULE_SELECTOR = 0x610b5925; // enableModule(address)
    bytes4 public constant SET_GUARD_SELECTOR = 0xe19a9dd9; // setGuard(address)

    /// @notice Safe v1.4.1 fallback handler storage slot:
    ///         keccak256("fallback_manager.handler.address")
    ///         == 0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5
    bytes32 public constant FALLBACK_HANDLER_SLOT = keccak256("fallback_manager.handler.address");

    uint256 public constant MIN_RECOVERY_DELAY = 3 days;
    uint256 public constant MAX_RECOVERY_DELAY = 30 days;
    uint256 public constant MAX_APPROVAL_TTL = 7 days;
    uint256 public constant RECOVERY_REQUEUE_COOLDOWN = 24 hours;

    string public constant PURPOSE_TX_APPROVAL = "ACH_PQ_SAFE_TX_APPROVAL";
    string public constant PURPOSE_ROTATE_QUORUM = "ACH_PQ_SAFE_ROTATE_QUORUM";
    string public constant PURPOSE_ROTATE_POP = "ACH_PQ_SAFE_ROTATE_POP";
    string public constant PURPOSE_CANCEL_RECOVERY = "ACH_PQ_SAFE_CANCEL_RECOVERY";

    address public immutable safe;
    address public immutable recoveryCanceler;
    uint256 public immutable recoveryDelay;

    bytes32[3] public pqKeys;
    uint256 public keyEpoch;
    uint256 public governanceNonce;

    /// @notice approvedTxDeadline[keyEpoch][safeTxHash] = deadline (0 means unapproved)
    mapping(uint256 => mapping(bytes32 => uint256)) public approvedTxDeadline;
    /// @notice consumedTx[keyEpoch][safeTxHash] = true once a PQ-approved Safe tx has been consumed
    mapping(uint256 => mapping(bytes32 => bool)) public consumedTx;

    /// @notice Recovery state machine
    uint256 public recoveryQueuedAt;
    uint256 public recoveryUnlockTime;
    uint256 public recoveryCooldownUntil;
    bool public emergencyDisabled;

    /// @dev Execution lock checked across checkTransaction -> checkAfterExecution
    bool private _inExecution;
    bytes32 private _expectedTxHash;
    bool private _expectingRecoveryExec;

    event PQTransactionApproved(
        bytes32 indexed safeTxHash,
        uint256 indexed keyEpoch,
        uint256 deadline,
        uint8 keyIndexA,
        uint8 keyIndexB
    );
    event PQTransactionConsumed(bytes32 indexed safeTxHash, uint256 indexed keyEpoch);
    event PQQuorumRotated(uint256 indexed newKeyEpoch, bytes32 key0, bytes32 key1, bytes32 key2);
    event EmergencyDisableQueued(uint256 queuedAt, uint256 unlockTime);
    event EmergencyDisableCanceled(address indexed canceledBy, bool viaPQQuorum);
    event EmergencyDisableExecuted(uint256 executedAt);

    error ZeroAddress();
    error CancelerCannotBeSafe();
    error InvalidRecoveryDelay(uint256 delay);
    error InvalidPQKeySet();
    error OnlySafe(address caller);
    error OnlyRecoveryCanceler(address caller);
    error DelegateCallForbidden();
    error ModuleEnablingForbidden();
    error MissingOrExpiredPQApproval(bytes32 safeTxHash);
    error InvalidKeyIndices(uint8 a, uint8 b);
    error InvalidApprovalDeadline(uint256 deadline);
    error TxAlreadyConsumed(bytes32 safeTxHash);
    error DeadlineNotExtended(uint256 currentDeadline, uint256 newDeadline);
    error InvalidPQSignature(uint8 signerSlot);
    error InvalidNewKeyPoP(uint8 newKeySlot);
    error ReentrancyBlocked();
    error UnexpectedTxHash(bytes32 expected, bytes32 actual);
    error RecoveryExecutionFailed();
    error RecoveryAlreadyQueued();
    error RecoveryNotQueued();
    error RecoveryTimelockActive(uint256 unlockTime, uint256 currentTime);
    error RecoveryCooldownActive(uint256 cooldownUntil);
    error RecoveryAlreadyExecuted();

    constructor(
        address _safe,
        address _recoveryCanceler,
        uint256 _recoveryDelay,
        bytes32[3] memory _initialKeys
    ) {
        if (_safe == address(0) || _recoveryCanceler == address(0)) revert ZeroAddress();
        if (_recoveryCanceler == _safe) revert CancelerCannotBeSafe();
        if (_recoveryDelay < MIN_RECOVERY_DELAY || _recoveryDelay > MAX_RECOVERY_DELAY) {
            revert InvalidRecoveryDelay(_recoveryDelay);
        }
        _validateDistinctKeys(_initialKeys);

        safe = _safe;
        recoveryCanceler = _recoveryCanceler;
        recoveryDelay = _recoveryDelay;
        pqKeys = _initialKeys;
        keyEpoch = 1;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == SAFE_GUARD_INTERFACE_ID || interfaceId == ERC165_INTERFACE_ID;
    }

    /// @notice Returns true iff Safe v1.4.1's fallback handler storage slot is bytes32(0).
    /// @dev Safe v1.4.1's default CompatibilityFallbackHandler validates EIP-1271 signatures
    ///      using ECDSA owners only, bypassing Guard.checkTransaction. Governance MUST verify
    ///      this returns true (or install a PQ-aware fallback handler) before enabling this guard.
    function isSafeFallbackHandlerCleared() external view returns (bool) {
        bytes memory raw = ISafeV141(safe).getStorageAt(uint256(FALLBACK_HANDLER_SLOT), 1);
        if (raw.length != 32) return false;
        return abi.decode(raw, (bytes32)) == bytes32(0);
    }

    function _validateDistinctKeys(bytes32[3] memory keys) internal pure {
        if (
            keys[0] == bytes32(0) ||
            keys[1] == bytes32(0) ||
            keys[2] == bytes32(0) ||
            keys[0] == keys[1] ||
            keys[0] == keys[2] ||
            keys[1] == keys[2]
        ) {
            revert InvalidPQKeySet();
        }
    }

    function _verifyTwoOfThree(
        bytes32 digest,
        uint8 keyIndexA,
        bytes calldata sigA,
        uint8 keyIndexB,
        bytes calldata sigB
    ) internal view {
        if (keyIndexA >= 3 || keyIndexB >= 3 || keyIndexA == keyIndexB) {
            revert InvalidKeyIndices(keyIndexA, keyIndexB);
        }
        if (!AchPQVerifier.verifyDigest(abi.encodePacked(pqKeys[keyIndexA]), digest, sigA)) {
            revert InvalidPQSignature(keyIndexA);
        }
        if (!AchPQVerifier.verifyDigest(abi.encodePacked(pqKeys[keyIndexB]), digest, sigB)) {
            revert InvalidPQSignature(keyIndexB);
        }
    }

    /// @notice Computes the canonical digest for approving a Safe transaction hash.
    function computeApprovalDigest(bytes32 safeTxHash, uint256 deadline) public view returns (bytes32) {
        return AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_TX_APPROVAL,
            0,
            deadline,
            keccak256(abi.encode(safe, safeTxHash)),
            keyEpoch
        );
    }

    /// @notice Pre-approves a Safe transaction hash using 2-of-3 cold SLH-DSA-SHA2-128s keys.
    /// @dev Permissionlessly relayable so cold PQ signers can sign offline and submit via any account.
    ///      Prevents post-consumption resurrection (`TxAlreadyConsumed`) and deadline downgrades
    ///      (`DeadlineNotExtended`).
    function approveTransaction(
        bytes32 safeTxHash,
        uint256 deadline,
        uint8 keyIndexA,
        bytes calldata sigA,
        uint8 keyIndexB,
        bytes calldata sigB
    ) external {
        if (deadline < block.timestamp || deadline > block.timestamp + MAX_APPROVAL_TTL) {
            revert InvalidApprovalDeadline(deadline);
        }

        uint256 curEpoch = keyEpoch;
        if (consumedTx[curEpoch][safeTxHash]) {
            revert TxAlreadyConsumed(safeTxHash);
        }
        uint256 currentDeadline = approvedTxDeadline[curEpoch][safeTxHash];
        if (deadline <= currentDeadline) {
            revert DeadlineNotExtended(currentDeadline, deadline);
        }

        bytes32 digest = computeApprovalDigest(safeTxHash, deadline);
        _verifyTwoOfThree(digest, keyIndexA, sigA, keyIndexB, sigB);

        approvedTxDeadline[curEpoch][safeTxHash] = deadline;
        emit PQTransactionApproved(safeTxHash, curEpoch, deadline, keyIndexA, keyIndexB);
    }

    function _verifyNewKeyPoPs(
        bytes32[3] calldata newKeys,
        uint256 nonce,
        uint256 deadline,
        uint256 nextEpoch,
        bytes[3] calldata newKeyPoPs
    ) internal view {
        for (uint8 i = 0; i < 3; i++) {
            bytes32 popDigest = AchPQVerifier.computeDigestV1(
                block.chainid,
                address(this),
                PURPOSE_ROTATE_POP,
                nonce,
                deadline,
                keccak256(abi.encode(safe, newKeys[i], i)),
                nextEpoch
            );
            if (!AchPQVerifier.verifyDigest(abi.encodePacked(newKeys[i]), popDigest, newKeyPoPs[i])) {
                revert InvalidNewKeyPoP(i);
            }
        }
    }

    function _computeRotateDigest(
        bytes32[3] calldata newKeys,
        uint256 nonce,
        uint256 deadline,
        uint256 curEpoch
    ) internal view returns (bytes32) {
        return AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_ROTATE_QUORUM,
            nonce,
            deadline,
            keccak256(abi.encode(safe, newKeys[0], newKeys[1], newKeys[2])),
            curEpoch
        );
    }

    /// @notice Rotates the 3-key cold PQ quorum. Requires 2-of-3 signatures from the current quorum
    ///         AND Proof of Possession from all 3 new keys. Bumps `keyEpoch`, invalidating stale approvals.
    function rotateQuorumKeys(
        bytes32[3] calldata newKeys,
        uint256 deadline,
        uint8 keyIndexA,
        bytes calldata sigA,
        uint8 keyIndexB,
        bytes calldata sigB,
        bytes[3] calldata newKeyPoPs
    ) external {
        if (deadline < block.timestamp || deadline > block.timestamp + MAX_APPROVAL_TTL) {
            revert InvalidApprovalDeadline(deadline);
        }
        _validateDistinctKeys(newKeys);

        uint256 curEpoch = keyEpoch;
        uint256 nonce = governanceNonce;

        _verifyTwoOfThree(_computeRotateDigest(newKeys, nonce, deadline, curEpoch), keyIndexA, sigA, keyIndexB, sigB);
        _verifyNewKeyPoPs(newKeys, nonce, deadline, curEpoch + 1, newKeyPoPs);

        governanceNonce = nonce + 1;
        keyEpoch = curEpoch + 1;
        pqKeys = newKeys;

        emit PQQuorumRotated(curEpoch + 1, newKeys[0], newKeys[1], newKeys[2]);
    }

    // ── Recovery State Machine ───────────────────────────────────────────────────────────────

    /// @notice Called strictly by the Safe (via narrow guard allowance) if cold PQ keys are lost.
    ///         Starts the mandatory recovery delay and emits a public alert event.
    function queueEmergencyDisable() external {
        if (msg.sender != safe) revert OnlySafe(msg.sender);
        if (emergencyDisabled) revert RecoveryAlreadyExecuted();
        if (recoveryQueuedAt != 0) revert RecoveryAlreadyQueued();
        if (block.timestamp < recoveryCooldownUntil) revert RecoveryCooldownActive(recoveryCooldownUntil);

        recoveryQueuedAt = block.timestamp;
        recoveryUnlockTime = block.timestamp + recoveryDelay;
        emit EmergencyDisableQueued(recoveryQueuedAt, recoveryUnlockTime);
    }

    /// @notice Independent cancellation authority can immediately cancel a queued recovery.
    function cancelEmergencyDisable() external {
        if (msg.sender != recoveryCanceler) revert OnlyRecoveryCanceler(msg.sender);
        if (recoveryQueuedAt == 0) revert RecoveryNotQueued();

        recoveryQueuedAt = 0;
        recoveryUnlockTime = 0;
        recoveryCooldownUntil = block.timestamp + RECOVERY_REQUEUE_COOLDOWN;
        emit EmergencyDisableCanceled(msg.sender, false);
    }

    /// @notice Any 2-of-3 cold PQ quorum can immediately cancel a hostile ECDSA recovery attempt.
    function cancelEmergencyDisableWithPQ(
        uint256 deadline,
        uint8 keyIndexA,
        bytes calldata sigA,
        uint8 keyIndexB,
        bytes calldata sigB
    ) external {
        if (recoveryQueuedAt == 0) revert RecoveryNotQueued();
        if (deadline < block.timestamp || deadline > block.timestamp + MAX_APPROVAL_TTL) {
            revert InvalidApprovalDeadline(deadline);
        }

        uint256 nonce = governanceNonce;
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_CANCEL_RECOVERY,
            nonce,
            deadline,
            keccak256(abi.encode(safe, recoveryQueuedAt, recoveryUnlockTime)),
            keyEpoch
        );
        _verifyTwoOfThree(digest, keyIndexA, sigA, keyIndexB, sigB);

        governanceNonce = nonce + 1;
        recoveryQueuedAt = 0;
        recoveryUnlockTime = 0;
        recoveryCooldownUntil = block.timestamp + RECOVERY_REQUEUE_COOLDOWN;
        emit EmergencyDisableCanceled(msg.sender, true);
    }

    /// @notice Called strictly by the Safe after the full recovery delay has elapsed.
    ///         Narrowly unlocks ONLY `safe.setGuard(address(0))`.
    function executeEmergencyDisable() external {
        if (msg.sender != safe) revert OnlySafe(msg.sender);
        if (recoveryQueuedAt == 0) revert RecoveryNotQueued();
        if (block.timestamp < recoveryUnlockTime) {
            revert RecoveryTimelockActive(recoveryUnlockTime, block.timestamp);
        }

        recoveryQueuedAt = 0;
        recoveryUnlockTime = 0;
        emergencyDisabled = true;
        emit EmergencyDisableExecuted(block.timestamp);
    }

    // ── Safe v1.4.1 Guard Hooks ──────────────────────────────────────────────────────────────

    function _isNarrowRecoveryCall(
        address to,
        uint256 value,
        bytes memory data,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver
    ) internal view returns (bool) {
        if (
            value != 0 ||
            safeTxGas != 0 ||
            baseGas != 0 ||
            gasPrice != 0 ||
            gasToken != address(0) ||
            refundReceiver != address(0)
        ) {
            return false;
        }
        bytes32 dataHash = keccak256(data);

        // 1. Safe calling guard.queueEmergencyDisable() (exact 4-byte calldata)
        if (to == address(this) && dataHash == keccak256(abi.encodeWithSelector(this.queueEmergencyDisable.selector))) {
            return !emergencyDisabled && recoveryQueuedAt == 0 && block.timestamp >= recoveryCooldownUntil;
        }

        // 2. Safe calling guard.executeEmergencyDisable() AFTER timelock elapsed
        if (to == address(this) && dataHash == keccak256(abi.encodeWithSelector(this.executeEmergencyDisable.selector))) {
            return recoveryQueuedAt != 0 && block.timestamp >= recoveryUnlockTime;
        }

        // 3. Safe calling safe.setGuard(address(0)) ONLY AFTER emergencyDisabled == true
        if (to == safe && emergencyDisabled) {
            return dataHash == keccak256(abi.encodeWithSelector(SET_GUARD_SELECTOR, address(0)));
        }

        return false;
    }

    function _enforcePolicyAndConsume(
        address to,
        uint256 value,
        bytes memory data,
        SafeOperation.Operation operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        bytes32 safeTxHash
    ) internal {
        // Hard default-deny #1: NEVER permit DelegateCall (blocks MultiSend & arbitrary delegatecall bypass)
        if (operation != SafeOperation.Operation.Call) revert DelegateCallForbidden();

        // Hard default-deny #2: NEVER permit enableModule(address) on Safe v1.4.1 (no ModuleGuard exists)
        if (to == safe && data.length >= 4) {
            bytes4 sel;
            assembly {
                sel := mload(add(data, 32))
            }
            if (sel == ENABLE_MODULE_SELECTOR) revert ModuleEnablingForbidden();
        }

        if (_isNarrowRecoveryCall(to, value, data, safeTxGas, baseGas, gasPrice, gasToken, refundReceiver)) {
            _inExecution = true;
            _expectedTxHash = safeTxHash;
            _expectingRecoveryExec = true;
            return;
        }

        uint256 curEpoch = keyEpoch;
        uint256 deadline = approvedTxDeadline[curEpoch][safeTxHash];
        if (deadline == 0 || block.timestamp > deadline) {
            revert MissingOrExpiredPQApproval(safeTxHash);
        }

        // Consume approval atomically on execution and prevent resurrection within this epoch
        delete approvedTxDeadline[curEpoch][safeTxHash];
        consumedTx[curEpoch][safeTxHash] = true;
        _inExecution = true;
        _expectedTxHash = safeTxHash;
        _expectingRecoveryExec = false;

        emit PQTransactionConsumed(safeTxHash, curEpoch);
    }

    /// @inheritdoc ISafeGuardV141
    function checkTransaction(
        address to,
        uint256 value,
        bytes memory data,
        SafeOperation.Operation operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes memory,
        address
    ) external override {
        if (msg.sender != safe) revert OnlySafe(msg.sender);
        if (_inExecution) revert ReentrancyBlocked();

        // Safe v1.4.1 increments nonce BEFORE calling checkTransaction, so active txNonce == nonce() - 1
        bytes32 safeTxHash = ISafeV141(safe).getTransactionHash(
            to,
            value,
            data,
            operation,
            safeTxGas,
            baseGas,
            gasPrice,
            gasToken,
            refundReceiver,
            ISafeV141(safe).nonce() - 1
        );

        _enforcePolicyAndConsume(
            to,
            value,
            data,
            operation,
            safeTxGas,
            baseGas,
            gasPrice,
            gasToken,
            refundReceiver,
            safeTxHash
        );
    }

    /// @inheritdoc ISafeGuardV141
    function checkAfterExecution(bytes32 txHash, bool success) external override {
        if (msg.sender != safe) revert OnlySafe(msg.sender);
        if (!_inExecution || _expectedTxHash != txHash) {
            revert UnexpectedTxHash(_expectedTxHash, txHash);
        }
        if (_expectingRecoveryExec && !success) {
            revert RecoveryExecutionFailed();
        }
        _inExecution = false;
        _expectedTxHash = bytes32(0);
        _expectingRecoveryExec = false;
    }
}
