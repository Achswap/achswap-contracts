// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IRouteAdapterV3} from "./interfaces/IRouteAdapterV3.sol";
import {IPermit2WitnessV3} from "./interfaces/IPermit2WitnessV3.sol";

/// @title AchRouteExecutorV3
/// @notice Next-gen Arc Mainnet (5042) exact-input aggregator executor supporting linear (v3) and topological DAG
///         (v4) routes, optional single upfront input pull, Permit2 witness execution, Safe-first two-step ownership
///         with a restricted operations EOA (`operator`), and exact fee receipt accounting.
/// @dev Packed route formats (byte 0 = version, byte 1 = flags):
///      - Flags:
///          bit 0 (`FLAG_SINGLE_PULL = 0x01`):
///            0 = pull ERC20 input per branch (v3) / per root step (v4) so surplus-tax tokens (e.g. ARGUS) never lose
///                tax from unspent sibling allocations;
///            1 = pull ERC20 input once upfront via a single `safeTransferFrom` (saves ~25k-35k gas per extra split).
///          Ignored cleanly when input is already funded (native USDC or `executeWithPermit2`).
///      - Version 3 (Linear branches):
///          uint8 version (3) | uint8 flags | uint8 branchCount |
///          per branch: uint128 amountIn | uint8 stepCount |
///          per step:   uint16 adapterId | address tokenOut | uint16 dataLen | bytes data
///      - Version 4 (DAG / node-merge topological execution):
///          uint8 version (4) | uint8 flags | uint8 tokenCount (2..16) |
///          address[tokenCount - 2] intermediateTokens (tokens[0]=tokenIn, tokens[tokenCount-1]=tokenOut; distinct != 0) |
///          uint8 stepCount (1..48) |
///          per step (inIdx < outIdx < tokenCount):
///            uint8 inIdx | uint8 outIdx | uint16 adapterId | uint16 shareBps (1..10000) | uint16 dataLen | bytes data
///          `shareBps == 10000` consumes 100% of remaining tracked `bal[inIdx]`, guaranteeing zero root & intermediate dust.
///          Every intermediate token `1..tokenCount-2` must be consumed completely (`bal[k] == 0`) with >= 1 outgoing step.
contract AchRouteExecutorV3 is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint16 public constant MAX_PROTOCOL_FEE_BPS = 100;
    uint16 public constant MAX_PARTNER_FEE_BPS = 100;
    uint256 public constant CONFIG_DELAY = 2 days;
    uint256 public constant MAX_BRANCHES = 8;
    uint256 public constant MAX_STEPS = 48;
    uint256 public constant MAX_STEPS_PER_BRANCH = 8;
    uint256 public constant MAX_DAG_TOKENS = 16;
    uint256 public constant MAX_ROUTE_BYTES = 24576;
    uint256 public constant MAX_STEP_BYTES = 2048;

    uint8 public constant ROUTE_VERSION_LINEAR = 3;
    uint8 public constant ROUTE_VERSION_DAG = 4;
    uint8 public constant FLAG_SINGLE_PULL = 0x01;

    bytes32 public constant PARTNER_FEE_CONFIG_TYPEHASH =
        keccak256("PartnerFeeConfig(address recipient,uint16 bps)");
    bytes32 public constant SWAP_REQUEST_TYPEHASH =
        keccak256(
            "SwapRequest(address tokenIn,address tokenOut,address recipient,uint256 amountIn,uint256 minNetAmountOut,uint256 deadline,uint64 feeConfigVersion)"
        );
    bytes32 public constant ROUTE_WITNESS_TYPEHASH =
        keccak256(
            "RouteWitness(SwapRequest request,PartnerFeeConfig partner,bytes32 routeHash)PartnerFeeConfig(address recipient,uint16 bps)SwapRequest(address tokenIn,address tokenOut,address recipient,uint256 amountIn,uint256 minNetAmountOut,uint256 deadline,uint64 feeConfigVersion)"
        );
    string public constant PERMIT2_WITNESS_TYPE_STRING =
        "RouteWitness witness)PartnerFeeConfig(address recipient,uint16 bps)RouteWitness(SwapRequest request,PartnerFeeConfig partner,bytes32 routeHash)SwapRequest(address tokenIn,address tokenOut,address recipient,uint256 amountIn,uint256 minNetAmountOut,uint256 deadline,uint64 feeConfigVersion)TokenPermissions(address token,uint256 amount)";
    bytes32 private constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes32 private constant PERMIT_WITNESS_TYPEHASH = keccak256(
        abi.encodePacked(
            "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
            PERMIT2_WITNESS_TYPE_STRING
        )
    );

    // Transient step slots: active adapter, active input token, and remaining input amount.
    bytes32 private constant PAY_ADAPTER = keccak256("achswap.executor3.pay.adapter");
    bytes32 private constant PAY_TOKEN = keccak256("achswap.executor3.pay.token");
    bytes32 private constant PAY_LEFT = keccak256("achswap.executor3.pay.left");

    struct FeeConfig {
        address protocolFeeRecipient;
        uint16 protocolFeeBps;
        uint64 version;
        bool paused;
        bool initialized;
    }

    struct SwapRequest {
        address tokenIn;
        address tokenOut;
        address recipient;
        uint256 amountIn;
        uint256 minNetAmountOut;
        uint256 deadline;
        uint64 feeConfigVersion;
    }

    struct PartnerFeeConfig {
        address recipient;
        uint16 bps;
    }

    struct Adapter {
        address implementation;
        bool active;
    }

    struct PendingAdapter {
        address implementation;
        uint48 validAt;
    }

    FeeConfig private _feeConfig;
    mapping(uint16 => Adapter) public adapters;
    mapping(address => bool) public registeredAdapter;
    mapping(uint16 => PendingAdapter) public pendingAdapters;

    address public immutable nativeAlias;
    uint256 public immutable nativeScale;
    IPermit2WitnessV3 public immutable permit2;

    uint16 public pendingProtocolFeeBps;
    uint48 public pendingProtocolFeeValidAt;
    address public pendingProtocolFeeRecipient;
    uint48 public pendingRecipientValidAt;
    address public operator;

    error Unauthorized();
    error InvalidConfig();
    error OwnershipRequired();
    error NoPendingChange();
    error InvalidRoute();
    error InvalidAdapter();
    error InvalidValue();
    error UnsupportedToken();
    error Permit2NotConfigured();
    error Slippage();
    error Expired();
    error Paused();
    error StaleFeeConfig();
    error Timelocked();
    error NativeTransferFailed();
    error NotPayer();

    event AdapterAdded(uint16 indexed id, address indexed implementation);
    event AdapterScheduled(uint16 indexed id, address indexed implementation, uint48 validAt);
    event AdapterCancelled(uint16 indexed id, address indexed implementation);
    event AdapterDisabled(uint16 indexed id);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event PauseSet(bool paused);
    event FeeConfigUpdated(address indexed recipient, uint16 bps, uint64 version);
    event ProtocolFeeScheduled(uint16 bps, uint48 validAt);
    event ProtocolFeeCancelled(uint16 bps);
    event FeeRecipientScheduled(address indexed recipient, uint48 validAt);
    event FeeRecipientCancelled(address indexed recipient);
    event Executed(
        address indexed payer,
        address indexed recipient,
        address indexed tokenOut,
        address tokenIn,
        uint256 amountIn,
        uint256 grossOut,
        uint256 netOut,
        uint256 protocolFee,
        address partnerRecipient,
        uint256 partnerFee,
        bytes32 routeHash
    );

    modifier onlyOwnerOrOperator() {
        if (msg.sender != owner() && (operator == address(0) || msg.sender != operator)) revert Unauthorized();
        _;
    }

    /// @param initialOwner_ Explicit initial owner (Safe multisig from block 0).
    /// @param initialOperator_ Optional operations EOA (`address(0)` for Safe-only mode).
    /// @param safe Initial protocol fee recipient.
    /// @param initialFeeBps Initial protocol fee in basis points (<= 100).
    /// @param nativeAlias_ Arc ERC20 interface to native USDC (`0x3600...`).
    /// @param nativeScale_ Native wei per ERC20 unit (`1e12` on Arc).
    /// @param permit2_ Canonical Permit2 address, or `address(0)` to explicitly disable `executeWithPermit2`.
    constructor(
        address initialOwner_,
        address initialOperator_,
        address safe,
        uint16 initialFeeBps,
        address nativeAlias_,
        uint256 nativeScale_,
        address permit2_
    ) Ownable(initialOwner_) {
        if (
            initialOwner_ == address(this) || initialOwner_ == nativeAlias_
                || initialOperator_ == address(this) || initialOperator_ == nativeAlias_
                || (permit2_ != address(0) && initialOperator_ == permit2_)
                || safe == address(0) || safe == address(this) || safe == nativeAlias_
                || initialFeeBps > MAX_PROTOCOL_FEE_BPS || nativeAlias_ == address(0) || nativeScale_ == 0
                || nativeScale_ > 1e18
        ) {
            revert InvalidConfig();
        }
        if (
            permit2_ != address(0)
                && (
                    permit2_ == address(this) || permit2_ == safe || permit2_ == initialOwner_
                        || permit2_ == nativeAlias_ || permit2_.code.length == 0
                )
        ) {
            revert InvalidConfig();
        }
        _feeConfig = FeeConfig(safe, initialFeeBps, 1, true, false);
        nativeAlias = nativeAlias_;
        nativeScale = nativeScale_;
        permit2 = IPermit2WitnessV3(permit2_);
        operator = initialOperator_;
        if (initialOperator_ != address(0)) {
            emit OperatorUpdated(address(0), initialOperator_);
        }
    }

    // ── views (config compatibility) ────────────────────────────────────────────────────────

    /// @notice ABI-compatible view matching AchRouteExecutorV2 (`feeConfig()`).
    function feeConfig() external view returns (address protocolFeeRecipient, uint16 protocolFeeBps, uint64 version) {
        FeeConfig memory c = _feeConfig;
        return (c.protocolFeeRecipient, c.protocolFeeBps, c.version);
    }

    function paused() external view returns (bool) {
        return _feeConfig.paused;
    }

    function initialized() external view returns (bool) {
        return _feeConfig.initialized;
    }

    // ── administration ──────────────────────────────────────────────────────────────────────

    /// @notice Bootstrap adapter registration, permanently closed on first `activate()`.
    function addInitialAdapter(uint16 id, address implementation) external onlyOwnerOrOperator nonReentrant {
        if (_feeConfig.initialized) revert InvalidConfig();
        _addAdapter(id, implementation);
    }

    /// @notice Initial activation may be called by `operator` or `owner` (permanently sealing bootstrap
    ///         `addInitialAdapter`). After initialization, unpausing after a `pause()` is strictly `onlyOwner` (Safe).
    function activate() external onlyOwnerOrOperator nonReentrant {
        if (_feeConfig.initialized && msg.sender != owner()) revert Unauthorized();
        _feeConfig.initialized = true;
        _feeConfig.paused = false;
        emit PauseSet(false);
    }

    function pause() external onlyOwnerOrOperator nonReentrant {
        _feeConfig.paused = true;
        emit PauseSet(true);
    }

    function setOperator(address newOperator) external onlyOwner nonReentrant {
        if (
            newOperator == address(this) || newOperator == nativeAlias
                || (address(permit2) != address(0) && newOperator == address(permit2))
                || registeredAdapter[newOperator]
        ) {
            revert InvalidConfig();
        }
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    /// @notice Administration can move via two-step ownership, never be renounced.
    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRequired();
    }

    function scheduleAdapter(uint16 id, address implementation) external onlyOwnerOrOperator nonReentrant {
        _checkAdapter(id, implementation);
        PendingAdapter memory prev = pendingAdapters[id];
        if (prev.validAt != 0) {
            emit AdapterCancelled(id, prev.implementation);
        }
        uint48 validAt = uint48(block.timestamp + CONFIG_DELAY);
        pendingAdapters[id] = PendingAdapter(implementation, validAt);
        emit AdapterScheduled(id, implementation, validAt);
    }

    function activateAdapter(uint16 id) external onlyOwner nonReentrant {
        PendingAdapter memory p = pendingAdapters[id];
        if (p.validAt == 0 || block.timestamp < p.validAt) revert Timelocked();
        delete pendingAdapters[id];
        _addAdapter(id, p.implementation);
    }

    function cancelAdapter(uint16 id) external onlyOwnerOrOperator nonReentrant {
        PendingAdapter memory p = pendingAdapters[id];
        if (p.validAt == 0) revert NoPendingChange();
        delete pendingAdapters[id];
        emit AdapterCancelled(id, p.implementation);
    }

    /// @notice IDs cannot be repointed or re-enabled. Replacement requires a new ID.
    function disableAdapter(uint16 id) external onlyOwner nonReentrant {
        if (adapters[id].implementation == address(0)) revert InvalidAdapter();
        adapters[id].active = false;
        emit AdapterDisabled(id);
    }

    function _checkAdapter(uint16 id, address implementation) private view {
        if (
            id == 0 || adapters[id].implementation != address(0) || implementation.code.length == 0
                || registeredAdapter[implementation] || implementation == _feeConfig.protocolFeeRecipient
                || implementation == pendingProtocolFeeRecipient || implementation == address(this)
                || implementation == nativeAlias || implementation == address(permit2)
                || (operator != address(0) && implementation == operator)
                || IRouteAdapterV3(implementation).executor() != address(this)
        ) {
            revert InvalidAdapter();
        }
    }

    function _addAdapter(uint16 id, address implementation) private {
        _checkAdapter(id, implementation);
        adapters[id] = Adapter(implementation, true);
        registeredAdapter[implementation] = true;
        emit AdapterAdded(id, implementation);
    }

    function decreaseProtocolFee(uint16 bps) external onlyOwner nonReentrant {
        if (bps >= _feeConfig.protocolFeeBps) revert InvalidConfig();
        if (pendingProtocolFeeValidAt != 0) {
            uint16 cancelled = pendingProtocolFeeBps;
            pendingProtocolFeeValidAt = 0;
            pendingProtocolFeeBps = 0;
            emit ProtocolFeeCancelled(cancelled);
        }
        _setFee(bps);
    }

    function scheduleProtocolFee(uint16 bps) external onlyOwner nonReentrant {
        if (bps <= _feeConfig.protocolFeeBps || bps > MAX_PROTOCOL_FEE_BPS) revert InvalidConfig();
        if (pendingProtocolFeeValidAt != 0) {
            emit ProtocolFeeCancelled(pendingProtocolFeeBps);
        }
        pendingProtocolFeeBps = bps;
        pendingProtocolFeeValidAt = uint48(block.timestamp + CONFIG_DELAY);
        emit ProtocolFeeScheduled(bps, pendingProtocolFeeValidAt);
    }

    function cancelProtocolFee() external onlyOwner nonReentrant {
        if (pendingProtocolFeeValidAt == 0) revert NoPendingChange();
        uint16 cancelled = pendingProtocolFeeBps;
        pendingProtocolFeeBps = 0;
        pendingProtocolFeeValidAt = 0;
        emit ProtocolFeeCancelled(cancelled);
    }

    function executeProtocolFee() external onlyOwner nonReentrant {
        if (pendingProtocolFeeValidAt == 0 || block.timestamp < pendingProtocolFeeValidAt) revert Timelocked();
        uint16 bps = pendingProtocolFeeBps;
        pendingProtocolFeeValidAt = 0;
        pendingProtocolFeeBps = 0;
        _setFee(bps);
    }

    function _setFee(uint16 bps) private {
        FeeConfig memory c = _feeConfig;
        c.protocolFeeBps = bps;
        c.version++;
        _feeConfig = c;
        emit FeeConfigUpdated(c.protocolFeeRecipient, bps, c.version);
    }

    function scheduleProtocolFeeRecipient(address recipient) external onlyOwner nonReentrant {
        _checkRecipient(recipient);
        if (pendingRecipientValidAt != 0) {
            emit FeeRecipientCancelled(pendingProtocolFeeRecipient);
        }
        pendingProtocolFeeRecipient = recipient;
        pendingRecipientValidAt = uint48(block.timestamp + CONFIG_DELAY);
        emit FeeRecipientScheduled(recipient, pendingRecipientValidAt);
    }

    function cancelProtocolFeeRecipient() external onlyOwner nonReentrant {
        if (pendingRecipientValidAt == 0) revert NoPendingChange();
        address cancelled = pendingProtocolFeeRecipient;
        pendingProtocolFeeRecipient = address(0);
        pendingRecipientValidAt = 0;
        emit FeeRecipientCancelled(cancelled);
    }

    function acceptProtocolFeeRecipient() external nonReentrant {
        if (
            msg.sender != pendingProtocolFeeRecipient || pendingRecipientValidAt == 0
                || block.timestamp < pendingRecipientValidAt
        ) {
            revert Timelocked();
        }
        _checkRecipient(msg.sender);
        FeeConfig memory c = _feeConfig;
        c.protocolFeeRecipient = msg.sender;
        c.version++;
        _feeConfig = c;
        pendingProtocolFeeRecipient = address(0);
        pendingRecipientValidAt = 0;
        emit FeeConfigUpdated(msg.sender, c.protocolFeeBps, c.version);
    }

    // ── views (Permit2 witness) ─────────────────────────────────────────────────────────────

    /// @notice EIP-712 witness hash binding (SwapRequest, PartnerFeeConfig, keccak256(route)).
    function permit2WitnessHash(SwapRequest calldata request, PartnerFeeConfig calldata partner, bytes32 routeHash)
        public
        pure
        returns (bytes32)
    {
        bytes32 requestHash = keccak256(
            abi.encode(
                SWAP_REQUEST_TYPEHASH,
                request.tokenIn,
                request.tokenOut,
                request.recipient,
                request.amountIn,
                request.minNetAmountOut,
                request.deadline,
                request.feeConfigVersion
            )
        );
        bytes32 partnerHash = keccak256(abi.encode(PARTNER_FEE_CONFIG_TYPEHASH, partner.recipient, partner.bps));
        return keccak256(abi.encode(ROUTE_WITNESS_TYPEHASH, requestHash, partnerHash, routeHash));
    }

    /// @notice Full EIP-712 digest signed by a wallet for `executeWithPermit2`.
    function permit2SigningDigest(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        bytes32 routeHash,
        uint256 permitNonce,
        uint256 permitDeadline
    ) external view returns (bytes32) {
        if (address(permit2) == address(0)) revert Permit2NotConfigured();
        if (request.tokenIn == address(0)) revert UnsupportedToken();
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_WITNESS_TYPEHASH,
                keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, request.tokenIn, request.amountIn)),
                address(this),
                permitNonce,
                permitDeadline,
                permit2WitnessHash(request, partner, routeHash)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), structHash));
    }

    // ── execution ───────────────────────────────────────────────────────────────────────────

    function execute(SwapRequest calldata request, PartnerFeeConfig calldata partner, bytes calldata route)
        external
        payable
        nonReentrant
        returns (uint256 netAmountOut)
    {
        (address feeRecipient, uint16 feeBps, address tokenIn, address tokenOut) =
            _validateRequest(request, partner, route);

        uint256 amountIn;
        uint256 nativeDust;
        bool pull = request.tokenIn != address(0);
        if (pull) {
            if (msg.value != 0) revert InvalidValue();
            amountIn = request.amountIn;
        } else {
            if (msg.value != request.amountIn) revert InvalidValue();
            amountIn = msg.value / nativeScale;
            nativeDust = msg.value % nativeScale;
            if (amountIn == 0) revert InvalidRoute();
        }

        uint256 grossOut = _run(route, tokenIn, tokenOut, amountIn, pull);
        netAmountOut =
            _settleAndEmit(request, partner, feeRecipient, feeBps, tokenOut, grossOut, nativeDust, keccak256(route));
    }

    /// @notice Execute a one-transaction ERC20 swap funded via Permit2 witness transfer from `msg.sender`.
    function executeWithPermit2(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        bytes calldata route,
        uint256 permitNonce,
        uint256 permitDeadline,
        bytes calldata signature
    ) external nonReentrant returns (uint256 netAmountOut) {
        if (address(permit2) == address(0)) revert Permit2NotConfigured();
        if (request.tokenIn == address(0)) revert UnsupportedToken();

        (address feeRecipient, uint16 feeBps, address tokenIn, address tokenOut) =
            _validateRequest(request, partner, route);
        bytes32 routeHash = keccak256(route);
        bytes32 witness = permit2WitnessHash(request, partner, routeHash);

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        permit2.permitWitnessTransferFrom(
            IPermit2WitnessV3.PermitTransferFrom({
                permitted: IPermit2WitnessV3.TokenPermissions({token: request.tokenIn, amount: request.amountIn}),
                nonce: permitNonce,
                deadline: permitDeadline
            }),
            IPermit2WitnessV3.SignatureTransferDetails({to: address(this), requestedAmount: request.amountIn}),
            msg.sender,
            witness,
            PERMIT2_WITNESS_TYPE_STRING,
            signature
        );
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn + request.amountIn) revert UnsupportedToken();

        uint256 grossOut = _run(route, tokenIn, tokenOut, request.amountIn, false);
        netAmountOut = _settleAndEmit(request, partner, feeRecipient, feeBps, tokenOut, grossOut, 0, routeHash);
    }

    function _validateRequest(SwapRequest calldata request, PartnerFeeConfig calldata partner, bytes calldata route)
        private
        view
        returns (address feeRecipient, uint16 feeBps, address tokenIn, address tokenOut)
    {
        FeeConfig memory config = _feeConfig;
        if (config.paused) revert Paused();
        if (block.timestamp > request.deadline) revert Expired();
        if (request.feeConfigVersion != config.version) revert StaleFeeConfig();
        if (partner.bps > MAX_PARTNER_FEE_BPS) revert InvalidConfig();
        if (partner.bps != 0) _checkRecipient(partner.recipient);
        _checkRecipient(request.recipient);
        if (request.amountIn == 0 || request.minNetAmountOut == 0 || route.length > MAX_ROUTE_BYTES) {
            revert InvalidRoute();
        }
        tokenIn = request.tokenIn == address(0) ? nativeAlias : request.tokenIn;
        tokenOut = request.tokenOut == address(0) ? nativeAlias : request.tokenOut;
        if (tokenIn == tokenOut) revert InvalidRoute();
        feeRecipient = config.protocolFeeRecipient;
        feeBps = config.protocolFeeBps;
    }

    function _settleAndEmit(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        address feeRecipient,
        uint16 feeBps,
        address tokenOut,
        uint256 grossOut,
        uint256 nativeDust,
        bytes32 routeHash
    ) private returns (uint256 netAmountOut) {
        uint256 nominalProtocolFee = feeBps == 0 ? 0 : Math.mulDiv(grossOut, feeBps, 10000);
        uint256 nominalPartnerFee = partner.bps == 0 ? 0 : Math.mulDiv(grossOut, partner.bps, 10000);
        uint256 nominalNet = grossOut - nominalProtocolFee - nominalPartnerFee;

        uint256 scale = 1;
        uint256 emittedProtocolFee = nominalProtocolFee;
        uint256 emittedPartnerFee = nominalPartnerFee;

        if (request.tokenOut == address(0)) {
            scale = nativeScale;
            if (nominalProtocolFee != 0) IERC20(tokenOut).safeTransfer(feeRecipient, nominalProtocolFee);
            if (nominalPartnerFee != 0) IERC20(tokenOut).safeTransfer(partner.recipient, nominalPartnerFee);
            netAmountOut = nominalNet * scale;
            if (netAmountOut < request.minNetAmountOut) revert Slippage();
            (bool ok,) = request.recipient.call{value: netAmountOut}("");
            if (!ok) revert NativeTransferFailed();
            emittedProtocolFee = nominalProtocolFee * scale;
            emittedPartnerFee = nominalPartnerFee * scale;
        } else if (tokenOut == nativeAlias) {
            if (nominalProtocolFee != 0) IERC20(tokenOut).safeTransfer(feeRecipient, nominalProtocolFee);
            if (nominalPartnerFee != 0) IERC20(tokenOut).safeTransfer(partner.recipient, nominalPartnerFee);
            netAmountOut = nominalNet;
            if (netAmountOut < request.minNetAmountOut) revert Slippage();
            IERC20(tokenOut).safeTransfer(request.recipient, nominalNet);
        } else {
            if (nominalProtocolFee != 0) {
                uint256 beforeProto = IERC20(tokenOut).balanceOf(feeRecipient);
                IERC20(tokenOut).safeTransfer(feeRecipient, nominalProtocolFee);
                uint256 afterProto = IERC20(tokenOut).balanceOf(feeRecipient);
                emittedProtocolFee = afterProto > beforeProto ? afterProto - beforeProto : 0;
            }
            if (nominalPartnerFee != 0) {
                uint256 beforePartner = IERC20(tokenOut).balanceOf(partner.recipient);
                IERC20(tokenOut).safeTransfer(partner.recipient, nominalPartnerFee);
                uint256 afterPartner = IERC20(tokenOut).balanceOf(partner.recipient);
                emittedPartnerFee = afterPartner > beforePartner ? afterPartner - beforePartner : 0;
            }
            // Measure recipient strictly after fee transfers so fee rebates never count toward `minNetAmountOut`.
            uint256 beforeRecipient = IERC20(tokenOut).balanceOf(request.recipient);
            IERC20(tokenOut).safeTransfer(request.recipient, nominalNet);
            uint256 afterRecipient = IERC20(tokenOut).balanceOf(request.recipient);
            if (afterRecipient < beforeRecipient) revert Slippage();
            netAmountOut = afterRecipient - beforeRecipient;
            if (netAmountOut < request.minNetAmountOut) revert Slippage();
        }

        if (nativeDust != 0) {
            (bool ok,) = msg.sender.call{value: nativeDust}("");
            if (!ok) revert NativeTransferFailed();
        }

        emit Executed(
            msg.sender,
            request.recipient,
            request.tokenOut,
            request.tokenIn,
            request.tokenIn == address(0) ? request.amountIn - nativeDust : request.amountIn,
            grossOut * scale,
            netAmountOut,
            emittedProtocolFee,
            partner.bps == 0 ? address(0) : partner.recipient,
            emittedPartnerFee,
            routeHash
        );
    }

    function _run(bytes calldata route, address tokenIn, address tokenOut, uint256 amountIn, bool pull)
        private
        returns (uint256 grossOut)
    {
        if (route.length < 3) revert InvalidRoute();
        uint8 version = uint8(route[0]);
        uint8 flags = uint8(route[1]);
        if (flags > FLAG_SINGLE_PULL) revert InvalidRoute();

        bool isLinear = version == ROUTE_VERSION_LINEAR;
        if (!isLinear && (version != ROUTE_VERSION_DAG || route.length < 4)) revert InvalidRoute();

        if (pull && flags != 0) {
            _pullExact(tokenIn, amountIn);
            pull = false;
        }

        return isLinear
            ? _runLinear(route, tokenIn, tokenOut, amountIn, pull)
            : _runDag(route, tokenIn, tokenOut, amountIn, pull);
    }

    function _runLinear(bytes calldata route, address tokenIn, address tokenOut, uint256 amountIn, bool perBranchPull)
        private
        returns (uint256 grossOut)
    {
        uint256 branchCount = uint8(route[2]);
        if (branchCount == 0 || branchCount > MAX_BRANCHES) revert InvalidRoute();

        uint256 p = 3;
        uint256 totalInput;
        uint256 totalSteps;

        for (uint256 i; i < branchCount;) {
            if (route.length < p + 17) revert InvalidRoute();
            uint256 carried = uint128(bytes16(route[p:p + 16]));
            uint256 steps = uint8(route[p + 16]);
            unchecked { p += 17; }

            totalInput += carried;
            totalSteps += steps;
            if (
                carried == 0 || steps == 0 || steps > MAX_STEPS_PER_BRANCH || totalSteps > MAX_STEPS
                    || totalInput > amountIn
            ) {
                revert InvalidRoute();
            }

            if (perBranchPull) {
                _pullExact(tokenIn, carried);
            }

            address input = tokenIn;
            for (uint256 j; j < steps;) {
                if (route.length < p + 24) revert InvalidRoute();
                uint16 id = uint16(bytes2(route[p:p + 2]));
                address output = address(bytes20(route[p + 2:p + 22]));
                uint256 length = uint16(bytes2(route[p + 22:p + 24]));
                unchecked { p += 24; }
                if (output == input || output == address(0) || length > MAX_STEP_BYTES || route.length < p + length) {
                    revert InvalidRoute();
                }
                carried = _step(id, input, output, carried, route[p:p + length]);
                unchecked { p += length; ++j; }
                input = output;
            }
            if (input != tokenOut) revert InvalidRoute();
            grossOut += carried;
            unchecked { ++i; }
        }

        if (p != route.length || totalInput != amountIn) revert InvalidRoute();
    }

    function _runDag(bytes calldata route, address tokenIn, address tokenOut, uint256 amountIn, bool perStepPull)
        private
        returns (uint256 grossOut)
    {
        uint256 tokenCount = uint8(route[2]);
        if (tokenCount < 2 || tokenCount > MAX_DAG_TOKENS) revert InvalidRoute();

        uint256 interCount = tokenCount - 2;
        uint256 p = 3 + interCount * 20;
        if (route.length < p + 1) revert InvalidRoute();

        address[] memory tokens = new address[](tokenCount);
        uint256[] memory bal = new uint256[](tokenCount);
        uint256 outTokenIdx = tokenCount - 1;
        tokens[0] = tokenIn;
        tokens[outTokenIdx] = tokenOut;
        bal[0] = amountIn;

        for (uint256 i; i < interCount;) {
            uint256 off = 3 + i * 20;
            address tok = address(bytes20(route[off:off + 20]));
            if (tok == address(0) || tok == tokenOut) revert InvalidRoute();
            for (uint256 k; k <= i;) {
                if (tokens[k] == tok) revert InvalidRoute();
                unchecked { ++k; }
            }
            tokens[i + 1] = tok;
            unchecked { ++i; }
        }

        uint256 stepCount = uint8(route[p]);
        unchecked { p += 1; }
        if (stepCount == 0 || stepCount > MAX_STEPS) revert InvalidRoute();

        uint256 consumedMask;
        for (uint256 i; i < stepCount;) {
            if (route.length < p + 8) revert InvalidRoute();
            uint256 inIdx = uint8(route[p]);
            uint256 outIdx = uint8(route[p + 1]);
            uint16 id = uint16(bytes2(route[p + 2:p + 4]));
            uint256 shareBps = uint16(bytes2(route[p + 4:p + 6]));
            uint256 length = uint16(bytes2(route[p + 6:p + 8]));
            unchecked { p += 8; }

            if (
                inIdx >= outIdx || outIdx >= tokenCount || shareBps == 0 || shareBps > 10000
                    || length > MAX_STEP_BYTES || route.length < p + length
            ) {
                revert InvalidRoute();
            }

            uint256 avail = bal[inIdx];
            uint256 stepAmount = shareBps == 10000 ? avail : Math.mulDiv(avail, shareBps, 10000);
            if (stepAmount == 0) revert InvalidRoute();
            unchecked { bal[inIdx] = avail - stepAmount; }

            if (inIdx == 0) {
                if (perStepPull) {
                    _pullExact(tokenIn, stepAmount);
                }
            } else {
                consumedMask |= (1 << inIdx);
            }

            bal[outIdx] += _step(id, tokens[inIdx], tokens[outIdx], stepAmount, route[p:p + length]);
            unchecked { p += length; ++i; }
        }

        if (p != route.length || bal[0] != 0) revert InvalidRoute();
        for (uint256 k = 1; k < outTokenIdx;) {
            if (bal[k] != 0 || (consumedMask & (1 << k)) == 0) revert InvalidRoute();
            unchecked { ++k; }
        }
        grossOut = bal[outTokenIdx];
        if (grossOut == 0) revert Slippage();
    }

    function _pullExact(address tokenIn, uint256 amount) private {
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amount);
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn + amount) revert UnsupportedToken();
    }

    function _step(uint16 id, address input, address output, uint256 amount, bytes calldata data)
        private
        returns (uint256 received)
    {
        Adapter memory adapter = adapters[id];
        if (!adapter.active) revert InvalidRoute();
        uint256 beforeOut = IERC20(output).balanceOf(address(this));
        _tstore(PAY_ADAPTER, uint256(uint160(adapter.implementation)));
        _tstore(PAY_TOKEN, uint256(uint160(input)));
        _tstore(PAY_LEFT, amount);
        IRouteAdapterV3(adapter.implementation).swap(input, output, amount, data);
        if (_tload(PAY_LEFT) != 0) revert InvalidRoute();
        _tstore(PAY_ADAPTER, 0);
        uint256 afterOut = IERC20(output).balanceOf(address(this));
        if (afterOut <= beforeOut) revert Slippage();
        unchecked { received = afterOut - beforeOut; }
    }

    /// @notice Pays from the current step's input, only to the active adapter, in that step's input token,
    ///         never exceeding remaining `PAY_LEFT`.
    function pay(address token, address to, uint256 amount) external {
        if (msg.sender != address(uint160(_tload(PAY_ADAPTER))) || token != address(uint160(_tload(PAY_TOKEN)))) {
            revert NotPayer();
        }
        uint256 left = _tload(PAY_LEFT);
        if (amount == 0 || amount > left) revert InvalidRoute();
        unchecked { _tstore(PAY_LEFT, left - amount); }
        IERC20(token).safeTransfer(to, amount);
    }

    function _checkRecipient(address recipient) private view {
        if (
            recipient == address(0) || recipient == address(this) || recipient == nativeAlias
                || recipient == address(permit2) || registeredAdapter[recipient]
        ) {
            revert InvalidConfig();
        }
    }

    function _tstore(bytes32 slot, uint256 value) private {
        assembly ("memory-safe") { tstore(slot, value) }
    }

    function _tload(bytes32 slot) private view returns (uint256 value) {
        assembly ("memory-safe") { value := tload(slot) }
    }

    /// @dev Native USDC from pools that settle in native currency (e.g. V4 native currency pools).
    receive() external payable {}
}
