// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AchPQVerifier} from "../src/AchPQVerifier.sol";
import {AchPQKeyRegistry} from "../src/AchPQKeyRegistry.sol";
import {AchPQSignatureEnforcer, ICirclePQRegistryRead} from "../src/AchPQSignatureEnforcer.sol";
import {MockArcPQPrecompile} from "./mocks/MockArcPQPrecompile.sol";

/// @notice Minimal Circle Official PQRegistry mock matching `circlefin/evm-key-registry-contracts` ABI.
contract MockCirclePQRegistry is ICirclePQRegistryRead {
    mapping(address => Registration[]) private _regs;

    function register(bytes32 scheme, bytes calldata payload) external {
        _regs[msg.sender].push(
            Registration({
                blockNumber: uint64(block.number),
                timestamp: uint64(block.timestamp),
                isRevocation: false,
                fromEOA: msg.sender == tx.origin,
                scheme: scheme,
                payload: payload
            })
        );
    }

    function revoke() external {
        _regs[msg.sender].push(
            Registration({
                blockNumber: uint64(block.number),
                timestamp: uint64(block.timestamp),
                isRevocation: true,
                fromEOA: msg.sender == tx.origin,
                scheme: bytes32(0),
                payload: ""
            })
        );
    }

    function registrationCount(address account) external view override returns (uint256) {
        return _regs[account].length;
    }

    function getRegistration(address account, uint256 index) external view override returns (Registration memory) {
        return _regs[account][index];
    }
}

/// @notice Minimal reentrancy harness simulating DelegationManager calling beforeHook.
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
    MockCirclePQRegistry internal circleRegistry;
    AchPQSignatureEnforcer internal enforcer;
    ReentrantDelegationManagerMock internal dm;
    MockArcPQPrecompile internal mockHelper;

    address internal aliceOwnerEoa = address(0xA11CE000);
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
        circleRegistry = new MockCirclePQRegistry();
        enforcer = new AchPQSignatureEnforcer(address(dm));
        dm.setEnforcer(enforcer);
    }

    function _pinnedTerms(bytes32 pk, uint256 minEpoch) internal pure returns (bytes memory) {
        return abi.encode(uint8(0), pk, minEpoch, address(0), address(0));
    }

    function _achSwapRegTerms(uint256 minEpoch, address subject) internal view returns (bytes memory) {
        return abi.encode(uint8(1), bytes32(0), minEpoch, address(registry), subject);
    }

    function _circleRegTerms(uint256 minEpoch, address subject) internal view returns (bytes memory) {
        return abi.encode(uint8(2), bytes32(0), minEpoch, address(circleRegistry), subject);
    }

    function _sign(bytes32 pk, bytes32 digest) internal view returns (bytes memory) {
        return mockHelper.makeMockSignature(abi.encodePacked(pk), abi.encodePacked(digest));
    }

    function _registerOnAchSwap(address who, bytes32 pk) internal {
        uint256 dl = block.timestamp + 1 hours;
        uint256 nonce = registry.nonces(who);
        uint256 nextEpoch = registry.keyEpoch(who) + 1;
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_REGISTER_POP(),
            nonce,
            dl,
            keccak256(abi.encode(who, pk)),
            nextEpoch
        );
        bytes memory sig = _sign(pk, digest);
        vm.prank(who);
        registry.registerKey(abi.encodePacked(pk), dl, sig);
    }

    function test_onlyDelegationManagerCanInvokeHooks() public {
        bytes memory terms = _pinnedTerms(pk1, 1);
        bytes memory args = abi.encode(uint256(1), block.timestamp + 300, new bytes(7856));

        vm.prank(rogueRelayer);
        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.OnlyDelegationManager.selector, rogueRelayer));
        enforcer.beforeHook(terms, args, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_rejectsBatchOrDelegateCallExecutionModes() public {
        bytes memory terms = _pinnedTerms(pk1, 1);
        bytes memory args = abi.encode(uint256(1), block.timestamp + 300, new bytes(7856));
        bytes32 batchMode = bytes32(uint256(1) << 248);

        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.UnsupportedExecutionMode.selector, batchMode));
        dm.callBeforeHook(terms, args, batchMode, swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_pinnedKeyMode_validExec_andBlocksReplayCrossAccountCrossRedeemerAndCalldataTamper() public {
        uint256 dl = block.timestamp + 300;
        bytes memory terms = _pinnedTerms(pk1, 1);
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

        // Same-nonce replay immediately reverts NonceAlreadyUsed
        vm.expectRevert(
            abi.encodeWithSelector(AchPQSignatureEnforcer.NonceAlreadyUsed.selector, aliceAccount, delHashA, 7)
        );
        dm.callBeforeHook(terms, args, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_achSwapRegistryMode_invalidatesImmediatelyOnKeyRotationOrRevocation() public {
        _registerOnAchSwap(aliceOwnerEoa, pk1);
        uint256 dl = block.timestamp + 300;
        // Look up owner EOA keySubject on behalf of HybridDeleGator smart account (aliceAccount)
        bytes memory terms = _achSwapRegTerms(1, aliceOwnerEoa);

        // Valid under epoch 1
        bytes32 digest1 = enforcer.computeExecutionDigest(
            delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 1, dl, 1
        );
        dm.callBeforeHook(terms, abi.encode(uint256(1), dl, _sign(pk1, digest1)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // Rotate Alice's PQ key to pk2 (epoch becomes 2)
        bytes32 rotDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(registry), registry.PURPOSE_ROTATE(), 1, dl,
            keccak256(abi.encode(aliceOwnerEoa, pk1, pk2)), 1
        );
        bytes32 popDigest = AchPQVerifier.computeDigestV1(
            block.chainid, address(registry), registry.PURPOSE_ROTATE_POP(), 1, dl,
            keccak256(abi.encode(aliceOwnerEoa, pk2)), 2
        );
        registry.rotateKey(aliceOwnerEoa, abi.encodePacked(pk2), dl, _sign(pk1, rotDigest), _sign(pk2, popDigest));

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
            keccak256(abi.encode(aliceOwnerEoa, pk2)), 2
        );
        registry.revokeKey(aliceOwnerEoa, dl, _sign(pk2, revDigest));

        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.RegistryKeyNotActive.selector, aliceOwnerEoa));
        dm.callBeforeHook(terms, abi.encode(uint256(4), dl, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_circleOfficialPQRegistryMode_eoaLookupRotationRevocationAndSchemeValidation() public {
        uint256 dl = block.timestamp + 300;
        bytes memory terms = _circleRegTerms(1, aliceOwnerEoa);
        bytes32 scheme = enforcer.CIRCLE_SCHEME_SLH_DSA_SHA2_128S();

        // 1. Unregistered EOA reverts RegistryKeyNotActive
        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.RegistryKeyNotActive.selector, aliceOwnerEoa));
        dm.callBeforeHook(terms, abi.encode(uint256(1), dl, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // 2. Register pk1 on Circle Official PQRegistry from owner EOA (count = 1 => activeEpoch = 1)
        vm.prank(aliceOwnerEoa);
        circleRegistry.register(scheme, abi.encodePacked(pk1));

        {
            (bytes32 resolvedPk, uint256 resolvedEpoch) = enforcer.resolveKeyAndEpoch(terms, aliceAccount);
            assertEq(resolvedPk, pk1);
            assertEq(resolvedEpoch, 1);

            bytes32 digest1 = enforcer.computeExecutionDigest(
                delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 1, dl, 1
            );
            dm.callBeforeHook(terms, abi.encode(uint256(1), dl, _sign(pk1, digest1)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
        }

        // 3. Rotate on Circle PQRegistry to pk2 (count = 2 => activeEpoch = 2) -> old epoch 1 sig fails!
        vm.prank(aliceOwnerEoa);
        circleRegistry.register(scheme, abi.encodePacked(pk2));

        {
            bytes32 staleDigest = enforcer.computeExecutionDigest(
                delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 2, dl, 1
            );
            bytes memory staleArgs = abi.encode(uint256(2), dl, _sign(pk1, staleDigest));
            vm.expectRevert(AchPQSignatureEnforcer.InvalidPQSignature.selector);
            dm.callBeforeHook(terms, staleArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

            bytes32 digest2 = enforcer.computeExecutionDigest(
                delHashA, aliceAccount, relayer, bytes32(0), swapCalldata, 3, dl, 2
            );
            dm.callBeforeHook(terms, abi.encode(uint256(3), dl, _sign(pk2, digest2)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
        }

        // 4. Unsupported scheme reverts UnsupportedRegistryScheme
        bytes32 wrongScheme = bytes32(uint256(0x9999));
        vm.prank(aliceOwnerEoa);
        circleRegistry.register(wrongScheme, abi.encodePacked(pk2));
        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.UnsupportedRegistryScheme.selector, wrongScheme));
        dm.callBeforeHook(terms, abi.encode(uint256(4), dl, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // 5. Revoke on Circle PQRegistry reverts RegistryKeyRevoked
        vm.prank(aliceOwnerEoa);
        circleRegistry.revoke();
        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.RegistryKeyRevoked.selector, aliceOwnerEoa));
        dm.callBeforeHook(terms, abi.encode(uint256(5), dl, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_expiredDeadlineAndAmbiguousTermsRevert() public {
        uint256 expired = block.timestamp - 1;
        bytes memory terms = _pinnedTerms(pk1, 1);
        vm.expectRevert(abi.encodeWithSelector(AchPQSignatureEnforcer.DeadlineExpired.selector, expired, block.timestamp));
        dm.callBeforeHook(terms, abi.encode(uint256(1), expired, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        bytes memory ambiguousPinned = abi.encode(uint8(0), pk1, uint256(1), address(registry), address(0));
        vm.expectRevert(AchPQSignatureEnforcer.AmbiguousTerms.selector);
        dm.callBeforeHook(ambiguousPinned, abi.encode(uint256(1), block.timestamp + 60, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        bytes memory ambiguousCircle = abi.encode(uint8(2), pk1, uint256(1), address(circleRegistry), aliceOwnerEoa);
        vm.expectRevert(AchPQSignatureEnforcer.AmbiguousTerms.selector);
        dm.callBeforeHook(ambiguousCircle, abi.encode(uint256(1), block.timestamp + 60, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        bytes memory invalidMode = abi.encode(uint8(9), bytes32(0), uint256(1), address(registry), address(0));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(invalidMode, abi.encode(uint256(1), block.timestamp + 60, new bytes(7856)), bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_sol06_rejectsInvalidTermsLengthAndZeroMinKeyEpoch() public {
        uint256 dl = block.timestamp + 300;
        bytes memory dummyArgs = abi.encode(uint256(1), dl, new bytes(7856));

        // 1. Shorter than 160 bytes (96 bytes legacy) reverts InvalidTerms
        bytes memory shortTerms = abi.encode(pk1, uint256(1), address(0));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(shortTerms, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // 2. Longer than 160 bytes (161 bytes with trailing padding) reverts InvalidTerms in beforeAllHook AND beforeHook
        bytes memory paddedTerms = abi.encodePacked(_pinnedTerms(pk1, 1), bytes1(0x00));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(paddedTerms, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        vm.prank(address(dm));
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        enforcer.beforeHook(paddedTerms, dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        // 3. minKeyEpoch == 0 reverts InvalidTerms across all modes
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(_pinnedTerms(pk1, 0), dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);

        _registerOnAchSwap(aliceAccount, pk1);
        vm.expectRevert(AchPQSignatureEnforcer.InvalidTerms.selector);
        dm.callBeforeHook(_achSwapRegTerms(0, address(0)), dummyArgs, bytes32(0), swapCalldata, delHashA, aliceAccount, relayer);
    }

    function test_sol06_dualEnforcerCaveatsOnSameDelegationUseIndependentNonces() public {
        uint256 dl = block.timestamp + 300;
        uint256 sharedNonce = 1;

        bytes memory termsA = _pinnedTerms(pk1, 1);
        bytes memory termsB = _pinnedTerms(pk2, 1);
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
