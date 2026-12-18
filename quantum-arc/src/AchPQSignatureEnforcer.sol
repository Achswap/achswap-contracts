// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AchPQVerifier} from "./AchPQVerifier.sol";
import {ICaveatEnforcer} from "./interfaces/ICaveatEnforcer.sol";

interface IAchPQKeyRegistryRead {
    function activeKey(address account) external view returns (bytes32);
    function keyEpoch(address account) external view returns (uint256);
}

interface ICirclePQRegistryRead {
    struct Registration {
        uint64 blockNumber;
        uint64 timestamp;
        bool isRevocation;
        bool fromEOA;
        bytes32 scheme;
        bytes payload;
    }

    function registrationCount(address account) external view returns (uint256);
    function getRegistration(address account, uint256 index) external view returns (Registration memory);
}

/// @title AchPQSignatureEnforcer
/// @author AchSwap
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
///      THREE KEY RESOLUTION MODES (160-byte canonical `_terms`):
///        0 = MODE_PINNED             : pinned 32B SLH-DSA-SHA2-128s public key (no registry required)
///        1 = MODE_ACHSWAP_REGISTRY   : AchSwap AchPQKeyRegistry (`activeKey` / `keyEpoch`)
///        2 = MODE_CIRCLE_PQ_REGISTRY : Circle Official PQRegistry (`registrationCount` / `getRegistration`)
contract AchPQSignatureEnforcer is ICaveatEnforcer {
    /// @notice ERC-7579 single-call, default-execution mode used by AchSwap Agent Wallets.
    bytes32 public constant SINGLE_DEFAULT_MODE = bytes32(0);

    /// @notice Domain separation purpose matching ArcPQDigestV1.
    string public constant PURPOSE_DELEGATION_EXEC = "ACH_PQ_AGENT_DELEGATION_EXEC";

    /// @notice Key resolution modes encoded in `_terms`.
    uint8 public constant MODE_PINNED = 0;
    uint8 public constant MODE_ACHSWAP_REGISTRY = 1;
    uint8 public constant MODE_CIRCLE_PQ_REGISTRY = 2;

    /// @notice Circle Official PQRegistry predefined scheme code for raw 32-byte FIPS 205 SLH-DSA-SHA2-128s.
    bytes32 public constant CIRCLE_SCHEME_SLH_DSA_SHA2_128S =
        0x0000000000000000000000000000000000000000020000000000000000010001;

    /// @notice Exact canonical ABI byte length of `_terms`:
    ///         abi.encode(uint8 mode, bytes32 pinnedPublicKey, uint256 minKeyEpoch, address registry, address keySubject)
    uint256 public constant CANONICAL_TERMS_LENGTH = 160;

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
    error RegistryKeyNotActive(address subject);
    error RegistryKeyRevoked(address subject);
    error UnsupportedRegistryScheme(bytes32 scheme);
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

    /// @notice View helper exposing the resolved `(activePk, activeEpoch)` for given `_terms` and `_delegator`.
    function resolveKeyAndEpoch(
        bytes calldata _terms,
        address _delegator
    ) external view returns (bytes32 activePk, uint256 activeEpoch) {
        return _resolveKeyAndEpoch(_terms, _delegator);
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
        if (_terms.length != CANONICAL_TERMS_LENGTH) revert InvalidTerms();
    }

    function _extractBytes32(bytes memory data) internal pure returns (bytes32 word) {
        if (data.length != AchPQVerifier.PUBLIC_KEY_LENGTH) {
            revert AchPQVerifier.InvalidPublicKeyLength(data.length);
        }
        assembly {
            word := mload(add(data, 32))
        }
    }

    function _resolveKeyAndEpoch(
        bytes calldata _terms,
        address _delegator
    ) internal view returns (bytes32 activePk, uint256 activeEpoch) {
        if (_terms.length != CANONICAL_TERMS_LENGTH) revert InvalidTerms();
        (uint8 keyMode, bytes32 pinnedPk, uint256 minKeyEpoch, address registry, address keySubject) = abi.decode(
            _terms,
            (uint8, bytes32, uint256, address, address)
        );
        if (minKeyEpoch == 0) revert InvalidTerms();

        if (keyMode == MODE_PINNED) {
            if (registry != address(0) || keySubject != address(0)) revert AmbiguousTerms();
            if (pinnedPk == bytes32(0)) revert MissingKeyConfiguration();
            activePk = pinnedPk;
            activeEpoch = minKeyEpoch;
            return (activePk, activeEpoch);
        }

        if (keyMode == MODE_ACHSWAP_REGISTRY) {
            if (pinnedPk != bytes32(0)) revert AmbiguousTerms();
            if (registry == address(0)) revert MissingKeyConfiguration();
            address subject = keySubject == address(0) ? _delegator : keySubject;
            activePk = IAchPQKeyRegistryRead(registry).activeKey(subject);
            if (activePk == bytes32(0)) revert RegistryKeyNotActive(subject);
            activeEpoch = IAchPQKeyRegistryRead(registry).keyEpoch(subject);
            if (activeEpoch < minKeyEpoch) revert KeyEpochTooLow(activeEpoch, minKeyEpoch);
            return (activePk, activeEpoch);
        }

        if (keyMode == MODE_CIRCLE_PQ_REGISTRY) {
            if (pinnedPk != bytes32(0)) revert AmbiguousTerms();
            if (registry == address(0)) revert MissingKeyConfiguration();
            address subject = keySubject == address(0) ? _delegator : keySubject;
            uint256 count = ICirclePQRegistryRead(registry).registrationCount(subject);
            if (count == 0) revert RegistryKeyNotActive(subject);
            if (count < minKeyEpoch) revert KeyEpochTooLow(count, minKeyEpoch);
            ICirclePQRegistryRead.Registration memory latest =
                ICirclePQRegistryRead(registry).getRegistration(subject, count - 1);
            if (latest.isRevocation) revert RegistryKeyRevoked(subject);
            if (latest.scheme != CIRCLE_SCHEME_SLH_DSA_SHA2_128S) {
                revert UnsupportedRegistryScheme(latest.scheme);
            }
            activePk = _extractBytes32(latest.payload);
            if (activePk == bytes32(0)) revert RegistryKeyNotActive(subject);
            activeEpoch = count;
            return (activePk, activeEpoch);
        }

        revert InvalidTerms();
    }

    /// @inheritdoc ICaveatEnforcer
    /// @dev Must be installed as a top-level caveat (cannot be nested inside
    ///      `LogicalOrWrapperEnforcer`).
    ///      Terms encoding (exact 160 bytes, immutable inside user's signed EIP-712 delegation):
    ///        abi.encode(uint8 mode, bytes32 pinnedPublicKey, uint256 minKeyEpoch, address registry, address keySubject)
    ///        - `minKeyEpoch` MUST be >= 1
    ///        - Mode 0 (Pinned)          : pinnedPublicKey != 0, registry == 0, keySubject == 0
    ///        - Mode 1 (AchSwap Registry): pinnedPublicKey == 0, registry != 0, keySubject optional (0 => _delegator)
    ///        - Mode 2 (Circle Registry) : pinnedPublicKey == 0, registry != 0, keySubject optional (0 => _delegator)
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
