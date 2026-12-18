// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AchPQVerifier} from "./AchPQVerifier.sol";
import {ICaveatEnforcer} from "./interfaces/ICaveatEnforcer.sol";

interface IAchPQKeyRegistryRead {
    function activeKey(address account) external view returns (bytes32);
    function keyEpoch(address account) external view returns (uint256);
}

/// @title AchPQSignatureEnforcer
/// @author AchSwap Research
/// @notice MetaMask Delegation Framework v1.3.0 ICaveatEnforcer that requires a valid
///         NIST FIPS 205 SLH-DSA-SHA2-128s signature (verified via Arc Mainnet precompile
///         0x1800000000000000000000000000000000000004) on every redemption of a delegation
///         carrying this caveat.
/// @dev Honest Trust Boundary (Gate G5):
///      This enforcer provides DELEGATION-SCOPED hybrid ECDSA + SLH-DSA authorization.
///      It protects ONLY delegations that include this caveat; root EOA ownership on
///      HybridDeleGator remains ECDSA-controlled until account-level PQ policies or
///      protocol-level PQ AA (e.g., EIP-8141) exist.
///      IMPORTANT — TOP-LEVEL CAVEAT REQUIREMENT:
///      `AchPQSignatureEnforcer` MUST be installed as a top-level caveat invoked directly
///      by `delegationManager`. It CANNOT be nested inside wrapper enforcers such as
///      `LogicalOrWrapperEnforcer` (which call inner hooks with `msg.sender == wrapper`
///      and would revert `OnlyDelegationManager`, and would weaken PQ authorization if
///      composed in a logical-OR branch).
contract AchPQSignatureEnforcer is ICaveatEnforcer {
    /// @notice ERC-7579 single-call, default-execution mode used by AchSwap Agent Wallets.
    bytes32 public constant SINGLE_DEFAULT_MODE = bytes32(0);

    /// @notice Domain separation purpose matching ArcPQDigestV1.
    string public constant PURPOSE_DELEGATION_EXEC = "ACH_PQ_AGENT_DELEGATION_EXEC";

    /// @notice Deployed MetaMask DelegationManager v1.3.0 on Arc Mainnet (0xdb9B...7dB3).
    address public immutable delegationManager;

    /// @notice Tracks consumed per-(delegator, delegationHash, termsHash, pqNonce) nonces
    ///         to prevent replay & reentrancy without colliding across distinct caveats on
    ///         the same delegation.
    mapping(address => mapping(bytes32 => mapping(bytes32 => mapping(uint256 => bool)))) public usedNonces;

    event PQDelegationRedemptionVerified(
        address indexed delegator,
        bytes32 indexed delegationHash,
        address indexed redeemer,
        uint256 pqNonce,
        uint256 keyEpoch,
        bytes32 digest
    );

    error ZeroDelegationManager();
    error OnlyDelegationManager(address caller);
    error UnsupportedExecutionMode(bytes32 mode);
    error InvalidTerms();
    error AmbiguousTerms();
    error MissingKeyConfiguration();
    error RegistryKeyNotActive(address delegator);
    error KeyEpochTooLow(uint256 actualEpoch, uint256 minEpoch);
    error DeadlineExpired(uint256 deadline, uint256 currentTime);
    error NonceAlreadyUsed(address delegator, bytes32 delegationHash, uint256 pqNonce);
    error InvalidPQSignature();

    constructor(address _delegationManager) {
        if (_delegationManager == address(0)) revert ZeroDelegationManager();
        delegationManager = _delegationManager;
    }

    modifier onlyDelegationManager() {
        if (msg.sender != delegationManager) revert OnlyDelegationManager(msg.sender);
        _;
    }

    /// @notice Computes the exact canonical digest the PQ co-signer or user PQ signer must sign.
    function computeExecutionDigest(
        bytes32 delegationHash,
        address delegator,
        address redeemer,
        bytes32 mode,
        bytes calldata executionCalldata,
        uint256 pqNonce,
        uint256 deadline,
        uint256 keyEpoch
    ) public view returns (bytes32) {
        bytes32 payloadHash = keccak256(
            abi.encode(
                delegationHash,
                delegator,
                redeemer,
                mode,
                keccak256(executionCalldata)
            )
        );
        return AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_DELEGATION_EXEC,
            pqNonce,
            deadline,
            payloadHash,
            keyEpoch
        );
    }

    /// @inheritdoc ICaveatEnforcer
    /// @dev Must be invoked directly by `delegationManager` (top-level caveat only; cannot
    ///      be nested inside wrapper enforcers such as `LogicalOrWrapperEnforcer`).
    function beforeAllHook(
        bytes calldata _terms,
        bytes calldata,
        bytes32 _mode,
        bytes calldata,
        bytes32,
        address,
        address
    ) external view override onlyDelegationManager {
        if (_mode != SINGLE_DEFAULT_MODE) revert UnsupportedExecutionMode(_mode);
        if (_terms.length != 96) revert InvalidTerms();
    }

    function _resolveKeyAndEpoch(
        bytes calldata _terms,
        address _delegator
    ) internal view returns (bytes32 activePk, uint256 activeEpoch) {
        if (_terms.length != 96) revert InvalidTerms();
        (bytes32 pinnedPk, uint256 minKeyEpoch, address registry) = abi.decode(
            _terms,
            (bytes32, uint256, address)
        );
        if (minKeyEpoch == 0) revert InvalidTerms();
        if (pinnedPk != bytes32(0) && registry != address(0)) {
            revert AmbiguousTerms();
        } else if (registry != address(0)) {
            activePk = IAchPQKeyRegistryRead(registry).activeKey(_delegator);
            if (activePk == bytes32(0)) revert RegistryKeyNotActive(_delegator);
            activeEpoch = IAchPQKeyRegistryRead(registry).keyEpoch(_delegator);
            if (activeEpoch < minKeyEpoch) revert KeyEpochTooLow(activeEpoch, minKeyEpoch);
        } else if (pinnedPk != bytes32(0)) {
            activePk = pinnedPk;
            activeEpoch = minKeyEpoch;
        } else {
            revert MissingKeyConfiguration();
        }
    }

    /// @inheritdoc ICaveatEnforcer
    /// @dev Must be installed as a top-level caveat (cannot be nested inside
    ///      `LogicalOrWrapperEnforcer`).
    ///      Terms encoding (exact 96 bytes, immutable inside user's signed EIP-712 delegation):
    ///        abi.encode(bytes32 pinnedPublicKey, uint256 minKeyEpoch, address registry)
    ///        - `minKeyEpoch` MUST be >= 1
    ///        - Pinned key mode:   pinnedPublicKey != 0 && registry == address(0)
    ///        - Registry key mode: pinnedPublicKey == 0 && registry != address(0)
    ///      Args encoding (supplied per redemption by relayer):
    ///        abi.encode(uint256 pqNonce, uint256 deadline, bytes pqSignature)
    function beforeHook(
        bytes calldata _terms,
        bytes calldata _args,
        bytes32 _mode,
        bytes calldata _executionCalldata,
        bytes32 _delegationHash,
        address _delegator,
        address _redeemer
    ) external override onlyDelegationManager {
        if (_mode != SINGLE_DEFAULT_MODE) revert UnsupportedExecutionMode(_mode);

        (bytes32 activePk, uint256 activeEpoch) = _resolveKeyAndEpoch(_terms, _delegator);
        (uint256 pqNonce, uint256 deadline, bytes memory pqSignature) = abi.decode(
            _args,
            (uint256, uint256, bytes)
        );

        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);
        bytes32 termsHash = keccak256(_terms);
        if (usedNonces[_delegator][_delegationHash][termsHash][pqNonce]) {
            revert NonceAlreadyUsed(_delegator, _delegationHash, pqNonce);
        }

        // Consume nonce BEFORE verification/execution (CEI + reentrancy safe)
        usedNonces[_delegator][_delegationHash][termsHash][pqNonce] = true;

        bytes32 digest = _digestForHook(
            _delegationHash,
            _delegator,
            _redeemer,
            keccak256(_executionCalldata),
            pqNonce,
            deadline,
            activeEpoch
        );

        if (!AchPQVerifier.verifyDigest(abi.encodePacked(activePk), digest, pqSignature)) {
            revert InvalidPQSignature();
        }

        emit PQDelegationRedemptionVerified(
            _delegator,
            _delegationHash,
            _redeemer,
            pqNonce,
            activeEpoch,
            digest
        );
    }

    function _digestForHook(
        bytes32 delegationHash,
        address delegator,
        address redeemer,
        bytes32 calldataHash,
        uint256 pqNonce,
        uint256 deadline,
        uint256 keyEpoch
    ) internal view returns (bytes32) {
        bytes32 payloadHash = keccak256(
            abi.encode(delegationHash, delegator, redeemer, SINGLE_DEFAULT_MODE, calldataHash)
        );
        return AchPQVerifier.computeDigestV1(
            block.chainid,
            address(this),
            PURPOSE_DELEGATION_EXEC,
            pqNonce,
            deadline,
            payloadHash,
            keyEpoch
        );
    }

    /// @inheritdoc ICaveatEnforcer
    function afterHook(
        bytes calldata,
        bytes calldata,
        bytes32,
        bytes calldata,
        bytes32,
        address,
        address
    ) external view override onlyDelegationManager {}

    /// @inheritdoc ICaveatEnforcer
    function afterAllHook(
        bytes calldata,
        bytes calldata,
        bytes32,
        bytes calldata,
        bytes32,
        address,
        address
    ) external view override onlyDelegationManager {}
}
