// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IRouteExecutionAdapter {
    function executor() external view returns (address);
    function execute(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data, address recipient)
        external payable returns (uint256);
}

/// @notice Executes an already discovered exact-input plan. No pool discovery, vault,
///         arbitrary calls, or delegatecall. Unsupported taxed/rebasing tokens revert.
contract AchRouteExecutor is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint16 public constant MAX_PROTOCOL_FEE_BPS = 100;
    uint16 public constant MAX_PARTNER_FEE_BPS = 100;
    uint256 public constant CONFIG_DELAY = 2 days;
    uint256 public constant MAX_BRANCHES = 8;
    uint256 public constant MAX_STEPS = 32;
    uint256 public constant MAX_STEPS_PER_BRANCH = 8;
    uint256 public constant MAX_ROUTE_BYTES = 24576;
    uint256 public constant MAX_STEP_BYTES = 2048;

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
    struct Step { uint16 adapterId; address tokenOut; bytes data; }
    struct Branch { uint256 amountIn; Step[] steps; }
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

    constructor(address safe, uint16 initialFeeBps, address nativeAlias_, uint256 nativeScale_)
        Ownable(msg.sender)
    {
        if (safe == address(0) || safe == address(this) || initialFeeBps > MAX_PROTOCOL_FEE_BPS
            || nativeScale_ == 0 || nativeScale_ > 1e18
            || (nativeAlias_ == address(0) && nativeScale_ != 1)) revert InvalidConfig();
        feeConfig = FeeConfig(safe, initialFeeBps, 1);
        nativeAlias = nativeAlias_;
        nativeScale = nativeScale_;
    }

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
            || IRouteExecutionAdapter(implementation).executor() != address(this)) revert InvalidAdapter();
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
        if (request.amountIn == 0 || request.minNetAmountOut == 0 || request.tokenIn == request.tokenOut
            || route.length > MAX_ROUTE_BYTES) revert InvalidRoute();
        if (msg.value != (request.tokenIn == address(0) ? request.amountIn : 0)) revert InvalidValue();

        (uint8 version, Branch[] memory branches) = abi.decode(route, (uint8, Branch[]));
        if (version != 1 || branches.length == 0 || branches.length > MAX_BRANCHES) revert InvalidRoute();
        // Reject noncanonical ABI encodings, including ignored trailing data.
        if (keccak256(route) != keccak256(abi.encode(version, branches))) revert InvalidRoute();
        address[] memory tokens = new address[](MAX_STEPS + 1);
        uint256 tokenCount = 1;
        tokens[0] = request.tokenIn;
        uint256 totalInput;
        uint256 totalSteps;
        for (uint256 i; i < branches.length; ++i) {
            Branch memory branch = branches[i];
            if (branch.amountIn == 0 || branch.steps.length == 0 || branch.steps.length > MAX_STEPS_PER_BRANCH)
                revert InvalidRoute();
            totalInput += branch.amountIn;
            totalSteps += branch.steps.length;
            if (totalSteps > MAX_STEPS) revert InvalidRoute();
            address input = request.tokenIn;
            for (uint256 j; j < branch.steps.length; ++j) {
                Step memory step = branch.steps[j];
                if (!adapters[step.adapterId].active || step.tokenOut == input || step.data.length > MAX_STEP_BYTES)
                    revert InvalidRoute();
                bool exists;
                for (uint256 k; k < tokenCount; ++k) if (tokens[k] == step.tokenOut) { exists = true; break; }
                if (!exists) tokens[tokenCount++] = step.tokenOut;
                input = step.tokenOut;
            }
            if (input != request.tokenOut) revert InvalidRoute();
        }
        if (totalInput != request.amountIn) revert InvalidRoute();

        // Native + Arc ERC20 USDC share one balance: protect the raw balance once.
        uint256 nativeReserve = address(this).balance - msg.value;
        uint256[] memory reserves = new uint256[](tokenCount);
        for (uint256 i; i < tokenCount; ++i) {
            if (tokens[i] != address(0) && tokens[i] != nativeAlias) reserves[i] = _balance(tokens[i]);
        }
        if (request.tokenIn != address(0)) {
            uint256 beforeIn = _balance(request.tokenIn);
            IERC20(request.tokenIn).safeTransferFrom(msg.sender, address(this), request.amountIn);
            if (_balance(request.tokenIn) != beforeIn + request.amountIn) revert UnsupportedToken();
        }
        uint256 grossOut;
        for (uint256 i; i < branches.length; ++i) {
            uint256 carried = branches[i].amountIn;
            address input = request.tokenIn;
            for (uint256 j; j < branches[i].steps.length; ++j) {
                Step memory step = branches[i].steps[j];
                // Sub-ERC20-unit native dust remains isolated here and is refunded below.
                if (input == address(0)) carried -= carried % nativeScale;
                if (carried == 0) revert InvalidRoute();
                carried = _executeStep(input, carried, step);
                input = step.tokenOut;
            }
            grossOut += carried;
        }
        uint256 protocolFee = Math.mulDiv(grossOut, config.protocolFeeBps, 10000);
        uint256 partnerFee = Math.mulDiv(grossOut, partner.bps, 10000);
        uint256 nominalNet = grossOut - protocolFee - partnerFee;
        if (nominalNet < request.minNetAmountOut) revert Slippage();
        _pay(request.tokenOut, config.protocolFeeRecipient, protocolFee);
        _pay(request.tokenOut, partner.recipient, partnerFee);
        // Start after fee payments: rebates to the user never satisfy their swap minimum.
        uint256 beforeRecipient = request.tokenOut == address(0) ? 0 : IERC20(request.tokenOut).balanceOf(request.recipient);
        _pay(request.tokenOut, request.recipient, nominalNet);
        netAmountOut = request.tokenOut == address(0) ? nominalNet
            : IERC20(request.tokenOut).balanceOf(request.recipient) - beforeRecipient;
        if (netAmountOut < request.minNetAmountOut) revert Slippage();

        // Refund only this call's residuals, never old donations. Alias is covered in raw native.
        for (uint256 i; i < tokenCount; ++i) {
            address token = tokens[i];
            if (token == address(0) || token == nativeAlias) continue;
            uint256 balance = _balance(token);
            if (balance < reserves[i]) revert UnsupportedToken();
            _pay(token, msg.sender, balance - reserves[i]);
        }
        if (address(this).balance < nativeReserve) revert UnsupportedToken();
        _pay(address(0), msg.sender, address(this).balance - nativeReserve);
        emit Executed(msg.sender, request.recipient, request.tokenOut, request.tokenIn, request.amountIn,
            grossOut, netAmountOut, protocolFee, partner.recipient, partnerFee, keccak256(route));
    }

    function _executeStep(address input, uint256 amount, Step memory step) private returns (uint256 output) {
        address adapter = adapters[step.adapterId].implementation;
        uint256 value;
        if (input == address(0)) value = amount;
        else {
            uint256 beforeAdapter = IERC20(input).balanceOf(adapter);
            _pay(input, adapter, amount);
            if (IERC20(input).balanceOf(adapter) != beforeAdapter + amount) revert UnsupportedToken();
        }
        uint256 beforeOut = _balance(step.tokenOut);
        // The native funding transfer also debits Arc's ERC20 alias during the call.
        if (value != 0 && step.tokenOut == nativeAlias && nativeAlias != address(0)) beforeOut -= value / nativeScale;
        IRouteExecutionAdapter(adapter).execute{value: value}(input, step.tokenOut, amount, step.data, address(this));
        output = _balance(step.tokenOut) - beforeOut;
        if (output == 0) revert Slippage();
    }

    function _checkRecipient(address recipient) private view {
        if (recipient == address(0) || recipient == address(this) || registeredAdapter[recipient]) revert InvalidConfig();
    }

    function _balance(address token) private view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
    }

    function _pay(address token, address recipient, uint256 amount) private {
        if (amount == 0) return;
        if (token == address(0)) {
            (bool ok,) = recipient.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            uint256 beforeBalance = IERC20(token).balanceOf(address(this));
            IERC20(token).safeTransfer(recipient, amount);
            if (IERC20(token).balanceOf(address(this)) != beforeBalance - amount) revert UnsupportedToken();
        }
    }

    receive() external payable {}
}
