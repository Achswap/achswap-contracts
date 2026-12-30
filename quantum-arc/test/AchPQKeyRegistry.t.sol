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
    address internal eve = address(0xE7E);
    address internal accountB = address(0xACCB);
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
        bytes32 staleDigest = registry.computeAttestDigest(alice, bytes32(pk1), 2, dl, payload, 1);
        bytes memory staleSig = _signDigest(pk1, staleDigest);
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.attest(alice, payload, dl, staleSig);
    }

    function test_revokeKey_requiresActivePQKey_andActsAsIrrevocableTombstone() public {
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

        // SOL-03: registerKey after revokeKey reverts KeyAlreadyInitialized (irrevocable PQ tombstone)
        bytes32 reRegDigest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(registry),
            registry.PURPOSE_REGISTER_POP(),
            2,
            dl,
            keccak256(abi.encode(alice, bytes32(pk3))),
            3
        );
        bytes memory reRegSig = _signDigest(pk3, reRegDigest);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AchPQKeyRegistry.KeyAlreadyInitialized.selector, alice));
        registry.registerKey(pk3, dl, reRegSig);

        assertEq(registry.activeKey(alice), bytes32(0));
        assertEq(registry.keyEpoch(alice), 2);
    }

    function test_attest_replayAndCrossChainAndExpiryProtection() public {
        uint256 dl = block.timestamp + 1 hours;
        _register(alice, pk1, dl);

        bytes32 payload = keccak256("hello-arc-pq");
        bytes32 attDigest = registry.computeAttestDigest(alice, bytes32(pk1), 1, dl, payload, 1);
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

    function test_sol02_attestDigestBindsAccountAndPublicKey_preventsCrossAccountSpoofingAndReplay() public {
        uint256 dl = block.timestamp + 1 hours;
        bytes32 payload = keccak256("shared-attestation-payload");

        // (a) Eve attesting the same payloadHash produces a DIFFERENT digest and NEVER marks Alice's digest
        _register(alice, pk1, dl);
        _register(eve, pk2, dl);

        bytes32 aliceDigest = registry.computeAttestDigest(alice, bytes32(pk1), 1, dl, payload, 1);
        bytes32 eveDigest = registry.computeAttestDigest(eve, bytes32(pk2), 1, dl, payload, 1);
        assertTrue(aliceDigest != eveDigest);

        bytes32 returnedEve = registry.attest(eve, payload, dl, _signDigest(pk2, eveDigest));
        assertEq(returnedEve, eveDigest);
        assertTrue(registry.attestationRecorded(eveDigest));
        assertFalse(registry.attestationRecorded(aliceDigest));

        // (b) Even when accountB shares the EXACT same PQ public key, nonce=1, and epoch=1 as Alice,
        //     replaying Alice's signature against accountB reverts InvalidPQSignature!
        _register(accountB, pk1, dl);
        assertEq(registry.activeKey(accountB), registry.activeKey(alice));
        assertEq(registry.nonces(accountB), registry.nonces(alice));
        assertEq(registry.keyEpoch(accountB), registry.keyEpoch(alice));

        bytes memory aliceSig = _signDigest(pk1, aliceDigest);
        vm.expectRevert(AchPQKeyRegistry.InvalidPQSignature.selector);
        registry.attest(accountB, payload, dl, aliceSig);
        assertFalse(registry.attestationRecorded(aliceDigest));

        // Alice's own attestation with that exact signature succeeds
        bytes32 returnedAlice = registry.attest(alice, payload, dl, aliceSig);
        assertEq(returnedAlice, aliceDigest);
        assertTrue(registry.attestationRecorded(aliceDigest));
    }

    function test_malformedLengthsAbsentPrecompileAndNonCanonicalReturnFailClosed() public {
        uint256 dl = block.timestamp + 1 hours;

        // 31-byte pk reverts InvalidPublicKeyLength
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AchPQVerifier.InvalidPublicKeyLength.selector, 31));
        registry.registerKey(new bytes(31), dl, new bytes(7856));

        // 7855-byte sig reverts InvalidSignatureLength
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AchPQVerifier.InvalidSignatureLength.selector, 7855));
        registry.registerKey(pk1, dl, new bytes(7855));

        // Hardening Note 2: non-canonical precompile word (e.g. 0x...02) reverts PrecompileCallFailed
        NonCanonicalPrecompileMock brokenPrecompile = new NonCanonicalPrecompileMock();
        vm.etch(AchPQVerifier.PQ_PRECOMPILE, address(brokenPrecompile).code);
        vm.prank(alice);
        vm.expectRevert(AchPQVerifier.PrecompileCallFailed.selector);
        registry.registerKey(pk1, dl, new bytes(7856));

        // Absent precompile (e.g. non-Arc chain with empty code at 0x1800..0004) fails closed
        vm.etch(AchPQVerifier.PQ_PRECOMPILE, "");
        vm.prank(alice);
        vm.expectRevert(AchPQVerifier.PrecompileCallFailed.selector);
        registry.registerKey(pk1, dl, new bytes(7856));
    }
}

/// @notice Malformed precompile returning a non-canonical bool word (2) to verify Hardening Note 2.
contract NonCanonicalPrecompileMock {
    fallback() external {
        assembly {
            mstore(0x00, 2)
            return(0x00, 0x20)
        }
    }
}
