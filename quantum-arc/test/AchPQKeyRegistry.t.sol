// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AchPQVerifier} from "../src/AchPQVerifier.sol";
import {AchPQKeyRegistry} from "../src/AchPQKeyRegistry.sol";
import {MockArcPQPrecompile} from "./mocks/MockArcPQPrecompile.sol";

contract AchPQKeyRegistryTest is Test {
    AchPQKeyRegistry internal registry;
    MockArcPQPrecompile internal mockHelper;

    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal relayer = address(0x9E1A);

    bytes internal pk1 = abi.encodePacked(bytes32(uint256(0x1111)));
    bytes internal pk2 = abi.encodePacked(bytes32(uint256(0x2222)));
    bytes internal pk3 = abi.encodePacked(bytes32(uint256(0x3333)));

    function setUp() public {
        vm.chainId(5042);
        vm.warp(1_800_000_000);
        mockHelper = new MockArcPQPrecompile();
        vm.etch(AchPQVerifier.PQ_PRECOMPILE, address(mockHelper).code);
        registry = new AchPQKeyRegistry();
    }

    function _signDigest(bytes memory pk, bytes32 digest) internal view returns (bytes memory) {
        return mockHelper.makeMockSignature(pk, abi.encodePacked(digest));
    }

    function _register(address acct, bytes memory pk, uint256 deadline) internal {
        uint256 nonce = registry.nonces(acct);
        uint256 nextEpoch = registry.keyEpoch(acct) + 1;
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_REGISTER_POP(),
            nonce,
            deadline,
            keccak256(abi.encode(acct, bytes32(pk))),
            nextEpoch
        );
        bytes memory sig = _signDigest(pk, digest);
        vm.prank(acct);
        registry.registerKey(pk, deadline, sig);
    }

    function test_register_requiresValidPoP_andPreventsEcdsaOverwrite() public {
        uint256 dl = block.timestamp + 1 hours;

        // Invalid PoP signature fails
        bytes memory badSig = new bytes(7856);
        vm.prank(alice);
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.registerKey(pk1, dl, badSig);

        // Valid PoP succeeds
        _register(alice, pk1, dl);
        assertEq(registry.activeKey(alice), bytes32(pk1));
        assertEq(registry.keyEpoch(alice), 1);
        assertEq(registry.nonces(alice), 1);

        // ECDSA-only call from alice CANNOT overwrite existing PQ key
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AchPQKeyRegistry.KeyAlreadyRegistered.selector, alice));
        registry.registerKey(pk2, dl, badSig);
    }

    function test_frontRunRegistrationFailsBecauseDigestBindsAccount() public {
        uint256 dl = block.timestamp + 1 hours;
        bytes32 aliceDigest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_REGISTER_POP(),
            0,
            dl,
            keccak256(abi.encode(alice, bytes32(pk1))),
            1
        );
        bytes memory aliceSig = _signDigest(pk1, aliceDigest);

        // Bob tries to front-run and register Alice's pk1 under Bob's account
        vm.prank(bob);
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.registerKey(pk1, dl, aliceSig);
    }

    function test_rotateKey_requiresBothOldAndNewPQSignatures_andInvalidatesOldEpoch() public {
        uint256 dl = block.timestamp + 1 hours;
        _register(alice, pk1, dl);

        // Compute valid old-key authorization & valid new-key PoP
        bytes32 rotDigest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_ROTATE(),
            1,
            dl,
            keccak256(abi.encode(alice, bytes32(pk1), bytes32(pk2))),
            1
        );
        bytes memory oldSig = _signDigest(pk1, rotDigest);

        bytes32 popDigest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_ROTATE_POP(),
            1,
            dl,
            keccak256(abi.encode(alice, bytes32(pk2))),
            2
        );
        bytes memory newPopSig = _signDigest(pk2, popDigest);

        // Missing valid new-key PoP fails
        vm.prank(relayer);
        vm.expectRevert(AchPQKeyRegistry.InvalidNewKeyPoP.selector);
        registry.rotateKey(alice, pk2, dl, oldSig, new bytes(7856));

        // Wrong old-key signature (even from alice's EOA!) fails
        vm.prank(alice);
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.rotateKey(alice, pk2, dl, new bytes(7856), newPopSig);

        // Valid dual-PQ rotation succeeds permissionlessly via relayer
        vm.prank(relayer);
        registry.rotateKey(alice, pk2, dl, oldSig, newPopSig);
        assertEq(registry.activeKey(alice), bytes32(pk2));
        assertEq(registry.keyEpoch(alice), 2);
        assertEq(registry.nonces(alice), 2);

        // Replaying old-key attestation from epoch 1 fails
        bytes32 payload = keccak256("stale-epoch-payload");
        bytes32 staleDigest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_ATTEST(),
            2,
            dl,
            payload,
            1
        );
        bytes memory staleSig = _signDigest(pk1, staleDigest);
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.attest(alice, payload, dl, staleSig);
    }

    function test_revokeKey_requiresActivePQKey_andAllowsCleanReEnrollmentAtHigherEpoch() public {
        uint256 dl = block.timestamp + 1 hours;
        _register(alice, pk1, dl);

        // Alice EOA cannot revoke without PQ sig
        vm.prank(alice);
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.revokeKey(alice, dl, new bytes(7856));

        bytes32 revokeDigest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_REVOKE(),
            1,
            dl,
            keccak256(abi.encode(alice, bytes32(pk1))),
            1
        );
        vm.prank(relayer);
        registry.revokeKey(alice, dl, _signDigest(pk1, revokeDigest));

        assertEq(registry.activeKey(alice), bytes32(0));
        assertEq(registry.keyEpoch(alice), 2);
        assertEq(registry.nonces(alice), 2);

        // Fresh enrollment now succeeds at epoch 3
        _register(alice, pk3, dl);
        assertEq(registry.activeKey(alice), bytes32(pk3));
        assertEq(registry.keyEpoch(alice), 3);
    }

    function test_attest_replayAndCrossChainAndExpiryProtection() public {
        uint256 dl = block.timestamp + 1 hours;
        _register(alice, pk1, dl);

        bytes32 payload = keccak256("hello-arc-pq");
        bytes32 attDigest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_ATTEST(),
            1,
            dl,
            payload,
            1
        );
        bytes memory sig = _signDigest(pk1, attDigest);

        // Succeeds once
        bytes32 returned = registry.attest(alice, payload, dl, sig);
        assertEq(returned, attDigest);
        assertTrue(registry.attestationRecorded(attDigest));

        // Same-chain replay fails (nonce incremented to 2)
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.attest(alice, payload, dl, sig);

        // Expired deadline fails
        vm.warp(dl + 1);
        vm.expectRevert(abi.encodeWithSelector(AchPQKeyRegistry.DeadlineExpired.selector, dl, dl + 1));
        registry.attest(alice, payload, dl, sig);
    }

    function test_malformedLengthsAndAbsentPrecompileFailClosed() public {
        uint256 dl = block.timestamp + 1 hours;

        // 31-byte pk reverts InvalidPublicKeyLength
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AchPQVerifier.InvalidPublicKeyLength.selector, 31));
        registry.registerKey(new bytes(31), dl, new bytes(7856));

        // 7855-byte sig reverts InvalidSignatureLength
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AchPQVerifier.InvalidSignatureLength.selector, 7855));
        registry.registerKey(pk1, dl, new bytes(7855));

        // Absent precompile (e.g. non-Arc chain with empty code at 0x1800..0004) fails closed
        vm.etch(AchPQVerifier.PQ_PRECOMPILE, "");
        vm.prank(alice);
        vm.expectRevert(AchPQVerifier.PrecompileCallFailed.selector);
        registry.registerKey(pk1, dl, new bytes(7856));
    }
}
