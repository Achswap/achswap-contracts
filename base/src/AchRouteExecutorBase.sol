// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IWETH9} from "./interfaces/IWETH9.sol";
import {IPermit2WitnessBase} from "./interfaces/IPermit2WitnessBase.sol";

/// @notice What the executor asks of an adapter: swap exactly `amountIn` of `tokenIn` for `tokenOut` on the pool
///         `data` names, paying the pool through the executor's `pay` and sending all output to the executor.
interface IRouteAdapterBase {
    function executor() external view returns (address);
    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external;
}

/// @title AchRouteExecutorBase
/// @notice Base Mainnet (8453) flagship route executor supporting linear (v3) and topological DAG/node-merge (v4)
///         plans, single-pull optimization for standard ERC-20s, Permit2 witness execution, native ETH/WETH9 wrapping,
///         EIP-1153 transient payment isolation, L-02 exact fee credit measurement, and an Owner (Safe) +
///         Operator (EOA) two-role security split.
/// @dev Route byte layouts (matching Arc V3 wire format):
///      - Linear (`ROUTE_VERSION_LINEAR = 3`):
///        `[0] version (3) | [1] flags (0x00 or 0x01 FLAG_SINGLE_PULL) | [2] branchCount (1..8)`
///        followed per branch by `uint128 amountIn | uint8 steps (1..8, total <= 48)` and per step by
///        `uint16 adapterId | address tokenOut | uint16 dataLen | bytes data`.
///      - Topological DAG (`ROUTE_VERSION_DAG = 4`):
///        `[0] version (4) | [1] flags (0x00 or 0x01 FLAG_SINGLE_PULL) | [2] tokenCount (2..16)`
///        followed by `address[tokenCount - 2] intermediateTokens` (nonzero, pairwise distinct, != tokenIn/tokenOut),
///        `uint8 stepCount (1..48)`, and per step (`8 B` fixed header + `dataLen`):
///        `uint8 inIdx | uint8 outIdx | uint16 adapterId | uint16 shareBps (1..10000) | uint16 dataLen | bytes data`
///        with strict topological edge order `inIdx < outIdx <= tokenCount - 1`, `consumedMask` tracking across all
///        intermediate tokens, and strict zero-leftover conservation (`bal[0] == 0` and `bal[k] == 0` for all intermediates).
contract AchRouteExecutorBase is Ownable2Step, ReentrancyGuardTransient {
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

    // Transient payment guard for the active step.
    bytes32 private constant PAY_ADAPTER = keccak256("achswap.base.executor.pay.adapter");
    bytes32 private constant PAY_TOKEN = keccak256("achswap.base.executor.pay.token");
    bytes32 private constant PAY_LEFT = keccak256("achswap.base.executor.pay.left");

    // EIP-712 Permit2 witness types (referenced types strictly alphabetical: AchRouteWitness, PartnerFeeConfig, SwapRequest, TokenPermissions).
    bytes32 public constant SWAP_REQUEST_TYPEHASH = keccak256(
        "SwapRequest(address tokenIn,address tokenOut,address recipient,uint256 amountIn,uint256 minNetAmountOut,uint256 deadline,uint64 feeConfigVersion)"
    );
    bytes32 public constant PARTNER_FEE_TYPEHASH = keccak256("PartnerFeeConfig(address recipient,uint16 bps)");
    bytes32 public constant WITNESS_TYPEHASH = keccak256(
        "AchRouteWitness(SwapRequest request,PartnerFeeConfig partner,bytes32 routeHash)PartnerFeeConfig(address recipient,uint16 bps)SwapRequest(address tokenIn,address tokenOut,address recipient,uint256 amountIn,uint256 minNetAmountOut,uint256 deadline,uint64 feeConfigVersion)"
    );
    string public constant WITNESS_TYPE_STRING =
        "AchRouteWitness witness)AchRouteWitness(SwapRequest request,PartnerFeeConfig partner,bytes32 routeHash)PartnerFeeConfig(address recipient,uint16 bps)SwapRequest(address tokenIn,address tokenOut,address recipient,uint256 amountIn,uint256 minNetAmountOut,uint256 deadline,uint64 feeConfigVersion)TokenPermissions(address token,uint256 amount)";

    bytes32 private constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes32 private constant PERMIT_WITNESS_TYPEHASH = keccak256(
        abi.encodePacked(
            "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
            WITNESS_TYPE_STRING
        )
    );

    // Packed into a single 32-byte storage slot (20 + 2 + 8 + 1 + 1 = 32 bytes).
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

    IWETH9 public immutable WETH;
    IPermit2WitnessBase public immutable permit2;

    FeeConfig private _feeConfig;
    mapping(uint16 => Adapter) public adapters;
    mapping(address => bool) public registeredAdapter;
    mapping(uint16 => PendingAdapter) public pendingAdapters;
    uint16 public pendingProtocolFeeBps;
    uint48 public pendingProtocolFeeValidAt;
    address public pendingProtocolFeeRecipient;
    uint48 public pendingRecipientValidAt;
    address public operator;

    error Unauthorized();
    error InvalidConfig();
    error InvalidRoute();
    error InvalidAdapter();
    error InvalidValue();
    error UnsupportedToken();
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

    constructor(
        address initialOwner_,
        address initialOperator_,
        address safe_,
        uint16 initialFeeBps_,
        address weth_,
        address permit2_
    ) Ownable(initialOwner_) {
        if (
            initialOwner_ == address(0) || initialOwner_ == address(this) || initialOwner_ == weth_
                || initialOwner_ == permit2_ || initialOperator_ == address(this) || initialOperator_ == weth_
                || initialOperator_ == permit2_ || safe_ == address(0) || safe_ == address(this)
                || safe_ == weth_ || safe_ == permit2_ || initialFeeBps_ > MAX_PROTOCOL_FEE_BPS
                || weth_ == address(0) || weth_.code.length == 0 || permit2_ == address(0)
                || permit2_.code.length == 0
        ) revert InvalidConfig();
        _feeConfig = FeeConfig(safe_, initialFeeBps_, 1, true, false);
        WETH = IWETH9(weth_);
        permit2 = IPermit2WitnessBase(permit2_);
        if (initialOperator_ != address(0)) {
            operator = initialOperator_;
            emit OperatorUpdated(address(0), initialOperator_);
        }
    }

    // ── Views ───────────────────────────────────────────────────────────────────────────────

    function feeConfig()
        external
        view
        returns (address protocolFeeRecipient, uint16 protocolFeeBps, uint64 version)
    {
        FeeConfig memory cfg = _feeConfig;
        return (cfg.protocolFeeRecipient, cfg.protocolFeeBps, cfg.version);
    }

    function paused() external view returns (bool) {
        return _feeConfig.paused;
    }

    function initialized() external view returns (bool) {
        return _feeConfig.initialized;
    }

    // ── Administration ──────────────────────────────────────────────────────────────────────

    /// @notice Bootstrap registration is permanently closed on first `activate()`.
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
            newOperator == address(this) || newOperator == address(WETH) || newOperator == address(permit2)
                || registeredAdapter[newOperator]
        ) revert InvalidConfig();
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    /// @notice Ownership can move via Ownable2Step, never be renounced.
    function renounceOwnership() public view override onlyOwner {
        revert InvalidConfig();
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
        if (p.validAt != 0) {
            delete pendingAdapters[id];
            emit AdapterCancelled(id, p.implementation);
        }
    }

    /// @notice IDs cannot be repointed or re-enabled. Replacement uses a new ID.
    function disableAdapter(uint16 id) external onlyOwner nonReentrant {
        if (adapters[id].implementation == address(0)) revert InvalidAdapter();
        adapters[id].active = false;
        emit AdapterDisabled(id);
    }

    function decreaseProtocolFee(uint16 bps) external onlyOwner nonReentrant {
        if (bps >= _feeConfig.protocolFeeBps) revert InvalidConfig();
        if (pendingProtocolFeeValidAt != 0) {
            uint16 cancelledBps = pendingProtocolFeeBps;
            pendingProtocolFeeValidAt = 0;
            pendingProtocolFeeBps = 0;
            emit ProtocolFeeCancelled(cancelledBps);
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
        if (pendingProtocolFeeValidAt != 0) {
            uint16 cancelledBps = pendingProtocolFeeBps;
            pendingProtocolFeeBps = 0;
            pendingProtocolFeeValidAt = 0;
            emit ProtocolFeeCancelled(cancelledBps);
        }
    }

    function executeProtocolFee() external onlyOwner nonReentrant {
        if (pendingProtocolFeeValidAt == 0 || block.timestamp < pendingProtocolFeeValidAt) revert Timelocked();
        uint16 bps = pendingProtocolFeeBps;
        pendingProtocolFeeValidAt = 0;
        pendingProtocolFeeBps = 0;
        _setFee(bps);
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
        if (pendingRecipientValidAt != 0) {
            address cancelled = pendingProtocolFeeRecipient;
            pendingProtocolFeeRecipient = address(0);
            pendingRecipientValidAt = 0;
            emit FeeRecipientCancelled(cancelled);
        }
    }

    function acceptProtocolFeeRecipient() external nonReentrant {
        if (
            msg.sender != pendingProtocolFeeRecipient || pendingRecipientValidAt == 0
                || block.timestamp < pendingRecipientValidAt
        ) revert Timelocked();
        _checkRecipient(msg.sender);
        FeeConfig memory cfg = _feeConfig;
        cfg.protocolFeeRecipient = msg.sender;
        cfg.version++;
        _feeConfig = cfg;
        pendingProtocolFeeRecipient = address(0);
        pendingRecipientValidAt = 0;
        emit FeeConfigUpdated(msg.sender, cfg.protocolFeeBps, cfg.version);
    }

    // ── EIP-712 Permit2 Witness Views ───────────────────────────────────────────────────────

    /// @notice Computes the EIP-712 witness struct hash binding `(SwapRequest, PartnerFeeConfig, keccak256(route))`.
    function permit2WitnessHash(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        bytes calldata route
    ) public pure returns (bytes32) {
        bytes32 reqHash = keccak256(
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
        bytes32 partnerHash = keccak256(abi.encode(PARTNER_FEE_TYPEHASH, partner.recipient, partner.bps));
        return keccak256(abi.encode(WITNESS_TYPEHASH, reqHash, partnerHash, keccak256(route)));
    }

    /// @notice Full EIP-712 digest signed by the user for `executeWithPermit2`.
    function permit2SigningDigest(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        bytes calldata route,
        uint256 permitNonce,
        uint256 permitDeadline
    ) external view returns (bytes32) {
        if (request.tokenIn == address(0)) revert InvalidRoute();
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_WITNESS_TYPEHASH,
                keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, request.tokenIn, request.amountIn)),
                address(this),
                permitNonce,
                permitDeadline,
                permit2WitnessHash(request, partner, route)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), structHash));
    }

    // ── Execution ───────────────────────────────────────────────────────────────────────────

    function execute(SwapRequest calldata request, PartnerFeeConfig calldata partner, bytes calldata route)
        external
        payable
        nonReentrant
        returns (uint256 netAmountOut)
    {
        (FeeConfig memory config, address tokenIn, address tokenOut) = _validateAndPrepare(request, partner, route);
        bool pull = request.tokenIn != address(0);
        if (pull) {
            if (msg.value != 0) revert InvalidValue();
        } else {
            if (msg.value != request.amountIn) revert InvalidValue();
            WETH.deposit{value: msg.value}();
        }
        netAmountOut = _executeCore(request, partner, route, config, tokenIn, tokenOut, pull);
    }

    function executeWithPermit2(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        bytes calldata route,
        uint256 permitNonce,
        uint256 permitDeadline,
        bytes calldata signature
    ) external nonReentrant returns (uint256 netAmountOut) {
        (FeeConfig memory config, address tokenIn, address tokenOut) = _validateAndPrepare(request, partner, route);
        if (request.tokenIn == address(0)) revert InvalidRoute();

        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        permit2.permitWitnessTransferFrom(
            IPermit2WitnessBase.PermitTransferFrom({
                permitted: IPermit2WitnessBase.TokenPermissions({token: tokenIn, amount: request.amountIn}),
                nonce: permitNonce,
                deadline: permitDeadline
            }),
            IPermit2WitnessBase.SignatureTransferDetails({to: address(this), requestedAmount: request.amountIn}),
            msg.sender,
            permit2WitnessHash(request, partner, route),
            WITNESS_TYPE_STRING,
            signature
        );
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn + request.amountIn) revert UnsupportedToken();

        netAmountOut = _executeCore(request, partner, route, config, tokenIn, tokenOut, false);
    }

    /// @notice Pays from the active step's input to the target designated by the active adapter.
    function pay(address token, address to, uint256 amount) external {
        if (msg.sender != address(uint160(_tload(PAY_ADAPTER))) || token != address(uint160(_tload(PAY_TOKEN)))) {
            revert NotPayer();
        }
        uint256 left = _tload(PAY_LEFT);
        if (amount == 0 || amount > left) revert InvalidRoute();
        _tstore(PAY_LEFT, left - amount);
        IERC20(token).safeTransfer(to, amount);
    }

    // ── Internal Execution ──────────────────────────────────────────────────────────────────

    function _validateAndPrepare(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        bytes calldata route
    ) private view returns (FeeConfig memory config, address tokenIn, address tokenOut) {
        config = _feeConfig;
        if (config.paused) revert Paused();
        if (block.timestamp > request.deadline) revert Expired();
        if (request.feeConfigVersion != config.version) revert StaleFeeConfig();
        if (partner.bps > MAX_PARTNER_FEE_BPS) revert InvalidConfig();
        if (partner.bps != 0) _checkRecipient(partner.recipient);
        _checkRecipient(request.recipient);
        if (request.amountIn == 0 || request.minNetAmountOut == 0 || route.length > MAX_ROUTE_BYTES) {
            revert InvalidRoute();
        }
        tokenIn = request.tokenIn == address(0) ? address(WETH) : request.tokenIn;
        tokenOut = request.tokenOut == address(0) ? address(WETH) : request.tokenOut;
        if (tokenIn == tokenOut) revert InvalidRoute();
    }

    function _executeCore(
        SwapRequest calldata request,
        PartnerFeeConfig calldata partner,
        bytes calldata route,
        FeeConfig memory config,
        address tokenIn,
        address tokenOut,
        bool pull
    ) private returns (uint256 netAmountOut) {
        if (route.length < 2) revert InvalidRoute();
        uint8 version = uint8(route[0]);
        uint256 grossOut;
        if (version == ROUTE_VERSION_LINEAR) {
            grossOut = _runLinear(route, tokenIn, tokenOut, request.amountIn, pull);
        } else if (version == ROUTE_VERSION_DAG) {
            grossOut = _runDag(route, tokenIn, tokenOut, request.amountIn, pull);
        } else {
            revert InvalidRoute();
        }

        uint256 protocolFee = config.protocolFeeBps == 0 ? 0 : Math.mulDiv(grossOut, config.protocolFeeBps, 10000);
        uint256 partnerFee = partner.bps == 0 ? 0 : Math.mulDiv(grossOut, partner.bps, 10000);
        uint256 nominalNet = grossOut - protocolFee - partnerFee;
        uint256 protocolFeeCredited;
        uint256 partnerFeeCredited;

        if (request.tokenOut == address(0)) {
            // Fees are paid in WETH so Safe/contract fee recipients never fail on raw ETH receive().
            if (protocolFee != 0) IERC20(address(WETH)).safeTransfer(config.protocolFeeRecipient, protocolFee);
            if (partnerFee != 0) IERC20(address(WETH)).safeTransfer(partner.recipient, partnerFee);
            protocolFeeCredited = protocolFee;
            partnerFeeCredited = partnerFee;
            if (nominalNet < request.minNetAmountOut) revert Slippage();
            WETH.withdraw(nominalNet);
            (bool ok,) = request.recipient.call{value: nominalNet}("");
            if (!ok) revert NativeTransferFailed();
            netAmountOut = nominalNet;
        } else if (tokenOut == address(WETH)) {
            if (protocolFee != 0) IERC20(tokenOut).safeTransfer(config.protocolFeeRecipient, protocolFee);
            if (partnerFee != 0) IERC20(tokenOut).safeTransfer(partner.recipient, partnerFee);
            protocolFeeCredited = protocolFee;
            partnerFeeCredited = partnerFee;
            if (nominalNet < request.minNetAmountOut) revert Slippage();
            IERC20(tokenOut).safeTransfer(request.recipient, nominalNet);
            netAmountOut = nominalNet;
        } else {
            // L-02: measure actual credited fee deltas; measure user beforeRecipient strictly AFTER both fees.
            if (protocolFee != 0) {
                protocolFeeCredited = _transferMeasured(tokenOut, config.protocolFeeRecipient, protocolFee);
            }
            if (partnerFee != 0) {
                partnerFeeCredited = _transferMeasured(tokenOut, partner.recipient, partnerFee);
            }
            netAmountOut = _transferMeasured(tokenOut, request.recipient, nominalNet);
            if (netAmountOut < request.minNetAmountOut) revert Slippage();
        }

        emit Executed(
            msg.sender,
            request.recipient,
            request.tokenOut,
            request.tokenIn,
            request.amountIn,
            grossOut,
            netAmountOut,
            protocolFeeCredited,
            partner.bps == 0 ? address(0) : partner.recipient,
            partnerFeeCredited,
            keccak256(route)
        );
    }

    struct LinearState {
        uint256 p;
        uint256 totalInput;
        uint256 totalSteps;
        uint256 grossOut;
    }

    function _runLinear(bytes calldata route, address tokenIn, address tokenOut, uint256 amountIn, bool pull)
        private
        returns (uint256)
    {
        if (route.length < 3) revert InvalidRoute();
        uint8 flags = uint8(route[1]);
        if (flags > FLAG_SINGLE_PULL) revert InvalidRoute();
        bool singlePull = (flags & FLAG_SINGLE_PULL) != 0;
        uint256 branchCount = uint8(route[2]);
        if (branchCount == 0 || branchCount > MAX_BRANCHES) revert InvalidRoute();

        if (pull && singlePull) {
            _pullExact(tokenIn, amountIn);
        }
        bool pullPerBranch = pull && !singlePull;

        LinearState memory st;
        st.p = 3;
        for (uint256 i; i < branchCount; ++i) {
            if (route.length < st.p + 17) revert InvalidRoute();
            uint256 carried = uint128(bytes16(route[st.p:st.p + 16]));
            uint256 steps = uint8(route[st.p + 16]);
            st.p += 17;
            st.totalInput += carried;
            st.totalSteps += steps;
            if (
                carried == 0 || steps == 0 || steps > MAX_STEPS_PER_BRANCH || st.totalSteps > MAX_STEPS
                    || st.totalInput > amountIn
            ) revert InvalidRoute();

            if (pullPerBranch) {
                _pullExact(tokenIn, carried);
            }

            (uint256 branchOut, uint256 nextP) = _runLinearBranch(route, st.p, steps, tokenIn, tokenOut, carried);
            st.p = nextP;
            st.grossOut += branchOut;
        }
        if (st.p != route.length || st.totalInput != amountIn) revert InvalidRoute();
        return st.grossOut;
    }

    function _runLinearBranch(
        bytes calldata route,
        uint256 p,
        uint256 steps,
        address input,
        address tokenOut,
        uint256 carried
    ) private returns (uint256 branchOut, uint256 nextP) {
        for (uint256 j; j < steps; ++j) {
            if (route.length < p + 24) revert InvalidRoute();
            uint16 id = uint16(bytes2(route[p:p + 2]));
            address output = address(bytes20(route[p + 2:p + 22]));
            uint256 length = uint16(bytes2(route[p + 22:p + 24]));
            p += 24;
            if (output == input || output == address(0) || length > MAX_STEP_BYTES || route.length < p + length) {
                revert InvalidRoute();
            }
            carried = _step(id, input, output, carried, route[p:p + length]);
            p += length;
            input = output;
        }
        if (input != tokenOut) revert InvalidRoute();
        return (carried, p);
    }

    /// @dev Decodes and executes a `ROUTE_VERSION_DAG` (`v4`) topological DAG route using 8-byte step headers
    ///      (`uint8 inIdx | uint8 outIdx | uint16 adapterId | uint16 shareBps | uint16 dataLen`) and strict
    ///      `consumedMask` + zero-leftover conservation across all intermediate tokens.
    function _runDag(bytes calldata route, address tokenIn, address tokenOut, uint256 amountIn, bool pull)
        private
        returns (uint256 grossOut)
    {
        if (route.length < 4) revert InvalidRoute();
        uint8 flags = uint8(route[1]);
        if (flags > FLAG_SINGLE_PULL) revert InvalidRoute();
        bool singlePull = (flags & FLAG_SINGLE_PULL) != 0;

        uint256 tokenCount = uint8(route[2]);
        if (tokenCount < 2 || tokenCount > MAX_DAG_TOKENS) revert InvalidRoute();
        (address[] memory tokens, uint256 p) = _readDagTokens(route, tokenCount, tokenIn, tokenOut);
        if (route.length < p + 1) revert InvalidRoute();

        uint256 stepCount = uint8(route[p]);
        p += 1;
        if (stepCount == 0 || stepCount > MAX_STEPS) revert InvalidRoute();

        if (pull && singlePull) {
            _pullExact(tokenIn, amountIn);
        }

        uint256[] memory bal = new uint256[](tokenCount);
        bal[0] = amountIn;
        uint256 outTokenIdx = tokenCount - 1;
        uint256 consumedMask = 0;

        for (uint256 s; s < stepCount; ++s) {
            uint256 stepMask;
            (p, stepMask) = _runDagStep(route, p, tokens, bal, outTokenIdx, pull && !singlePull);
            consumedMask |= stepMask;
        }

        if (p != route.length || bal[0] != 0) revert InvalidRoute();
        for (uint256 k = 1; k < outTokenIdx; ++k) {
            if (bal[k] != 0 || (consumedMask & (1 << k)) == 0) revert InvalidRoute();
        }
        grossOut = bal[outTokenIdx];
        if (grossOut == 0) revert Slippage();
    }

    function _readDagTokens(bytes calldata route, uint256 tokenCount, address tokenIn, address tokenOut)
        private
        pure
        returns (address[] memory tokens, uint256 p)
    {
        uint256 intermediateCount = tokenCount - 2;
        p = 3 + intermediateCount * 20;
        if (route.length < p + 1) revert InvalidRoute();

        tokens = new address[](tokenCount);
        tokens[0] = tokenIn;
        tokens[tokenCount - 1] = tokenOut;

        for (uint256 i; i < intermediateCount; ++i) {
            uint256 tokOff = 3 + i * 20;
            address tok = address(bytes20(route[tokOff:tokOff + 20]));
            if (tok == address(0) || tok == tokenOut) revert InvalidRoute();
            uint256 idx = i + 1;
            for (uint256 j; j < idx; ++j) {
                if (tokens[j] == tok) revert InvalidRoute();
            }
            tokens[idx] = tok;
        }
    }

    function _runDagStep(
        bytes calldata route,
        uint256 p,
        address[] memory tokens,
        uint256[] memory bal,
        uint256 outTokenIdx,
        bool pullPerStep
    ) private returns (uint256 nextP, uint256 stepMask) {
        if (route.length < p + 8) revert InvalidRoute();
        uint256 inIdx = uint8(route[p]);
        uint256 outIdx = uint8(route[p + 1]);
        uint16 id = uint16(bytes2(route[p + 2:p + 4]));
        uint256 shareBps = uint16(bytes2(route[p + 4:p + 6]));
        uint256 length = uint16(bytes2(route[p + 6:p + 8]));
        p += 8;

        // Strict topological ordering (`inIdx < outIdx <= outTokenIdx`) eliminates all backward edges & cycles.
        if (
            inIdx >= outIdx || outIdx > outTokenIdx || shareBps == 0 || shareBps > 10000
                || length > MAX_STEP_BYTES || route.length < p + length
        ) revert InvalidRoute();

        uint256 avail = bal[inIdx];
        uint256 stepAmount = shareBps == 10000 ? avail : Math.mulDiv(avail, shareBps, 10000);
        if (stepAmount == 0) revert InvalidRoute();
        bal[inIdx] = avail - stepAmount;
        stepMask = 1 << inIdx;

        if (pullPerStep && inIdx == 0) {
            _pullExact(tokens[0], stepAmount);
        }

        uint256 received = _step(id, tokens[inIdx], tokens[outIdx], stepAmount, route[p:p + length]);
        bal[outIdx] += received;
        return (p + length, stepMask);
    }

    function _pullExact(address tokenIn, uint256 amount) private {
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amount);
        if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn + amount) revert UnsupportedToken();
    }

    function _transferMeasured(address token, address to, uint256 amount) private returns (uint256 credited) {
        uint256 beforeBal = IERC20(token).balanceOf(to);
        IERC20(token).safeTransfer(to, amount);
        uint256 afterBal = IERC20(token).balanceOf(to);
        credited = afterBal > beforeBal ? afterBal - beforeBal : 0;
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
        IRouteAdapterBase(adapter.implementation).swap(input, output, amount, data);
        if (_tload(PAY_LEFT) != 0) revert InvalidRoute();
        _tstore(PAY_ADAPTER, 0);
        received = IERC20(output).balanceOf(address(this)) - beforeOut;
        if (received == 0) revert Slippage();
    }

    // ── Internal Admin & Helpers ────────────────────────────────────────────────────────────

    function _checkAdapter(uint16 id, address implementation) private view {
        if (
            id == 0 || adapters[id].implementation != address(0) || implementation.code.length == 0
                || registeredAdapter[implementation] || implementation == _feeConfig.protocolFeeRecipient
                || implementation == pendingProtocolFeeRecipient || implementation == address(this)
                || implementation == address(WETH) || implementation == address(permit2)
                || (operator != address(0) && implementation == operator)
                || IRouteAdapterBase(implementation).executor() != address(this)
        ) revert InvalidAdapter();
    }

    function _addAdapter(uint16 id, address implementation) private {
        _checkAdapter(id, implementation);
        adapters[id] = Adapter(implementation, true);
        registeredAdapter[implementation] = true;
        emit AdapterAdded(id, implementation);
    }

    function _setFee(uint16 bps) private {
        FeeConfig memory cfg = _feeConfig;
        cfg.protocolFeeBps = bps;
        cfg.version++;
        _feeConfig = cfg;
        emit FeeConfigUpdated(cfg.protocolFeeRecipient, bps, cfg.version);
    }

    function _checkRecipient(address recipient) private view {
        if (
            recipient == address(0) || recipient == address(this) || registeredAdapter[recipient]
                || recipient == address(WETH) || recipient == address(permit2)
        ) revert InvalidConfig();
    }

    function _tstore(bytes32 slot, uint256 value) private {
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }

    function _tload(bytes32 slot) private view returns (uint256 value) {
        assembly ("memory-safe") {
            value := tload(slot)
        }
    }

    /// @dev Only accepts native ETH unwrapped from canonical WETH9.
    receive() external payable {
        if (msg.sender != address(WETH)) revert InvalidValue();
    }
}
