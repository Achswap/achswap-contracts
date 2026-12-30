// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AchPQVerifier} from "./AchPQVerifier.sol";

/// @title AchPQKeyRegistry
/// @author AchSwap Research
/// @notice Zero-custody, permissionless SLH-DSA-SHA2-128s key registry and sandbox
///         attestation contract on Arc Mainnet (chainId 5042).
/// @dev Security lifecycle invariants (Gate G4):
///      1. Enrollment is ONE-TIME via ECDSA and requires Proof of Possession (PoP) by
///         the PQ key bound to (account, chainId, address(this), nonce, deadline, keyEpoch).
///         NOTE: Initial enrollment is only as trustworthy as the enrolling account's
///         existing authentication (e.g., ECDSA).
///      2. Once a PQ key has EVER been enrolled for an account (`keyEpoch[account] != 0`),
///         ECDSA-only calls CANNOT overwrite, re-register, rotate, or revoke it. Rotation
///         requires BOTH authorization by the active PQ key AND Proof of Possession by the
///         new PQ key. Revocation requires authorization by the active PQ key and leaves an
///         irrevocable PQ tombstone so compromised ECDSA keys can never back-run `revokeKey`
///         with `registerKey` (use `rotateKey` to transition keys).
///      3. Every registration, rotation, and revocation increments `keyEpoch[account]`
///         and `nonces[account]`, cleanly invalidating prior-epoch signatures.
///      4. Recovery policy disclosure: This registry intentionally provides NO ECDSA
///         override/backdoor. Losing the registered PQ private key permanently prevents
///         rotating or revoking that account's entry in this registry.
///      5. Attestations prove cryptographic validity of (digest, publicKey) bound to
///         (account, publicKey, payloadHash) — NOT real-world identity or wallet-wide
///         post-quantum security.
contract AchPQKeyRegistry {
    string public constant PURPOSE_REGISTER_POP = "ACH_PQ_KEY_REGISTER_POP";
    string public constant PURPOSE_ROTATE = "ACH_PQ_KEY_ROTATE";
    string public constant PURPOSE_ROTATE_POP = "ACH_PQ_KEY_ROTATE_POP";
    string public constant PURPOSE_REVOKE = "ACH_PQ_KEY_REVOKE";
    string public constant PURPOSE_ATTEST = "ACH_PQ_ATTESTATION";

    mapping(address => bytes32) private _activeKey;
    mapping(address => uint256) public keyEpoch;
    mapping(address => uint256) public nonces;
    mapping(bytes32 => bool) public attestationRecorded;

    event PQKeyRegistered(address indexed account, bytes32 indexed publicKey, uint256 indexed keyEpoch, uint256 nonce);
    event PQKeyRotated(
        address indexed account,
        bytes32 indexed oldPublicKey,
        bytes32 indexed newPublicKey,
        uint256 newKeyEpoch,
        uint256 nonce
    );
    event PQKeyRevoked(address indexed account, bytes32 indexed oldPublicKey, uint256 newKeyEpoch, uint256 nonce);
    event PQAttested(
        address indexed account,
        bytes32 indexed publicKey,
        bytes32 indexed payloadHash,
        uint256 keyEpoch,
        uint256 nonce
    );

    error KeyAlreadyRegistered(address account);
    error KeyAlreadyInitialized(address account);
    error KeyNotRegistered(address account);
    error ZeroPublicKey();
    error SamePublicKey();
    error DeadlineExpired(uint256 deadline, uint256 currentTime);
    error InvalidPQSignature();
    error InvalidNewKeyPoP();

    /// @notice Returns the active 32-byte SLH-DSA-SHA2-128s public key for `account`, or empty bytes if unregistered.
    function activeKeyBytes(address account) external view returns (bytes memory) {
        bytes32 k = _activeKey[account];
        if (k == bytes32(0)) return "";
        return abi.encodePacked(k);
    }

    /// @notice Returns the active 32-byte public key as bytes32 (bytes32(0) if unregistered).
    function activeKey(address account) external view returns (bytes32) {
        return _activeKey[account];
    }

    /// @notice Enrolls an initial SLH-DSA-SHA2-128s public key for `msg.sender` with Proof of Possession.
    /// @dev One-time ECDSA enrollment: reverts if `msg.sender` already has an active PQ key
    ///      (`KeyAlreadyRegistered`) or has previously enrolled and revoked (`KeyAlreadyInitialized`).
    function registerKey(
        bytes calldata publicKey,
        uint256 deadline,
        bytes calldata popSignature
    ) external {
        if (_activeKey[msg.sender] != bytes32(0)) revert KeyAlreadyRegistered(msg.sender);
        if (keyEpoch[msg.sender] != 0) revert KeyAlreadyInitialized(msg.sender);
        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);
        if (publicKey.length != AchPQVerifier.PUBLIC_KEY_LENGTH) {
            revert AchPQVerifier.InvalidPublicKeyLength(publicKey.length);
        }

        bytes32 pkWord = bytes32(publicKey);
        if (pkWord == bytes32(0)) revert ZeroPublicKey();

        uint256 nonce = nonces[msg.sender];
        uint256 nextEpoch = keyEpoch[msg.sender] + 1;
        bytes32 payloadHash = keccak256(abi.encode(msg.sender, pkWord));
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_REGISTER_POP,
            nonce,
            deadline,
            payloadHash,
            nextEpoch
        );

        if (!AchPQVerifier.verifyDigest(publicKey, digest, popSignature)) {
            revert InvalidPQSignature();
        }

        nonces[msg.sender] = nonce + 1;
        keyEpoch[msg.sender] = nextEpoch;
        _activeKey[msg.sender] = pkWord;

        emit PQKeyRegistered(msg.sender, pkWord, nextEpoch, nonce);
    }

    function _verifyRotateAuth(
        address account,
        bytes32 oldPkWord,
        bytes32 newPkWord,
        uint256 nonce,
        uint256 deadline,
        uint256 curEpoch,
        bytes calldata sig
    ) internal view {
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_ROTATE,
            nonce,
            deadline,
            keccak256(abi.encode(account, oldPkWord, newPkWord)),
            curEpoch
        );
        if (!AchPQVerifier.verifyDigest(abi.encodePacked(oldPkWord), digest, sig)) {
            revert InvalidPQSignature();
        }
    }

    function _verifyRotatePoP(
        address account,
        bytes32 newPkWord,
        uint256 nonce,
        uint256 deadline,
        uint256 nextEpoch,
        bytes calldata sig
    ) internal view {
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_ROTATE_POP,
            nonce,
            deadline,
            keccak256(abi.encode(account, newPkWord)),
            nextEpoch
        );
        if (!AchPQVerifier.verifyDigest(abi.encodePacked(newPkWord), digest, sig)) {
            revert InvalidNewKeyPoP();
        }
    }

    /// @notice Rotates `account`'s active PQ key. Requires authorization from the current PQ key
    ///         AND Proof of Possession from `newPublicKey`. Permissionlessly relayable.
    function rotateKey(
        address account,
        bytes calldata newPublicKey,
        uint256 deadline,
        bytes calldata currentKeySignature,
        bytes calldata newKeyPopSignature
    ) external {
        bytes32 oldPkWord = _activeKey[account];
        if (oldPkWord == bytes32(0)) revert KeyNotRegistered(account);
        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);
        if (newPublicKey.length != AchPQVerifier.PUBLIC_KEY_LENGTH) {
            revert AchPQVerifier.InvalidPublicKeyLength(newPublicKey.length);
        }

        bytes32 newPkWord = bytes32(newPublicKey);
        if (newPkWord == bytes32(0)) revert ZeroPublicKey();
        if (newPkWord == oldPkWord) revert SamePublicKey();

        uint256 nonce = nonces[account];
        uint256 curEpoch = keyEpoch[account];
        uint256 nextEpoch = curEpoch + 1;

        _verifyRotateAuth(account, oldPkWord, newPkWord, nonce, deadline, curEpoch, currentKeySignature);
        _verifyRotatePoP(account, newPkWord, nonce, deadline, nextEpoch, newKeyPopSignature);

        nonces[account] = nonce + 1;
        keyEpoch[account] = nextEpoch;
        _activeKey[account] = newPkWord;

        emit PQKeyRotated(account, oldPkWord, newPkWord, nextEpoch, nonce);
    }

    /// @notice Revokes `account`'s active PQ key permanently (irrevocable PQ tombstone).
    ///         Requires authorization from the active PQ key. To transition keys, use `rotateKey`.
    function revokeKey(
        address account,
        uint256 deadline,
        bytes calldata currentKeySignature
    ) external {
        bytes32 oldPkWord = _activeKey[account];
        if (oldPkWord == bytes32(0)) revert KeyNotRegistered(account);
        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);

        uint256 nonce = nonces[account];
        uint256 curEpoch = keyEpoch[account];
        bytes32 digest = AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_REVOKE,
            nonce,
            deadline,
            keccak256(abi.encode(account, oldPkWord)),
            curEpoch
        );
        if (!AchPQVerifier.verifyDigest(abi.encodePacked(oldPkWord), digest, currentKeySignature)) {
            revert InvalidPQSignature();
        }

        nonces[account] = nonce + 1;
        keyEpoch[account] = curEpoch + 1;
        delete _activeKey[account];

        emit PQKeyRevoked(account, oldPkWord, curEpoch + 1, nonce);
    }

    /// @notice Computes the canonical attestation digest bound to `(account, publicKey, payloadHash)`.
    function computeAttestDigest(
        address account,
        bytes32 publicKey,
        uint256 nonce,
        uint256 deadline,
        bytes32 payloadHash,
        uint256 epoch
    ) public view returns (bytes32) {
        bytes32 boundPayloadHash = keccak256(abi.encode(account, publicKey, payloadHash));
        return AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_ATTEST,
            nonce,
            deadline,
            boundPayloadHash,
            epoch
        );
    }

    /// @notice Records a verifiable on-chain PQ attestation for a registered account.
    /// @dev Proves signature validity over `(digest, activeKey[account])` bound to
    ///      `(account, activeKey[account], payloadHash)` only.
    function attest(
        address account,
        bytes32 payloadHash,
        uint256 deadline,
        bytes calldata pqSignature
    ) external returns (bytes32 digest) {
        bytes32 pkWord = _activeKey[account];
        if (pkWord == bytes32(0)) revert KeyNotRegistered(account);
        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);

        uint256 nonce = nonces[account];
        uint256 curEpoch = keyEpoch[account];
        digest = computeAttestDigest(account, pkWord, nonce, deadline, payloadHash, curEpoch);
        if (!AchPQVerifier.verifyDigest(abi.encodePacked(pkWord), digest, pqSignature)) {
            revert InvalidPQSignature();
        }

        nonces[account] = nonce + 1;
        attestationRecorded[digest] = true;

        emit PQAttested(account, pkWord, payloadHash, curEpoch, nonce);
    }
}
