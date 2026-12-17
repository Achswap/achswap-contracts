// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AchPQVerifier} from "../src/AchPQVerifier.sol";
import {AchPQSafeGuard, ISafeGuardV141, ISafeV141, SafeOperation} from "../src/AchPQSafeGuard.sol";
import {MockArcPQPrecompile} from "./mocks/MockArcPQPrecompile.sol";

/// @notice Disposable Safe v1.4.1 execution harness reproducing Safe v1.4.1's exact
///         nonce-increment-before-checkTransaction and checkAfterExecution lifecycle.
contract DisposableSafeV141 is ISafeV141 {
    uint256 public override nonce;
    address public guard;
    mapping(address => bool) public modules;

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

    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        SafeOperation.Operation operation
    ) external returns (bool success) {
        uint256 txNonce = nonce;
        bytes32 txHash = getTransactionHash(
            to, value, data, operation, 0, 0, 0, address(0), address(0), txNonce
        );
        // Safe v1.4.1 increments nonce BEFORE calling checkTransaction!
        nonce = txNonce + 1;

        address g = guard;
        if (g != address(0)) {
            ISafeGuardV141(g).checkTransaction(
                to, value, data, operation, 0, 0, 0, address(0), payable(address(0)), "", msg.sender
            );
        }

        if (operation == SafeOperation.Operation.Call) {
            (success,) = to.call{value: value}(data);
        } else {
            (success,) = to.delegatecall(data);
        }

        if (g != address(0)) {
            ISafeGuardV141(g).checkAfterExecution(txHash, success);
        }
    }

    /// @dev Helper only for initial setup before guard is attached.
    function initGuard(address _guard) external {
        require(guard == address(0), "guard already set");
        require(AchPQSafeGuard(_guard).supportsInterface(0xe6d7a83a), "invalid guard");
        guard = _guard;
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

        // Independent recoveryCanceler cancels immediately!
        vm.prank(canceler);
        guard.cancelEmergencyDisable();
        assertEq(guard.recoveryQueuedAt(), 0);

        // Compromised ECDSA re-queues; now 2-of-3 PQ quorum cancels permissionlessly!
        assertTrue(safe.execTransaction(address(guard), 0, queueData, SafeOperation.Operation.Call));
        uint256 dl = block.timestamp + 1 hours;
        bytes32 cancelDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(guard), guard.PURPOSE_CANCEL_RECOVERY(), 0, dl,
            keccak256(abi.encode(address(safe), guard.recoveryQueuedAt(), guard.recoveryUnlockTime())), 1
        );
        guard.cancelEmergencyDisableWithPQ(dl, 0, _sign(keys[0], cancelDigest), 2, _sign(keys[2], cancelDigest));
        assertEq(guard.recoveryQueuedAt(), 0);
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
}
