// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IArcPQSignatureVerify} from "../../src/interfaces/IArcPQSignatureVerify.sol";

/// @title MockArcPQPrecompile
/// @notice Deterministic local Foundry mock replicating Arc Mainnet's exact
///         0x1800000000000000000000000000000000000004 ABI, length checks, and
///         error strings for fast unit/fuzz/adversarial tests.
///         A valid mock signature has length 7,856 bytes whose first 32 bytes
///         equal `keccak256(abi.encode(publicKey, message, "MOCK_SLH_DSA_VALID"))`.
contract MockArcPQPrecompile is IArcPQSignatureVerify {
    uint256 public constant PK_LEN = 32;
    uint256 public constant SIG_LEN = 7856;

    function makeMockSignature(bytes memory publicKey, bytes memory message) external pure returns (bytes memory sig) {
        sig = new bytes(SIG_LEN);
        bytes32 tag = keccak256(abi.encode(publicKey, message, "MOCK_SLH_DSA_VALID"));
        assembly {
            mstore(add(sig, 32), tag)
        }
    }

    function verifySlhDsaSha2128s(
        bytes calldata publicKey,
        bytes calldata message,
        bytes calldata signature
    ) external pure override returns (bool) {
        if (publicKey.length != PK_LEN) revert("Invalid verifying key length");
        if (signature.length != SIG_LEN) revert("Invalid signature length");

        bytes32 expected = keccak256(abi.encode(publicKey, message, "MOCK_SLH_DSA_VALID"));
        bytes32 actual;
        assembly {
            actual := calldataload(signature.offset)
        }
        return actual == expected;
    }
}
