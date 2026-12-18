// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AchPQVerifier} from "../src/AchPQVerifier.sol";
import {AchPQSafeGuard, ISafeGuardV141, ISafeV141, SafeOperation} from "../src/AchPQSafeGuard.sol";
import {MockArcPQPrecompile} from "./mocks/MockArcPQPrecompile.sol";

/// @notice Minimal ERC-20 token used to test Safe v1.4.1 ERC-20 gas refund (`handlePayment`).
contract MockRefundToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "ERC20: insufficient balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice Disposable Safe v1.4.1 execution harness faithfully reproducing Safe v1.4.1's
///         nonce-increment-before-checkTransaction, GS013 check, handlePayment (native & ERC-20),
///         StorageAccessible.getStorageAt, and checkAfterExecution lifecycle.
contract DisposableSafeV141 is ISafeV141 {
    bytes32 internal constant FALLBACK_HANDLER_STORAGE_SLOT =
        0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;

    uint256 public override nonce;
    address public guard;
    mapping(address => bool) public modules;

    receive() external payable {}

    function setGuard(address _guard) external {
        require(msg.sender == address(this), "only self");
        if (_guard != address(0)) {
            require(
                AchPQSafeGuard(_guard).supportsInterface(0xe6d7a83a),
                "GS300: invalid guard interface"
            );
        }
        guard = _guard;
    }

    function enableModule(address module) external {
        require(msg.sender == address(this), "only self");
        modules[module] = true;
    }

    /// @dev Test helper writing Safe v1.4.1's exact FallbackManager storage slot.
    function setFallbackHandlerForTest(address handler) external {
        bytes32 slot = FALLBACK_HANDLER_STORAGE_SLOT;
        assembly {
            sstore(slot, handler)
        }
    }

    /// @inheritdoc ISafeV141
    function getStorageAt(uint256 offset, uint256 length) external view override returns (bytes memory) {
        bytes memory result = new bytes(length * 32);
        for (uint256 index = 0; index < length; index++) {
            assembly {
                let word := sload(add(offset, index))
                mstore(add(add(result, 0x20), mul(index, 0x20)), word)
            }
        }
        return result;
    }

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
    ) public view override returns (bytes32) {
        bytes32 partA = keccak256(abi.encode(block.chainid, address(this), to, value, keccak256(data), uint8(operation)));
        bytes32 partB = keccak256(abi.encode(safeTxGas, baseGas, gasPrice, gasToken, refundReceiver, _nonce));
        return keccak256(abi.encode(partA, partB));
    }

    function _handlePayment(
        uint256 gasUsed,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver
    ) internal returns (uint256 payment) {
        address payable receiver = refundReceiver == address(0) ? payable(tx.origin) : refundReceiver;
        if (gasToken == address(0)) {
            uint256 effectiveGasPrice = gasPrice < tx.gasprice ? gasPrice : tx.gasprice;
            payment = (gasUsed + baseGas) * effectiveGasPrice;
            (bool sent,) = receiver.call{value: payment}("");
            require(sent, "GS011");
        } else {
            payment = (gasUsed + baseGas) * gasPrice;
            (bool ok, bytes memory ret) = gasToken.call(
                abi.encodeWithSignature("transfer(address,uint256)", receiver, payment)
            );
            require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "GS012");
        }
    }

    function _executeCall(
        address to,
        uint256 value,
        bytes calldata data,
        SafeOperation.Operation operation,
        uint256 callGas
    ) internal returns (bool success) {
        if (operation == SafeOperation.Operation.Call) {
            (success,) = to.call{value: value, gas: callGas}(data);
        } else {
            (success,) = to.delegatecall{gas: callGas}(data);
        }
    }

    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        SafeOperation.Operation operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver
    ) public returns (bool success) {
        bytes32 txHash;
        {
            uint256 txNonce = nonce;
            txHash = getTransactionHash(
                to, value, data, operation, safeTxGas, baseGas, gasPrice, gasToken, refundReceiver, txNonce
            );
            // Safe v1.4.1 increments nonce BEFORE calling checkTransaction!
            nonce = txNonce + 1;
        }

        address g = guard;
        if (g != address(0)) {
            ISafeGuardV141(g).checkTransaction(
                to,
                value,
                data,
                operation,
                safeTxGas,
                baseGas,
                gasPrice,
                gasToken,
                refundReceiver,
                "",
                msg.sender
            );
        }

        {
            uint256 gasUsed = gasleft();
            success = _executeCall(to, value, data, operation, gasPrice == 0 ? gasleft() : safeTxGas);
            gasUsed = gasUsed - gasleft();

            // Safe v1.4.1 GS013: if both safeTxGas and gasPrice are 0, inner tx must succeed
            require(success || safeTxGas != 0 || gasPrice != 0, "GS013");

            if (gasPrice > 0) {
                _handlePayment(gasUsed, baseGas, gasPrice, gasToken, refundReceiver);
            }
        }

        if (g != address(0)) {
            ISafeGuardV141(g).checkAfterExecution(txHash, success);
        }
    }

    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        SafeOperation.Operation operation
    ) external returns (bool success) {
        return execTransaction(to, value, data, operation, 0, 0, 0, address(0), payable(address(0)));
    }

    /// @dev Helper only for initial setup before guard is attached.
    function initGuard(address _guard) external {
        require(guard == address(0), "guard already set");
        require(AchPQSafeGuard(_guard).supportsInterface(0xe6d7a83a), "invalid guard");
        guard = _guard;
    }

    /// @dev Helper to test checkAfterExecution(txHash, false) guard enforcement directly.
    function simulateFailedExecutionAfterCheck(
        address to,
        uint256 value,
        bytes calldata data,
        SafeOperation.Operation operation
    ) external {
        uint256 txNonce = nonce;
        bytes32 txHash = getTransactionHash(
            to, value, data, operation, 0, 0, 0, address(0), address(0), txNonce
        );
        nonce = txNonce + 1;
        ISafeGuardV141(guard).checkTransaction(
            to, value, data, operation, 0, 0, 0, address(0), payable(address(0)), "", msg.sender
        );
        ISafeGuardV141(guard).checkAfterExecution(txHash, false);
    }
}

contract DummyProtocolTarget {
    uint256 public feeBps;
    function setFeeBps(uint256 bps) external { feeBps = bps; }
}

contract AchPQSafeGuardTest is Test {
    DisposableSafeV141 internal safe;
    AchPQSafeGuard internal guard;
    DummyProtocolTarget internal executor;
    MockArcPQPrecompile internal mockHelper;

    address internal canceler = address(0xCA9CE1);
    address internal attacker = address(0xBAD);
    address internal relayer = address(0x9E1A);

    bytes32[3] internal keys = [bytes32(uint256(0xA1)), bytes32(uint256(0xB2)), bytes32(uint256(0xC3))];
    bytes32[3] internal newKeys = [bytes32(uint256(0xD4)), bytes32(uint256(0xE5)), bytes32(uint256(0xF6))];

    function setUp() public {
        vm.chainId(5042);
        vm.warp(1_800_000_000);
        mockHelper = new MockArcPQPrecompile();
        vm.etch(AchPQVerifier.PQ_PRECOMPILE, address(mockHelper).code);

        safe = new DisposableSafeV141();
        guard = new AchPQSafeGuard(address(safe), canceler, 7 days, keys);
        safe.initGuard(address(guard));
        executor = new DummyProtocolTarget();
    }

    function _sign(bytes32 pk, bytes32 digest) internal view returns (bytes memory) {
        return mockHelper.makeMockSignature(abi.encodePacked(pk), abi.encodePacked(digest));
    }

    function _txHash(address to, uint256 value, bytes memory data, SafeOperation.Operation op, uint256 n)
        internal
        view
        returns (bytes32)
    {
        return safe.getTransactionHash(to, value, data, op, 0, 0, 0, address(0), address(0), n);
    }

    function _approveTx(bytes32 txHash, uint256 dl, uint8 idxA, uint8 idxB) internal {
        bytes32 digest = guard.computeApprovalDigest(txHash, dl);
        vm.prank(relayer);
        guard.approveTransaction(txHash, dl, idxA, _sign(keys[idxA], digest), idxB, _sign(keys[idxB], digest));
    }

    function test_defaultDenyBlocksUnguardedProtocolCall_and2Of3PQQuorumAllowsAndConsumes() public {
        bytes memory data = abi.encodeCall(DummyProtocolTarget.setFeeBps, (25));
        bytes32 txHash = _txHash(address(executor), 0, data, SafeOperation.Operation.Call, 0);

        // Compromised ECDSA owners without PQ quorum are blocked!
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, txHash));
        safe.execTransaction(address(executor), 0, data, SafeOperation.Operation.Call);

        // Duplicate signer index (0, 0) rejected
        bytes32 d = guard.computeApprovalDigest(txHash, block.timestamp + 1 hours);
        bytes memory sig0 = _sign(keys[0], d);
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.InvalidKeyIndices.selector, 0, 0));
        guard.approveTransaction(txHash, block.timestamp + 1 hours, 0, sig0, 0, sig0);

        // 2-of-3 cold PQ approval (key 0 + key 2) succeeds (survives 1-key loss!)
        _approveTx(txHash, block.timestamp + 1 hours, 0, 2);

        bool ok = safe.execTransaction(address(executor), 0, data, SafeOperation.Operation.Call);
        assertTrue(ok);
        assertEq(executor.feeBps(), 25);

        // Approval consumed atomically
        assertEq(guard.approvedTxDeadline(1, txHash), 0);
    }

    function test_delegateCallAndEnableModuleUnconditionallyForbiddenEvenWithPQApproval() public {
        // 1. DelegateCall (MultiSend / arbitrary delegatecall bypass) blocked EVEN IF PQ-approved
        bytes memory msData = hex"8d80ff0a00";
        bytes32 dcHash = _txHash(address(executor), 0, msData, SafeOperation.Operation.DelegateCall, 0);
        _approveTx(dcHash, block.timestamp + 1 hours, 0, 1);

        vm.expectRevert(AchPQSafeGuard.DelegateCallForbidden.selector);
        safe.execTransaction(address(executor), 0, msData, SafeOperation.Operation.DelegateCall);

        // 2. enableModule(address) blocked EVEN IF PQ-approved (Safe v1.4.1 has no ModuleGuard)
        bytes memory modData = abi.encodeWithSelector(guard.ENABLE_MODULE_SELECTOR(), attacker);
        bytes32 modHash = _txHash(address(safe), 0, modData, SafeOperation.Operation.Call, 0);
        _approveTx(modHash, block.timestamp + 1 hours, 0, 1);

        vm.expectRevert(AchPQSafeGuard.ModuleEnablingForbidden.selector);
        safe.execTransaction(address(safe), 0, modData, SafeOperation.Operation.Call);
    }

    function test_quorumRotationInvalidatesStaleApprovals_andRequiresAll3NewPoPs() public {
        bytes memory data = abi.encodeCall(DummyProtocolTarget.setFeeBps, (10));
        bytes32 txHash = _txHash(address(executor), 0, data, SafeOperation.Operation.Call, 0);
        uint256 dl = block.timestamp + 1 hours;
        _approveTx(txHash, dl, 0, 1);

        // Rotate quorum 0,1,2 -> newKeys (epoch 1 -> 2)
        bytes32 rotDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(guard), guard.PURPOSE_ROTATE_QUORUM(), 0, dl,
            keccak256(abi.encode(address(safe), newKeys[0], newKeys[1], newKeys[2])), 1
        );
        bytes[3] memory pops;
        for (uint8 i = 0; i < 3; i++) {
            bytes32 popDigest = AchPQVerifier.computeDigestV1(
                block.chainid, address(guard), guard.PURPOSE_ROTATE_POP(), 0, dl,
                keccak256(abi.encode(address(safe), newKeys[i], i)), 2
            );
            pops[i] = _sign(newKeys[i], popDigest);
        }

        guard.rotateQuorumKeys(newKeys, dl, 1, _sign(keys[1], rotDigest), 2, _sign(keys[2], rotDigest), pops);
        assertEq(guard.keyEpoch(), 2);

        // Stale approval from epoch 1 is now invalid!
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, txHash));
        safe.execTransaction(address(executor), 0, data, SafeOperation.Operation.Call);
    }

    function test_recoveryDrill_compromisedEcdsaCanceledByIndependentCancelerOrPQQuorum() public {
        // Compromised ECDSA owners queue emergency disable
        bytes memory queueData = abi.encodeCall(AchPQSafeGuard.queueEmergencyDisable, ());
        assertTrue(safe.execTransaction(address(guard), 0, queueData, SafeOperation.Operation.Call));
        assertEq(guard.recoveryUnlockTime(), block.timestamp + 7 days);

        // Unauthorized caller cannot cancel
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.OnlyRecoveryCanceler.selector, attacker));
        guard.cancelEmergencyDisable();

        // Independent recoveryCanceler cancels immediately and starts 24h requeue cooldown!
        vm.prank(canceler);
        guard.cancelEmergencyDisable();
        assertEq(guard.recoveryQueuedAt(), 0);
        uint256 cooldownUntil = block.timestamp + guard.RECOVERY_REQUEUE_COOLDOWN();
        assertEq(guard.recoveryCooldownUntil(), cooldownUntil);

        // Re-queueing during cooldown is blocked (both via Safe execTransaction and direct Safe call)
        bytes32 blockedHash = _txHash(address(guard), 0, queueData, SafeOperation.Operation.Call, safe.nonce());
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, blockedHash));
        safe.execTransaction(address(guard), 0, queueData, SafeOperation.Operation.Call);

        vm.prank(address(safe));
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.RecoveryCooldownActive.selector, cooldownUntil));
        guard.queueEmergencyDisable();

        // Still blocked 1 second before cooldown ends
        vm.warp(cooldownUntil - 1);
        vm.prank(address(safe));
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.RecoveryCooldownActive.selector, cooldownUntil));
        guard.queueEmergencyDisable();

        // Warp past 24h cooldown -> compromised ECDSA re-queues; 2-of-3 PQ quorum cancels permissionlessly!
        vm.warp(cooldownUntil);
        assertTrue(safe.execTransaction(address(guard), 0, queueData, SafeOperation.Operation.Call));
        uint256 dl = block.timestamp + 1 hours;
        bytes32 cancelDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(guard), guard.PURPOSE_CANCEL_RECOVERY(), 0, dl,
            keccak256(abi.encode(address(safe), guard.recoveryQueuedAt(), guard.recoveryUnlockTime())), 1
        );
        guard.cancelEmergencyDisableWithPQ(dl, 0, _sign(keys[0], cancelDigest), 2, _sign(keys[2], cancelDigest));
        assertEq(guard.recoveryQueuedAt(), 0);

        // PQ cancellation also enforces the 24h requeue cooldown
        uint256 pqCooldownUntil = block.timestamp + guard.RECOVERY_REQUEUE_COOLDOWN();
        assertEq(guard.recoveryCooldownUntil(), pqCooldownUntil);
        vm.prank(address(safe));
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.RecoveryCooldownActive.selector, pqCooldownUntil));
        guard.queueEmergencyDisable();
    }

    function test_recoveryDrill_totalPQLoss_timelockBoundaries_andNarrowSetGuardZeroOnly() public {
        // Queue recovery
        bytes memory queueData = abi.encodeCall(AchPQSafeGuard.queueEmergencyDisable, ());
        assertTrue(safe.execTransaction(address(guard), 0, queueData, SafeOperation.Operation.Call));
        uint256 unlockTime = guard.recoveryUnlockTime();

        // Attempt execute 1 second before timelock expires -> rejected by guard!
        vm.warp(unlockTime - 1);
        bytes memory execRecData = abi.encodeCall(AchPQSafeGuard.executeEmergencyDisable, ());
        vm.expectRevert(); // Blocked by default-deny because timelock hasn't elapsed
        safe.execTransaction(address(guard), 0, execRecData, SafeOperation.Operation.Call);

        // Warp to exact unlockTime -> executeEmergencyDisable succeeds
        vm.warp(unlockTime);
        assertTrue(safe.execTransaction(address(guard), 0, execRecData, SafeOperation.Operation.Call));
        assertTrue(guard.emergencyDisabled());

        // EVEN AFTER emergencyDisabled == true, arbitrary protocol calls STILL fail (narrow scope!)
        bytes memory evilCall = abi.encodeCall(DummyProtocolTarget.setFeeBps, (999));
        vm.expectRevert();
        safe.execTransaction(address(executor), 0, evilCall, SafeOperation.Operation.Call);

        // Setting guard to a NON-ZERO attacker guard ALSO fails!
        bytes memory badGuard = abi.encodeWithSelector(guard.SET_GUARD_SELECTOR(), attacker);
        vm.expectRevert();
        safe.execTransaction(address(safe), 0, badGuard, SafeOperation.Operation.Call);

        // ONLY safe.setGuard(address(0)) succeeds!
        bytes memory removeGuard = abi.encodeWithSelector(guard.SET_GUARD_SELECTOR(), address(0));
        assertTrue(safe.execTransaction(address(safe), 0, removeGuard, SafeOperation.Operation.Call));
        assertEq(safe.guard(), address(0));
    }

    function _assertRecoveryRefundParamsBlocked(
        address target,
        bytes memory data,
        MockRefundToken usdc
    ) internal {
        // 1. Non-zero safeTxGas
        bytes32 h = safe.getTransactionHash(
            target, 0, data, SafeOperation.Operation.Call, 100_000, 0, 0, address(0), address(0), safe.nonce()
        );
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, h));
        safe.execTransaction(target, 0, data, SafeOperation.Operation.Call, 100_000, 0, 0, address(0), payable(address(0)));

        // 2. Non-zero baseGas
        h = safe.getTransactionHash(
            target, 0, data, SafeOperation.Operation.Call, 0, 1, 0, address(0), address(0), safe.nonce()
        );
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, h));
        safe.execTransaction(target, 0, data, SafeOperation.Operation.Call, 0, 1, 0, address(0), payable(address(0)));

        // 3. Non-zero gasPrice (native refund drain attempt)
        h = safe.getTransactionHash(
            target, 0, data, SafeOperation.Operation.Call, 0, 0, 1 gwei, address(0), address(0), safe.nonce()
        );
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, h));
        safe.execTransaction(target, 0, data, SafeOperation.Operation.Call, 0, 0, 1 gwei, address(0), payable(address(0)));

        // 4. Non-zero gasToken
        h = safe.getTransactionHash(
            target, 0, data, SafeOperation.Operation.Call, 0, 0, 0, address(usdc), address(0), safe.nonce()
        );
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, h));
        safe.execTransaction(target, 0, data, SafeOperation.Operation.Call, 0, 0, 0, address(usdc), payable(address(0)));

        // 5. Non-zero refundReceiver
        h = safe.getTransactionHash(
            target, 0, data, SafeOperation.Operation.Call, 0, 0, 0, address(0), attacker, safe.nonce()
        );
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, h));
        safe.execTransaction(target, 0, data, SafeOperation.Operation.Call, 0, 0, 0, address(0), payable(attacker));

        // 6. Full Safe v1.4.1 ERC-20 refund drain payload (baseGas + gasPrice + gasToken + refundReceiver)
        h = safe.getTransactionHash(
            target, 0, data, SafeOperation.Operation.Call, 0, 1_000_000, 1e6, address(usdc), attacker, safe.nonce()
        );
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.MissingOrExpiredPQApproval.selector, h));
        safe.execTransaction(target, 0, data, SafeOperation.Operation.Call, 0, 1_000_000, 1e6, address(usdc), payable(attacker));
    }

    function test_sol01_recoveryCallsBlockAllNonZeroGasAndRefundParams_andPreventTreasuryDrain() public {
        MockRefundToken usdc = new MockRefundToken();
        usdc.mint(address(safe), 1_000_000_000e6);
        vm.deal(address(safe), 100 ether);
        vm.txGasPrice(10 gwei);

        // Stage 1: queueEmergencyDisable with any non-zero gas/refund parameter reverts MissingOrExpiredPQApproval
        bytes memory queueData = abi.encodeCall(AchPQSafeGuard.queueEmergencyDisable, ());
        _assertRecoveryRefundParamsBlocked(address(guard), queueData, usdc);
        assertEq(usdc.balanceOf(attacker), 0);
        assertEq(attacker.balance, 0);

        // Legitimate zero-param queue succeeds
        assertTrue(safe.execTransaction(address(guard), 0, queueData, SafeOperation.Operation.Call));
        vm.warp(guard.recoveryUnlockTime());

        // Stage 2: executeEmergencyDisable with any non-zero gas/refund parameter reverts MissingOrExpiredPQApproval
        bytes memory execData = abi.encodeCall(AchPQSafeGuard.executeEmergencyDisable, ());
        _assertRecoveryRefundParamsBlocked(address(guard), execData, usdc);
        assertEq(usdc.balanceOf(attacker), 0);
        assertEq(attacker.balance, 0);

        // Legitimate zero-param execute succeeds
        assertTrue(safe.execTransaction(address(guard), 0, execData, SafeOperation.Operation.Call));

        // Stage 3: setGuard(address(0)) with any non-zero gas/refund parameter reverts MissingOrExpiredPQApproval
        bytes memory removeGuardData = abi.encodeWithSelector(guard.SET_GUARD_SELECTOR(), address(0));
        _assertRecoveryRefundParamsBlocked(address(safe), removeGuardData, usdc);
        assertEq(usdc.balanceOf(attacker), 0);
        assertEq(attacker.balance, 0);

        // Sanity check: DisposableSafeV141 handlePayment DOES pay ERC-20 & native refunds when legitimately PQ-approved
        bytes memory feeData = abi.encodeCall(DummyProtocolTarget.setFeeBps, (15));
        bytes32 approvedRefundHash = safe.getTransactionHash(
            address(executor), 0, feeData, SafeOperation.Operation.Call, 100_000, 10_000, 100, address(usdc), relayer, safe.nonce()
        );
        _approveTx(approvedRefundHash, block.timestamp + 1 hours, 0, 1);
        assertTrue(
            safe.execTransaction(
                address(executor), 0, feeData, SafeOperation.Operation.Call, 100_000, 10_000, 100, address(usdc), payable(relayer)
            )
        );
        assertGt(usdc.balanceOf(relayer), 0);

        uint256 relayerNativeBefore = relayer.balance;
        bytes memory feeData2 = abi.encodeCall(DummyProtocolTarget.setFeeBps, (20));
        bytes32 approvedNativeRefundHash = safe.getTransactionHash(
            address(executor), 0, feeData2, SafeOperation.Operation.Call, 100_000, 10_000, 1 gwei, address(0), relayer, safe.nonce()
        );
        _approveTx(approvedNativeRefundHash, block.timestamp + 1 hours, 0, 2);
        assertTrue(
            safe.execTransaction(
                address(executor), 0, feeData2, SafeOperation.Operation.Call, 100_000, 10_000, 1 gwei, address(0), payable(relayer)
            )
        );
        assertGt(relayer.balance, relayerNativeBefore);
    }

    function test_sol01_failedRecoveryExecutionRevertsRecoveryExecutionFailed_andOutOfOrderCheckAfterReverts() public {
        bytes memory queueData = abi.encodeCall(AchPQSafeGuard.queueEmergencyDisable, ());

        // Failed recovery execution must revert RecoveryExecutionFailed in checkAfterExecution
        vm.expectRevert(AchPQSafeGuard.RecoveryExecutionFailed.selector);
        safe.simulateFailedExecutionAfterCheck(address(guard), 0, queueData, SafeOperation.Operation.Call);

        // Calling checkAfterExecution when not in execution must revert UnexpectedTxHash
        bytes32 bogusHash = keccak256("out-of-order");
        vm.prank(address(safe));
        vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.UnexpectedTxHash.selector, bytes32(0), bogusHash));
        guard.checkAfterExecution(bogusHash, true);
    }

    function test_sol04_isSafeFallbackHandlerClearedReadsSafeStorageSlot() public {
        assertEq(guard.FALLBACK_HANDLER_SLOT(), keccak256("fallback_manager.handler.address"));
        assertEq(
            guard.FALLBACK_HANDLER_SLOT(),
            0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5
        );
        assertTrue(guard.isSafeFallbackHandlerCleared());

        // Set CompatibilityFallbackHandler (0xfd07...ec99) -> helper reports false
        safe.setFallbackHandlerForTest(0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99);
        assertFalse(guard.isSafeFallbackHandlerCleared());

        // Clear fallback handler to address(0) -> helper reports true
        safe.setFallbackHandlerForTest(address(0));
        assertTrue(guard.isSafeFallbackHandlerCleared());
    }

    function test_sol05_blocksDeadlineDowngradeAndPostConsumptionResurrection() public {
        bytes memory data = abi.encodeCall(DummyProtocolTarget.setFeeBps, (42));
        bytes32 txHash = _txHash(address(executor), 0, data, SafeOperation.Operation.Call, 0);

        uint256 dlShort = block.timestamp + 1 hours;
        uint256 dlLong = block.timestamp + 2 hours;
        uint256 dlLonger = block.timestamp + 3 hours;
        uint256 dlAfter = block.timestamp + 4 hours;

        // Submit longer deadline first
        _approveTx(txHash, dlLong, 0, 1);
        assertEq(guard.approvedTxDeadline(1, txHash), dlLong);

        // Replaying shorter deadline reverts DeadlineNotExtended
        {
            bytes32 shortDigest = guard.computeApprovalDigest(txHash, dlShort);
            bytes memory shortSig0 = _sign(keys[0], shortDigest);
            bytes memory shortSig1 = _sign(keys[1], shortDigest);
            vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.DeadlineNotExtended.selector, dlLong, dlShort));
            guard.approveTransaction(txHash, dlShort, 0, shortSig0, 1, shortSig1);
        }

        // Replaying equal deadline also reverts DeadlineNotExtended
        {
            bytes32 longDigest = guard.computeApprovalDigest(txHash, dlLong);
            bytes memory longSig0 = _sign(keys[0], longDigest);
            bytes memory longSig1 = _sign(keys[1], longDigest);
            vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.DeadlineNotExtended.selector, dlLong, dlLong));
            guard.approveTransaction(txHash, dlLong, 0, longSig0, 1, longSig1);
        }

        // Strictly extending deadline succeeds
        _approveTx(txHash, dlLonger, 0, 2);
        assertEq(guard.approvedTxDeadline(1, txHash), dlLonger);

        // Execute and consume approval
        assertTrue(safe.execTransaction(address(executor), 0, data, SafeOperation.Operation.Call));
        assertEq(guard.approvedTxDeadline(1, txHash), 0);
        assertTrue(guard.consumedTx(1, txHash));

        // Post-consumption resurrection (even with fresh valid signatures and longer deadline) reverts TxAlreadyConsumed
        {
            bytes32 afterDigest = guard.computeApprovalDigest(txHash, dlAfter);
            bytes memory afterSig0 = _sign(keys[0], afterDigest);
            bytes memory afterSig1 = _sign(keys[1], afterDigest);
            vm.expectRevert(abi.encodeWithSelector(AchPQSafeGuard.TxAlreadyConsumed.selector, txHash));
            guard.approveTransaction(txHash, dlAfter, 0, afterSig0, 1, afterSig1);
        }
    }
}
