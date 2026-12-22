// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IArcPQSignatureVerify} from "./interfaces/IArcPQSignatureVerify.sol";

/// @title AchPQVerifier
/// @author AchSwap Research
/// @notice Canonical wrapper around Arc Mainnet's SLH-DSA-SHA2-128s precompile
///         (0x1800000000000000000000000000000000000004) and ArcPQDigestV1 domain
///         separation matching the arc-pq-sdk TypeScript package byte-for-byte.
library AchPQVerifier {
    address internal constant PQ_PRECOMPILE = 0x1800000000000000000000000000000000000004;
    uint256 internal constant PUBLIC_KEY_LENGTH = 32;
    uint256 internal constant SIGNATURE_LENGTH = 7856;
    bytes32 internal constant DOMAIN_TAG = keccak256("ARC_PQ_SIGNER_V1");

    error InvalidPublicKeyLength(uint256 length);
    error InvalidSignatureLength(uint256 length);
    error PrecompileCallFailed();

    /// @notice Computes the canonical 32-byte ArcPQDigestV1 digest bound to chain,
    ///         contract, purpose, nonce, deadline, payloadHash, and keyEpoch.
    function computeDigestV1(
        uint256 chainId,
        address verifyingContract,
        string memory purpose,
        uint256 nonce,
        uint256 deadline,
        bytes32 payloadHash,
        uint256 keyEpoch
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TAG,
                chainId,
                verifyingContract,
                keccak256(bytes(purpose)),
                nonce,
                deadline,
                payloadHash,
                keyEpoch
            )
        );
    }

    /// @notice Verifies a 7,856-byte SLH-DSA-SHA2-128s signature over a 32-byte digest.
    /// @dev Fails closed: reverts on wrong key/sig length or absent/failing precompile;
    ///      returns false on invalid signature.
    function verifyDigest(
        bytes memory publicKey,
        bytes32 digest,
        bytes memory signature
    ) internal view returns (bool) {
        return verifyMessage(publicKey, abi.encodePacked(digest), signature);
    }

    /// @notice Verifies a 7,856-byte SLH-DSA-SHA2-128s signature over raw `message` bytes.
    function verifyMessage(
        bytes memory publicKey,
        bytes memory message,
        bytes memory signature
    ) internal view returns (bool) {
        if (publicKey.length != PUBLIC_KEY_LENGTH) {
            revert InvalidPublicKeyLength(publicKey.length);
        }
        if (signature.length != SIGNATURE_LENGTH) {
            revert InvalidSignatureLength(signature.length);
        }

        bytes memory callData = abi.encodeCall(
            IArcPQSignatureVerify.verifySlhDsaSha2128s,
            (publicKey, message, signature)
        );

        (bool ok, bytes memory ret) = PQ_PRECOMPILE.staticcall(callData);
        if (!ok || ret.length != 32) {
            revert PrecompileCallFailed();
        }
        bytes32 word = abi.decode(ret, (bytes32));
        if (word == bytes32(uint256(1))) return true;
        if (word == bytes32(0)) return false;
        revert PrecompileCallFailed();
    }
}
