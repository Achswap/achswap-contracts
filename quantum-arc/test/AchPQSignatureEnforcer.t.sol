// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AchPQVerifier} from "../src/AchPQVerifier.sol";
import {AchPQKeyRegistry} from "../src/AchPQKeyRegistry.sol";
import {AchPQSignatureEnforcer} from "../src/AchPQSignatureEnforcer.sol";
import {MockArcPQPrecompile} from "./mocks/MockArcPQPrecompile.sol";

/// @notice Minimal reentrancy harness simulating DelegationManager calling beforeHook twice.
contract ReentrantDelegationManagerMock {
    AchPQSignatureEnforcer public enforcer;

    function setEnforcer(AchPQSignatureEnforcer e) external {
        enforcer = e;
    }

    function callBeforeHook(
        bytes calldata terms,
        bytes calldata args,
        bytes32 mode,
        bytes calldata execCalldata,
        bytes32 delegationHash,
        address delegator,
        address redeemer
    ) external {
        enforcer.beforeAllHook(terms, args, mode, execCalldata, delegationHash, delegator, redeemer);
        enforcer.beforeHook(terms, args, mode, execCalldata, delegationHash, delegator, redeemer);
        enforcer.afterHook(terms, args, mode, execCalldata, delegationHash, delegator, redeemer);
        enforcer.afterAllHook(terms, args, mode, execCalldata, delegationHash, delegator, redeemer);
    }
}

contract AchPQSignatureEnforcerTest is Test {
    AchPQKeyRegistry internal registry;
    AchPQSignatureEnforcer internal enforcer;
    ReentrantDelegationManagerMock internal dm;
    MockArcPQPrecompile internal mockHelper;

    address internal aliceAccount = address(0xA11CE001);
    address internal bobAccount = address(0xB0B00002);
    address internal relayer = address(0x9E1A);
    address internal rogueRelayer = address(0xBAD1);

    bytes32 internal pk1 = bytes32(uint256(0x1111));
    bytes32 internal pk2 = bytes32(uint256(0x2222));

    bytes32 internal delHashA = keccak256("delegation-A");
    bytes32 internal delHashB = keccak256("delegation-B");
    bytes internal swapCalldata = hex"deadbeef00112233";

    function setUp() public {
        vm.chainId(5042);
        vm.warp(1_800_000_000);
        mockHelper = new MockArcPQPrecompile();
        vm.etch(AchPQVerifier.PQ_PRECOMPILE, address(mockHelper).code);

        dm = new ReentrantDelegationManagerMock();
        registry = new AchPQKeyRegistry();
        enforcer = new AchPQSignatureEnforcer(address(dm));
        dm.setEnforcer(enforcer);
    }

    function _sign(bytes32 pk, bytes32 digest) internal view returns (bytes memory) {
        return mockHelper.makeMockSignature(abi.encodePacked(pk), abi.encodePacked(digest));
    }

    function _registerAlice(bytes32 pk) internal {
        uint256 dl = block.timestamp + 1 hours;
        uint256 nonce = registry.nonces(aliceAccount);
        uint256 nextEpoch = registry.keyEpoch(aliceAccount) + 1;
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_REGISTER_POP(),
            nonce,
            dl,
            keccak256(abi.encode(aliceAccount, pk)),
            nextEpoch
        );
        bytes memory sig = _sign(pk, digest);
        vm.prank(aliceAccount);
        registry.registerKey(abi.encodePacked(pk), dl, sig);
    }

    function test_onlyDelegationManagerCanInvokeHooks() public {
        bytes memory terms = abi.encode(pk1, uint256(1), address(0));
        bytes memory args = abi.encode(uint256(1), block.timestamp + 300, new bytes(7856));

        vm.prank(rogueRelayer);
        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.OnlyDelegationManager.selector, rogueRelayer));
        enforcer.beforeHook(terms, args, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_rejectsBatchOrDelegateCallExecutionModes() public {
        bytes memory terms = abi.encode(pk1, uint256(1), address(0));
        bytes memory args = abi.encode(uint256(1), block.timestamp + 300, new bytes(7856));
        bytes32 batchMode = bytes32(uint256(1) << 248);

        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.UnsupportedExecutionMode.selector, batchMode));
        dm.callBeforeHook(terms, args, batchMode, swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_pinnedKeyMode_validExec_andBlocksReplayCrossAccountCrossRedeemerAndCalldataTamper() public {
        uint256 dl = block.timestamp + 300;
        bytes memory terms = abi.encode(pk1, uint256(1), address(0));
        bytes32 digest = enforcer.computeExecutionDigest(
            delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 7, dl, 1
        );
        bytes memory sig = _sign(pk1, digest);
        bytes memory args = abi.encode(uint256(7), dl, sig);

        // Cross-account replay (Bob using Alice's sig) fails
        vm.expectRevert(AchPQSignatureEnforcer.InvalidPQSignature.selector);
        dm.callBeforeHook(terms, args, bytes32(0), swapCalldata, delHashA, bobAccount, relayer);

        // Cross-redeemer replay (rogueRelayer) fails
        vm.expectRevert(AchPQSignatureEnforcer.InvalidPQSignature.selector);
        dm.callBeforeHook(terms, args, bytes32(0), swapCalldata, delHashA, aliceAccount, rogueRelayer);

        // Cross-delegation replay (delHashB) fails
        vm.expectRevert(AchPQSignatureEnforcer.InvalidPQSignature.selector);
        dm.callBeforeHook(terms, args, bytes32(0), swapCalldata, delHashB, aliceAccount, relayer);

        // Calldata tampering fails
        vm.expectRevert(AchPQSignatureEnforcer.InvalidPQSignature.selector);
        dm.callBeforeHook(terms, args, bytes32(0), hex"deadbeef00112234", delHashA, aliceAccount, relayer);

        // Legitimate execution succeeds
        dm.callBeforeHook(terms, args, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
        assertTrue(enforcer.usedNonces(aliceAccount, delHashA, keccak256(terms), 7));

        // Same-nonce replay / nonce-race immediately reverts NonceAlreadyUsed
        vm.expectRevert(
            abi.encodeWithSelector(AchPQSignatureEnforcer.NonceAlreadyUsed.selector, aliceAccount, delHashA, 7)
        );
        dm.callBeforeHook(terms, args, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_registryBackedMode_invalidatesImmediatelyOnKeyRotationOrRevocation() public {
        _registerAlice(pk1);
        uint256 dl = block.timestamp + 300;
        bytes memory terms = abi.encode(bytes32(0), uint256(1), address(registry));

        // Valid under epoch 1
        bytes32 digest1 = enforcer.computeExecutionDigest(
            delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 1, dl, 1
        );
        dm.callBeforeHook(terms, abi.encode(uint256(1), dl, _sign(pk1, digest1)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // Rotate Alice's PQ key to pk2 (epoch becomes 2)
        bytes32 rotDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(registry), registry.PURPOSE_ROTATE(), 1, dl,
            keccak256(abi.encode(aliceAccount, pk1, pk2)), 1
        );
        bytes32 popDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(registry), registry.PURPOSE_ROTATE_POP(), 1, dl,
            keccak256(abi.encode(aliceAccount, pk2)), 2
        );
        registry.rotateKey(aliceAccount, abi.encodePacked(pk2), dl, _sign(pk1, rotDigest), _sign(pk2, popDigest));

        // Signature from old key pk1 (epoch 1) fails
        bytes32 staleDigest = enforcer.computeExecutionDigest(
            delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 2, dl, 1
        );
        bytes memory staleArgs = abi.encode(uint256(2), dl, _sign(pk1, staleDigest));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidPQSignature.selector);
        dm.callBeforeHook(terms, staleArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // Signature from new key pk2 (epoch 2) succeeds
        bytes32 digest2 = enforcer.computeExecutionDigest(
            delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 3, dl, 2
        );
        dm.callBeforeHook(terms, abi.encode(uint256(3), dl, _sign(pk2, digest2)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // Revoke key -> any redemption immediately reverts RegistryKeyNotActive
        bytes32 revDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(registry), registry.PURPOSE_REVOKE(), 2, dl,
            keccak256(abi.encode(aliceAccount, pk2)), 2
        );
        registry.revokeKey(aliceAccount, dl, _sign(pk2, revDigest));

        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.RegistryKeyNotActive.selector, aliceAccount));
        dm.callBeforeHook(terms, abi.encode(uint256(4), dl, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_expiredDeadlineAndAmbiguousTermsRevert() public {
        uint256 expired = block.timestamp - 1;
        bytes memory terms = abi.encode(pk1, uint256(1), address(0));
        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.DeadlineExpired.selector, expired, block.timestamp));
        dm.callBeforeHook(terms, abi.encode(uint256(1), expired, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        bytes memory ambiguous = abi.encode(pk1, uint256(1), address(registry));
        vm.expectRevert(AchPQSignatureEnforcer.AmbiguousTerms.selector);
        dm.callBeforeHook(ambiguous, abi.encode(uint256(1), block.timestamp + 60, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_sol06_rejectsInvalidTermsLengthAndZeroMinKeyEpoch() public {
        uint256 dl = block.timestamp + 300;
        bytes memory dummyArgs = abi.encode(uint256(1), dl, new bytes(7856));

        // 1. Shorter than 96 bytes (64 bytes) reverts InvalidTerms
        bytes memory shortTerms = abi.encode(pk1, uint256(1));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(shortTerms, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // 2. Longer than 96 bytes (97 bytes with trailing padding) reverts InvalidTerms in beforeAllHook AND beforeHook
        bytes memory paddedTerms = abi.encodePacked(abi.encode(pk1, uint256(1), address(0)), bytes1(0x00));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(paddedTerms, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        vm.prank(address(dm));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        enforcer.beforeHook(paddedTerms, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // 3. minKeyEpoch == 0 reverts InvalidTerms in pinned-key mode
        bytes memory zeroEpochPinned = abi.encode(pk1, uint256(0), address(0));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(zeroEpochPinned, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // 4. minKeyEpoch == 0 reverts InvalidTerms in registry-backed mode
        _registerAlice(pk1);
        bytes memory zeroEpochRegistry = abi.encode(bytes32(0), uint256(0), address(registry));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(zeroEpochRegistry, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_sol06_dualEnforcerCaveatsOnSameDelegationUseIndependentNonces() public {
        uint256 dl = block.timestamp + 300;
        uint256 sharedNonce = 1;

        bytes memory termsA = abi.encode(pk1, uint256(1), address(0));
        bytes memory termsB = abi.encode(pk2, uint256(1), address(0));
        assertTrue(keccak256(termsA) != keccak256(termsB));

        bytes32 digest = enforcer.computeExecutionDigest(
            delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, sharedNonce, dl, 1
        );
        bytes memory argsA = abi.encode(sharedNonce, dl, _sign(pk1, digest));
        bytes memory argsB = abi.encode(sharedNonce, dl, _sign(pk2, digest));

        // Caveat A consumes pqNonce = 1 under keccak256(termsA)
        dm.callBeforeHook(termsA, argsA, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
        assertTrue(enforcer.usedNonces(aliceAccount, delHashA, keccak256(termsA), sharedNonce));
        assertFalse(enforcer.usedNonces(aliceAccount, delHashA, keccak256(termsB), sharedNonce));

        // Caveat B on the SAME delegation can ALSO consume pqNonce = 1 under keccak256(termsB) without colliding!
        dm.callBeforeHook(termsB, argsB, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
        assertTrue(enforcer.usedNonces(aliceAccount, delHashA, keccak256(termsB), sharedNonce));

        // Replaying Caveat A or Caveat B with pqNonce = 1 reverts NonceAlreadyUsed
        vm.expectRevert(
            abi.encodeWithSelector(AchPQSignatureEnforcer.NonceAlreadyUsed.selector, aliceAccount, delHashA, sharedNonce)
        );
        dm.callBeforeHook(termsA, argsA, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        vm.expectRevert(
            abi.encodeWithSelector(AchPQSignatureEnforcer.NonceAlreadyUsed.selector, aliceAccount, delHashA, sharedNonce)
        );
        dm.callBeforeHook(termsB, argsB, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }
}
