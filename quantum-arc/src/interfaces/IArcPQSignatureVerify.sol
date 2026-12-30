// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IArcPQSignatureVerify
/// @notice Empirically verified interface for Arc Mainnet's PQ Signature Verify
///         precompile (NIST FIPS 205 SLH-DSA-SHA2-128s, Pure mode, empty context).
/// @dev Verified read-only on Arc Mainnet (chainId 5042, blocks #36906019 & #36906666).
///      Address:  0x1800000000000000000000000000000000000004
///      Selector: 0xbf4db8ba
interface IArcPQSignatureVerify {
    function verifySlhDsaSha2128s(
        bytes calldata publicKey,
        bytes calldata message,
        bytes calldata signature
    ) external view returns (bool valid);
}
