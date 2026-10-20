// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice What the executor asks of an adapter: swap exactly `amountIn` of `tokenIn` for `tokenOut` on the pool
///         `data` names, paying the pool through the executor's `pay` and sending all output to the executor.
interface IRouteAdapterV2 {
    function executor() external view returns (address);
    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external;
}

/// @notice Executes an already discovered exact-input plan, as AchRouteExecutor does, for less gas.
/// @dev Differences from AchRouteExecutor (same administration, fees, limits and events):
///      - Input stays here until a pool asks for it: an adapter pays the pool (or whoever must hold the input) through
///        `pay`, which only the adapter running the current step may call, only in that step's input token and only up
///        to the step's amount. The step must spend all of it. No transfer into the adapter and back out.
///      - Output of every step is measured here, by balance, once; adapters do not measure again.
///      - Arc's native USDC and its ERC20 interface are one balance, so native input and output need no conversion
///        step: routes carry USDC as the ERC20 (`nativeAlias`) and the request's `address(0)` is translated here.
///      - Routes are packed bytes read straight from calldata (no ABI decode into memory and re-encode to check it):
///          uint8 version (2) | uint8 branches | per branch: uint128 amountIn | uint8 steps |
///          per step: uint16 adapterId | address tokenOut | uint16 dataLength | data
///        and must be consumed exactly. Amounts for native USDC input are in the ERC20's units.
///      - An ERC20 input is pulled from the caller one branch at a time, so the executor never holds more of it than
///        the step it pays: a token that taxes a transfer into its pool out of whatever else the sender holds (ARGUS
///        into its 1% Uniswap V3 pool: 1,010 debited for 1,000 sent, nothing extra when the sender holds exactly the
///        amount) cannot take it from the other branches' input, as AchRouteExecutor's adapters never held more either.
///      Unsupported taxed or rebasing tokens still revert: each pulled input is checked by balance, an intermediate one
///      leaves the executor short of what the next pool asks, and the recipient's received output is measured.
contract AchRouteExecutorV2 is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint16 public constant MAX_PROTOCOL_FEE_BPS = 100;
    uint16 public constant MAX_PARTNER_FEE_BPS = 100;
    uint256 public constant CONFIG_DELAY = 2 days;
    uint256 public constant MAX_BRANCHES = 8;
    uint256 public constant MAX_STEPS = 32;
    uint256 public constant MAX_STEPS_PER_BRANCH = 8;
    uint256 public constant MAX_ROUTE_BYTES = 24576;
    uint256 public constant MAX_STEP_BYTES = 2048;
    uint8 public constant ROUTE_VERSION = 2;

    // The step being executed (transient): who may draw on `pay`, in which token, and how much is left.
    bytes32 private constant PAY_ADAPTER = keccak256("achswap.executor2.pay.adapter");
    bytes32 private constant PAY_TOKEN = keccak256("achswap.executor2.pay.token");
    bytes32 private constant PAY_LEFT = keccak256("achswap.executor2.pay.left");

    struct FeeConfig { address protocolFeeRecipient; uint16 protocolFeeBps; uint64 version; }
    struct SwapRequest {
        address tokenIn;
        address tokenOut;
        address recipient;
        uint256 amountIn;
        uint256 minNetAmountOut;
        uint256 deadline;
        uint64 feeConfigVersion;
    }
    struct PartnerFeeConfig { address recipient; uint16 bps; }
    struct Adapter { address implementation; bool active; }
    struct PendingAdapter { address implementation; uint48 validAt; }

    FeeConfig public feeConfig;
    mapping(uint16 => Adapter) public adapters;
    mapping(address => bool) public registeredAdapter;
    mapping(uint16 => PendingAdapter) public pendingAdapters;
    bool public paused = true;
    bool public initialized;
    address public immutable nativeAlias;
    uint256 public immutable nativeScale;
    uint16 public pendingProtocolFeeBps;
    uint48 public pendingProtocolFeeValidAt;
    address public pendingProtocolFeeRecipient;
    uint48 public pendingRecipientValidAt;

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
    event AdapterDisabled(uint16 indexed id);
    event PauseSet(bool paused);
    event FeeConfigUpdated(address indexed recipient, uint16 bps, uint64 version);
    event ProtocolFeeScheduled(uint16 bps, uint48 validAt);
    event FeeRecipientScheduled(address indexed recipient, uint48 validAt);
    event Executed(address indexed payer, address indexed recipient, address indexed tokenOut,
        address tokenIn, uint256 amountIn, uint256 grossOut, uint256 netOut,
        uint256 protocolFee, address partnerRecipient, uint256 partnerFee, bytes32 routeHash);

    /// @param nativeAlias_ The chain's ERC20 interface to its native currency (Arc: 0x3600..., USDC).
    /// @param nativeScale_ Native units per unit of that interface (Arc: 1e12).
    constructor(address safe, uint16 initialFeeBps, address nativeAlias_, uint256 nativeScale_) Ownable(msg.sender) {
        if (safe == address(0) || safe == address(this) || initialFeeBps > MAX_PROTOCOL_FEE_BPS
            || nativeAlias_ == address(0) || nativeScale_ == 0 || nativeScale_ > 1e18) revert InvalidConfig();
        feeConfig = FeeConfig(safe, initialFeeBps, 1);
        nativeAlias = nativeAlias_;
        nativeScale = nativeScale_;
    }

    // ── administration (as AchRouteExecutor) ─────────────────────────────────────────────

    /// @notice Bootstrap is permanently closed when the first activation occurs.
    function addInitialAdapter(uint16 id, address implementation) external onlyOwner nonReentrant {
        if (initialized) revert InvalidConfig();
        _addAdapter(id, implementation);
    }

    function activate() external onlyOwner nonReentrant {
        initialized = true;
        paused = false;
        emit PauseSet(false);
    }

    function pause() external onlyOwner nonReentrant { paused = true; emit PauseSet(true); }

    /// @notice Administration can move through two-step ownership, never be discarded.
    function renounceOwnership() public override onlyOwner { revert InvalidConfig(); }

    function scheduleAdapter(uint16 id, address implementation) external onlyOwner nonReentrant {
        _checkAdapter(id, implementation);
        uint48 validAt = uint48(block.timestamp + CONFIG_DELAY);
        pendingAdapters[id] = PendingAdapter(implementation, validAt);
        emit AdapterScheduled(id, implementation, validAt);
    }

    function activateAdapter(uint16 id) external nonReentrant {
        PendingAdapter memory p = pendingAdapters[id];
        if (p.validAt == 0 || block.timestamp < p.validAt) revert Timelocked();
        delete pendingAdapters[id];
        _addAdapter(id, p.implementation);
    }

    function cancelAdapter(uint16 id) external onlyOwner nonReentrant { delete pendingAdapters[id]; }

    /// @notice IDs cannot be repointed or re-enabled. Replacement uses a new ID.
    function disableAdapter(uint16 id) external onlyOwner nonReentrant {
        if (adapters[id].implementation == address(0)) revert InvalidAdapter();
        adapters[id].active = false;
        emit AdapterDisabled(id);
    }

    function _checkAdapter(uint16 id, address implementation) private view {
        if (id == 0 || adapters[id].implementation != address(0) || implementation.code.length == 0
            || registeredAdapter[implementation] || implementation == feeConfig.protocolFeeRecipient
            || IRouteAdapterV2(implementation).executor() != address(this)) revert InvalidAdapter();
    }

    function _addAdapter(uint16 id, address implementation) private {
        _checkAdapter(id, implementation);
        adapters[id] = Adapter(implementation, true);
        registeredAdapter[implementation] = true;
        emit AdapterAdded(id, implementation);
    }

    function decreaseProtocolFee(uint16 bps) external onlyOwner nonReentrant {
        if (bps >= feeConfig.protocolFeeBps) revert InvalidConfig();
        pendingProtocolFeeValidAt = 0;
        pendingProtocolFeeBps = 0;
        _setFee(bps);
    }

    function scheduleProtocolFee(uint16 bps) external onlyOwner nonReentrant {
        if (bps <= feeConfig.protocolFeeBps || bps > MAX_PROTOCOL_FEE_BPS) revert InvalidConfig();
        pendingProtocolFeeBps = bps;
        pendingProtocolFeeValidAt = uint48(block.timestamp + CONFIG_DELAY);
        emit ProtocolFeeScheduled(bps, pendingProtocolFeeValidAt);
    }

    function cancelProtocolFee() external onlyOwner nonReentrant {
        pendingProtocolFeeBps = 0;
        pendingProtocolFeeValidAt = 0;
    }

    function executeProtocolFee() external nonReentrant {
        if (pendingProtocolFeeValidAt == 0 || block.timestamp < pendingProtocolFeeValidAt) revert Timelocked();
        uint16 bps = pendingProtocolFeeBps;
        pendingProtocolFeeValidAt = 0;
        pendingProtocolFeeBps = 0;
        _setFee(bps);
    }

    function _setFee(uint16 bps) private {
        feeConfig.protocolFeeBps = bps;
        feeConfig.version++;
        emit FeeConfigUpdated(feeConfig.protocolFeeRecipient, bps, feeConfig.version);
    }

    function scheduleProtocolFeeRecipient(address recipient) external onlyOwner nonReentrant {
        _checkRecipient(recipient);
        pendingProtocolFeeRecipient = recipient;
        pendingRecipientValidAt = uint48(block.timestamp + CONFIG_DELAY);
        emit FeeRecipientScheduled(recipient, pendingRecipientValidAt);
    }

    function cancelProtocolFeeRecipient() external onlyOwner nonReentrant {
        pendingProtocolFeeRecipient = address(0);
        pendingRecipientValidAt = 0;
    }

    function acceptProtocolFeeRecipient() external nonReentrant {
        if (msg.sender != pendingProtocolFeeRecipient || pendingRecipientValidAt == 0
            || block.timestamp < pendingRecipientValidAt) revert Timelocked();
        _checkRecipient(msg.sender);
        feeConfig.protocolFeeRecipient = msg.sender;
        feeConfig.version++;
        pendingProtocolFeeRecipient = address(0);
        pendingRecipientValidAt = 0;
        emit FeeConfigUpdated(msg.sender, feeConfig.protocolFeeBps, feeConfig.version);
    }

    // ── execution ─────────────────────────────────────────────────────────────────────────

    function execute(SwapRequest calldata request, PartnerFeeConfig calldata partner, bytes calldata route)
        external payable nonReentrant returns (uint256 netAmountOut)
    {
        if (paused) revert Paused();
        if (block.timestamp > request.deadline) revert Expired();
        FeeConfig memory config = feeConfig;
        if (request.feeConfigVersion != config.version) revert StaleFeeConfig();
        if (partner.bps > MAX_PARTNER_FEE_BPS) revert InvalidConfig();
        if (partner.bps != 0) _checkRecipient(partner.recipient);
        _checkRecipient(request.recipient);
        if (request.amountIn == 0 || request.minNetAmountOut == 0 || route.length > MAX_ROUTE_BYTES) revert InvalidRoute();
        address tokenIn = request.tokenIn == address(0) ? nativeAlias : request.tokenIn;
        address tokenOut = request.tokenOut == address(0) ? nativeAlias : request.tokenOut;
        if (tokenIn == tokenOut) revert InvalidRoute();

        // Native USDC arrives as msg.value and is already the ERC20 balance; what is below one ERC20 unit goes back.
        // An ERC20 input is pulled per branch (_run).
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

        uint256 protocolFee = Math.mulDiv(grossOut, config.protocolFeeBps, 10000);
        uint256 partnerFee = Math.mulDiv(grossOut, partner.bps, 10000);
        uint256 nominalNet = grossOut - protocolFee - partnerFee;
        // Fees are paid in the ERC20 (for native output: the same balance).
        if (protocolFee != 0) IERC20(tokenOut).safeTransfer(config.protocolFeeRecipient, protocolFee);
        if (partnerFee != 0) IERC20(tokenOut).safeTransfer(partner.recipient, partnerFee);
        uint256 scale = 1;
        if (request.tokenOut == address(0)) {
            scale = nativeScale;
            netAmountOut = nominalNet * scale;
            if (netAmountOut < request.minNetAmountOut) revert Slippage();
            (bool ok,) = request.recipient.call{value: netAmountOut}("");
            if (!ok) revert NativeTransferFailed();
        } else if (tokenOut == nativeAlias) {
            netAmountOut = nominalNet;
            if (netAmountOut < request.minNetAmountOut) revert Slippage();
            IERC20(tokenOut).safeTransfer(request.recipient, nominalNet);
        } else {
            if (nominalNet < request.minNetAmountOut) revert Slippage();
            // Start after fee payments: rebates to the user never satisfy their swap minimum.
            uint256 beforeRecipient = IERC20(tokenOut).balanceOf(request.recipient);
            IERC20(tokenOut).safeTransfer(request.recipient, nominalNet);
            netAmountOut = IERC20(tokenOut).balanceOf(request.recipient) - beforeRecipient;
            if (netAmountOut < request.minNetAmountOut) revert Slippage();
        }
        if (nativeDust != 0) {
            (bool ok,) = msg.sender.call{value: nativeDust}("");
            if (!ok) revert NativeTransferFailed();
        }
        emit Executed(msg.sender, request.recipient, request.tokenOut, request.tokenIn, request.amountIn,
            grossOut * scale, netAmountOut, protocolFee * scale, partner.recipient, partnerFee * scale, keccak256(route));
    }

    /// @dev Reads and executes the packed route in one pass; an invalid route reverts wherever it is found. Every
    ///      branch starts with its share of the input (pulled from the caller then, when `pull`) and must end in
    ///      `tokenOut`; the shares must add up to the input.
    function _run(bytes calldata route, address tokenIn, address tokenOut, uint256 amountIn, bool pull)
        private returns (uint256 grossOut)
    {
        if (route.length < 2 || uint8(route[0]) != ROUTE_VERSION) revert InvalidRoute();
        uint256 branchCount = uint8(route[1]);
        if (branchCount == 0 || branchCount > MAX_BRANCHES) revert InvalidRoute();
        uint256 p = 2;
        uint256 totalInput;
        uint256 totalSteps;
        for (uint256 i; i < branchCount; ++i) {
            if (route.length < p + 17) revert InvalidRoute();
            uint256 carried = uint128(bytes16(route[p:p + 16]));
            uint256 steps = uint8(route[p + 16]);
            p += 17;
            totalInput += carried;
            totalSteps += steps;
            if (carried == 0 || steps == 0 || steps > MAX_STEPS_PER_BRANCH || totalSteps > MAX_STEPS
                || totalInput > amountIn) revert InvalidRoute();
            if (pull) {
                uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
                IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), carried);
                if (IERC20(tokenIn).balanceOf(address(this)) != beforeIn + carried) revert UnsupportedToken();
            }
            address input = tokenIn;
            for (uint256 j; j < steps; ++j) {
                if (route.length < p + 24) revert InvalidRoute();
                uint16 id = uint16(bytes2(route[p:p + 2]));
                address output = address(bytes20(route[p + 2:p + 22]));
                uint256 length = uint16(bytes2(route[p + 22:p + 24]));
                p += 24;
                if (output == input || output == address(0) || length > MAX_STEP_BYTES || route.length < p + length)
                    revert InvalidRoute();
                carried = _step(id, input, output, carried, route[p:p + length]);
                p += length;
                input = output;
            }
            if (input != tokenOut) revert InvalidRoute();
            grossOut += carried;
        }
        if (p != route.length || totalInput != amountIn) revert InvalidRoute();
    }

    function _step(uint16 id, address input, address output, uint256 amount, bytes calldata data)
        private returns (uint256 received)
    {
        Adapter memory adapter = adapters[id];
        if (!adapter.active) revert InvalidRoute();
        uint256 beforeOut = IERC20(output).balanceOf(address(this));
        _tstore(PAY_ADAPTER, uint256(uint160(adapter.implementation)));
        _tstore(PAY_TOKEN, uint256(uint160(input)));
        _tstore(PAY_LEFT, amount);
        IRouteAdapterV2(adapter.implementation).swap(input, output, amount, data);
        // The adapter spent exactly this step's input.
        if (_tload(PAY_LEFT) != 0) revert InvalidRoute();
        _tstore(PAY_ADAPTER, 0);
        received = IERC20(output).balanceOf(address(this)) - beforeOut;
        if (received == 0) revert Slippage();
    }

    /// @notice Pays from the current step's input, at the adapter's direction (the pool, the pool manager, or the
    ///         adapter itself where a protocol pulls from it). Only the adapter running the step, only its input
    ///         token, never more than what is left of the step's amount.
    function pay(address token, address to, uint256 amount) external {
        if (msg.sender != address(uint160(_tload(PAY_ADAPTER))) || token != address(uint160(_tload(PAY_TOKEN))))
            revert NotPayer();
        uint256 left = _tload(PAY_LEFT);
        if (amount > left) revert InvalidRoute();
        _tstore(PAY_LEFT, left - amount);
        IERC20(token).safeTransfer(to, amount);
    }

    function _checkRecipient(address recipient) private view {
        if (recipient == address(0) || recipient == address(this) || registeredAdapter[recipient]) revert InvalidConfig();
    }

    function _tstore(bytes32 slot, uint256 value) private {
        assembly ("memory-safe") { tstore(slot, value) }
    }

    function _tload(bytes32 slot) private view returns (uint256 value) {
        assembly ("memory-safe") { value := tload(slot) }
    }

    /// @dev Native USDC from pools that settle in it (V4 pools on the native currency).
    receive() external payable {}
}
