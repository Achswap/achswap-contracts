// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Address, AddressLib} from "@1inch/solidity-utils/contracts/libraries/AddressLib.sol";

import {IOrderMixin} from "./vendor/1inch/interfaces/IOrderMixin.sol";
import {ITakerInteraction} from "./vendor/1inch/interfaces/ITakerInteraction.sol";
import {TakerTraits} from "./vendor/1inch/libraries/TakerTraitsLib.sol";

/**
 * @title AchLimitFiller
 * @notice Stateless, zero-custody fallback keeper helper for AchSwap Limit Orders
 *         on Arc Mainnet (5042) and Base Mainnet (8453).
 *
 * Security invariants:
 * - Users NEVER approve `AchLimitFiller` or any keeper EOA — users only approve audited
 *   Limit Order Protocol v4 (`AchLimitOrderProtocol` on Arc, canonical 1inch LOP v4 on Base).
 * - Strict immutable 2-target swap allowlist: ONLY `ACH_ROUTE_EXECUTOR` and `KYBER_ROUTER`.
 *   No LI.FI, no arbitrary external call targets, and no mutable target slots.
 * - Supports both EOA makers (`fillOrder` -> `fillOrderArgs`) and EIP-1271 smart-wallet
 *   makers (`fillContractOrder` -> `fillContractOrderArgs`, e.g. Coinbase Smart Wallet,
 *   Safe, Circle Smart Wallets, AchSwap Agent Wallets).
 * - Flash-funded inside LOP v4 `takerInteraction`: verifies actual received `makerAsset`
 *   delta >= `makingAmount` (blocking FoT pre-existing dust drain), approves exact
 *   `makingAmount` to the allowlisted router, executes swap (reverts with 512B-capped
 *   reason before cleanup on failure), resets router approval to 0, verifies `takerAsset`
 *   delta >= `takingAmount`, and approves exact `takingAmount` to LOP v4 (reset to 0 post-fill).
 * - Enforces strict reserve preservation (`postMakerBal >= preMakerBal` and
 *   `postTakerBal >= preTakerBal`) and atomic gas-cover floor (`surplus >= minSurplus`),
 *   so pre-existing accidental dust can neither spoof profitability nor be drained.
 * - Safe-first `Ownable2Step` + containment `operator` governance (matching `AchSponsoredExecutorV5`):
 *   - Safe (`owner`) controls additive keeper allowlist (`addKeeper`), `unpause()`, `setOperator()`,
 *     and `rescueTokens`/`rescueEth`. `renounceOwnership()` is disabled.
 *   - Containment `operator` (and Safe) may immediately `pause()` or `removeKeeper()` in 1 tx
 *     without waiting for multisig quorum; `operator` can never add keepers, unpause, or rescue.
 * - Intentionally omits `receive()`/`fallback()`: keeper routes must always output ERC-20
 *   `WETH` (Base) or `0x3600` USDC (Arc), never raw native ETH.
 */
contract AchLimitFiller is Ownable2Step, ReentrancyGuardTransient, ITakerInteraction {
    using SafeERC20 for IERC20;
    using AddressLib for Address;

    uint256 private constant _MAKER_AMOUNT_FLAG = 1 << 255;
    uint256 private constant _SKIP_ORDER_PERMIT_FLAG = 1 << 253;
    uint256 private constant _ARGS_HAS_TARGET = 1 << 251;
    uint256 private constant _ARGS_EXTENSION_LENGTH_OFFSET = 224;
    uint256 private constant _ARGS_INTERACTION_LENGTH_OFFSET = 200;
    uint256 private constant _MAX_ARGS_LEN = 0xffffff;
    uint256 private constant _MAX_REVERT_BYTES = 512;

    IOrderMixin public immutable LIMIT_ORDER_PROTOCOL;
    address public immutable ACH_ROUTE_EXECUTOR;
    address public immutable KYBER_ROUTER;

    bool public paused;
    address public operator;
    mapping(address => bool) public isKeeper;

    bool private transient _inFill;
    bytes32 private transient _expectedOrderHash;
    address private transient _expectedSwapTarget;
    bytes32 private transient _expectedSwapCalldataHash;
    uint256 private transient _preMakerBal;

    event KeeperAdded(address indexed keeper);
    event KeeperRemoved(address indexed keeper);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event Paused(address indexed account);
    event Unpaused(address indexed account);
    event LimitOrderFilled(
        bytes32 indexed orderHash,
        address indexed swapTarget,
        uint256 makingAmount,
        uint256 takingAmount,
        uint256 surplus
    );
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event EthRescued(address indexed to, uint256 amount);

    error ZeroAddress();
    error SameAsset();
    error OnlyKeeper();
    error OnlyOwnerOrOperator();
    error ContractPaused();
    error OnlyLimitOrderProtocol();
    error OnlySelfTaker();
    error NotInFill();
    error CallbackNotExecuted();
    error TargetNotAllowed();
    error UnexpectedOrderHash();
    error UnexpectedSwapCalldata();
    error InvalidArgsLength();
    error FeeOnTransferUnsupported();
    error InsufficientSwapOutput();
    error InsufficientSurplus();
    error BalanceDecreased();
    error SwapCallFailed(bytes reason);
    error EthTransferFailed();
    error RenounceOwnershipDisabled();

    struct FillCoreParams {
        IOrderMixin.Order order;
        uint256 amount;
        bool isMakingAmount;
        bool skipMakerPermit;
        uint184 threshold;
        bytes extension;
        address swapTarget;
        bytes swapCalldata;
        uint256 minSurplus;
        address surplusRecipient;
    }

    struct FillParams {
        IOrderMixin.Order order;
        bytes32 r;
        bytes32 vs;
        uint256 amount;
        bool isMakingAmount;
        bool skipMakerPermit;
        uint184 threshold;
        bytes extension;
        address swapTarget;
        bytes swapCalldata;
        uint256 minSurplus;
        address surplusRecipient;
    }

    struct FillContractParams {
        IOrderMixin.Order order;
        bytes signature;
        uint256 amount;
        bool isMakingAmount;
        bool skipMakerPermit;
        uint184 threshold;
        bytes extension;
        address swapTarget;
        bytes swapCalldata;
        uint256 minSurplus;
        address surplusRecipient;
    }

    modifier onlyKeeper() {
        if (paused) revert ContractPaused();
        if (!isKeeper[msg.sender]) revert OnlyKeeper();
        _;
    }

    modifier onlyOwnerOrOperator() {
        if (msg.sender != owner() && (operator == address(0) || msg.sender != operator)) {
            revert OnlyOwnerOrOperator();
        }
        _;
    }

    constructor(
        address limitOrderProtocol_,
        address achRouteExecutor_,
        address kyberRouter_,
        address[] memory initialKeepers_,
        address initialOperator_,
        address initialOwner_
    ) Ownable(initialOwner_) {
        if (
            limitOrderProtocol_ == address(0)
                || achRouteExecutor_ == address(0)
                || kyberRouter_ == address(0)
        ) revert ZeroAddress();

        LIMIT_ORDER_PROTOCOL = IOrderMixin(limitOrderProtocol_);
        ACH_ROUTE_EXECUTOR = achRouteExecutor_;
        KYBER_ROUTER = kyberRouter_;
        operator = initialOperator_;
        emit OperatorUpdated(address(0), initialOperator_);

        for (uint256 i = 0; i < initialKeepers_.length; i++) {
            address k = initialKeepers_[i];
            if (k == address(0)) revert ZeroAddress();
            if (!isKeeper[k]) {
                isKeeper[k] = true;
                emit KeeperAdded(k);
            }
        }
    }

    // ── Governance (Safe additive + Operator containment) ────────────────────

    /// @notice Allowlist a fallback keeper EOA (Safe owner only).
    function addKeeper(address keeper_) external onlyOwner {
        if (keeper_ == address(0)) revert ZeroAddress();
        if (!isKeeper[keeper_]) {
            isKeeper[keeper_] = true;
            emit KeeperAdded(keeper_);
        }
    }

    /// @notice Immediately revoke a compromised or retired keeper (Safe owner or containment operator).
    function removeKeeper(address keeper_) external onlyOwnerOrOperator {
        if (isKeeper[keeper_]) {
            isKeeper[keeper_] = false;
            emit KeeperRemoved(keeper_);
        }
    }

    /// @notice Update or clear containment operator (Safe owner only).
    function setOperator(address newOperator) external onlyOwner {
        address prev = operator;
        operator = newOperator;
        emit OperatorUpdated(prev, newOperator);
    }

    /// @notice Emergency pause of all filler executions (Safe owner or containment operator).
    function pause() external onlyOwnerOrOperator {
        paused = true;
        emit Paused(msg.sender);
    }

    /// @notice Resume filler executions after pause (Safe owner only).
    function unpause() external onlyOwner {
        paused = false;
        emit Unpaused(msg.sender);
    }

    // ── Execution (EOA & EIP-1271 Contract Makers) ───────────────────────────

    /// @notice Execute an atomic flash-funded fill for an EOA-signed limit order.
    function fillOrder(FillParams calldata params)
        external
        onlyKeeper
        nonReentrant
        returns (uint256 makingAmount, uint256 takingAmount, bytes32 orderHash, uint256 surplus)
    {
        return _executeFill(
            FillCoreParams({
                order: params.order,
                amount: params.amount,
                isMakingAmount: params.isMakingAmount,
                skipMakerPermit: params.skipMakerPermit,
                threshold: params.threshold,
                extension: params.extension,
                swapTarget: params.swapTarget,
                swapCalldata: params.swapCalldata,
                minSurplus: params.minSurplus,
                surplusRecipient: params.surplusRecipient
            }),
            false,
            params.r,
            params.vs,
            ""
        );
    }

    /// @notice Execute an atomic flash-funded fill for an EIP-1271 smart-wallet limit order.
    function fillContractOrder(FillContractParams calldata params)
        external
        onlyKeeper
        nonReentrant
        returns (uint256 makingAmount, uint256 takingAmount, bytes32 orderHash, uint256 surplus)
    {
        return _executeFill(
            FillCoreParams({
                order: params.order,
                amount: params.amount,
                isMakingAmount: params.isMakingAmount,
                skipMakerPermit: params.skipMakerPermit,
                threshold: params.threshold,
                extension: params.extension,
                swapTarget: params.swapTarget,
                swapCalldata: params.swapCalldata,
                minSurplus: params.minSurplus,
                surplusRecipient: params.surplusRecipient
            }),
            true,
            bytes32(0),
            bytes32(0),
            params.signature
        );
    }

    function _executeFill(
        FillCoreParams memory params,
        bool isContractOrder,
        bytes32 r,
        bytes32 vs,
        bytes memory contractSignature
    )
        private
        returns (uint256 makingAmount, uint256 takingAmount, bytes32 orderHash, uint256 surplus)
    {
        if (params.surplusRecipient == address(0)) revert ZeroAddress();
        if (params.swapTarget != ACH_ROUTE_EXECUTOR && params.swapTarget != KYBER_ROUTER) {
            revert TargetNotAllowed();
        }

        address makerAssetAddr = params.order.makerAsset.get();
        address takerAssetAddr = params.order.takerAsset.get();
        if (makerAssetAddr == takerAssetAddr) revert SameAsset();

        // Interaction payload: [20-byte callback target = address(this)][20-byte swapTarget][swapCalldata]
        bytes memory interaction = abi.encodePacked(address(this), params.swapTarget, params.swapCalldata);
        if (params.extension.length > _MAX_ARGS_LEN || interaction.length > _MAX_ARGS_LEN) {
            revert InvalidArgsLength();
        }

        uint256 rawTraits = uint256(params.threshold)
            | _ARGS_HAS_TARGET
            | (params.isMakingAmount ? _MAKER_AMOUNT_FLAG : 0)
            | (params.skipMakerPermit ? _SKIP_ORDER_PERMIT_FLAG : 0)
            | (params.extension.length << _ARGS_EXTENSION_LENGTH_OFFSET)
            | (interaction.length << _ARGS_INTERACTION_LENGTH_OFFSET);

        bytes memory args = abi.encodePacked(address(this), params.extension, interaction);

        IERC20 makerToken = IERC20(makerAssetAddr);
        IERC20 takerToken = IERC20(takerAssetAddr);
        uint256 preMakerBal = makerToken.balanceOf(address(this));
        uint256 preTakerBal = takerToken.balanceOf(address(this));

        bytes32 expectedHash = LIMIT_ORDER_PROTOCOL.hashOrder(params.order);
        _inFill = true;
        _expectedOrderHash = expectedHash;
        _expectedSwapTarget = params.swapTarget;
        _expectedSwapCalldataHash = keccak256(params.swapCalldata);
        _preMakerBal = preMakerBal;

        if (isContractOrder) {
            (makingAmount, takingAmount, orderHash) = LIMIT_ORDER_PROTOCOL.fillContractOrderArgs(
                params.order,
                contractSignature,
                params.amount,
                TakerTraits.wrap(rawTraits),
                args
            );
        } else {
            (makingAmount, takingAmount, orderHash) = LIMIT_ORDER_PROTOCOL.fillOrderArgs(
                params.order,
                r,
                vs,
                params.amount,
                TakerTraits.wrap(rawTraits),
                args
            );
        }

        // Callback must have consumed `_inFill`; always clear transient slots & residual LOP approval.
        bool callbackMissed = _inFill;
        _inFill = false;
        _expectedOrderHash = bytes32(0);
        _expectedSwapTarget = address(0);
        _expectedSwapCalldataHash = bytes32(0);
        _preMakerBal = 0;
        if (callbackMissed) revert CallbackNotExecuted();

        takerToken.forceApprove(address(LIMIT_ORDER_PROTOCOL), 0);

        // Strict reserve preservation: pre-existing accidental dust can NEVER be drained or spoof surplus.
        uint256 postTakerBal = takerToken.balanceOf(address(this));
        if (postTakerBal < preTakerBal) revert BalanceDecreased();
        surplus = postTakerBal - preTakerBal;
        if (surplus < params.minSurplus) revert InsufficientSurplus();
        if (surplus > 0) {
            takerToken.safeTransfer(params.surplusRecipient, surplus);
        }

        uint256 postMakerBal = makerToken.balanceOf(address(this));
        if (postMakerBal < preMakerBal) revert BalanceDecreased();
        if (postMakerBal > preMakerBal) {
            makerToken.safeTransfer(params.surplusRecipient, postMakerBal - preMakerBal);
        }

        emit LimitOrderFilled(orderHash, params.swapTarget, makingAmount, takingAmount, surplus);
    }

    /// @inheritdoc ITakerInteraction
    function takerInteraction(
        IOrderMixin.Order calldata order,
        bytes calldata /* extension */,
        bytes32 orderHash,
        address taker,
        uint256 makingAmount,
        uint256 takingAmount,
        uint256 /* remainingMakingAmount */,
        bytes calldata extraData
    ) external override {
        if (msg.sender != address(LIMIT_ORDER_PROTOCOL)) revert OnlyLimitOrderProtocol();
        if (taker != address(this)) revert OnlySelfTaker();
        if (!_inFill) revert NotInFill();
        if (orderHash != _expectedOrderHash) revert UnexpectedOrderHash();

        // Consume single-use transient authorization immediately before external router call.
        _inFill = false;

        if (extraData.length < 20) revert TargetNotAllowed();
        address swapTarget = address(bytes20(extraData[:20]));
        bytes calldata swapCalldata = extraData[20:];

        if (
            swapTarget != _expectedSwapTarget
                || (swapTarget != ACH_ROUTE_EXECUTOR && swapTarget != KYBER_ROUTER)
        ) revert TargetNotAllowed();
        if (keccak256(swapCalldata) != _expectedSwapCalldataHash) revert UnexpectedSwapCalldata();

        IERC20 makerToken = IERC20(order.makerAsset.get());
        IERC20 takerToken = IERC20(order.takerAsset.get());

        // Verify full `makingAmount` actually arrived (prevents FoT tokens from draining pre-existing dust).
        uint256 makerBalNow = makerToken.balanceOf(address(this));
        uint256 preMakerBal = _preMakerBal;
        if (makerBalNow < preMakerBal || makerBalNow - preMakerBal < makingAmount) {
            revert FeeOnTransferUnsupported();
        }

        uint256 outBefore = takerToken.balanceOf(address(this));
        makerToken.forceApprove(swapTarget, makingAmount);

        (bool ok, bytes memory ret) = _boundedCall(swapTarget, swapCalldata);
        if (!ok) revert SwapCallFailed(ret);
        makerToken.forceApprove(swapTarget, 0);

        uint256 outAfter = takerToken.balanceOf(address(this));
        uint256 received = outAfter > outBefore ? outAfter - outBefore : 0;
        if (received < takingAmount) revert InsufficientSwapOutput();

        takerToken.forceApprove(address(LIMIT_ORDER_PROTOCOL), takingAmount);
    }

    /// @notice Recover ERC-20 tokens accidentally sent directly to this contract (Safe owner only).
    function rescueTokens(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit TokensRescued(address(token), to, amount);
    }

    /// @notice Recover forced native currency (Safe owner only; contract intentionally has no `receive()`).
    function rescueEth(address payable to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
        emit EthRescued(to, amount);
    }

    /// @notice Disabled to prevent accidental loss of keeper / rescue governance.
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }

    /// @dev Calls `target` with `data` while capping copied returndata to `_MAX_REVERT_BYTES`
    ///      to neutralize return-data memory-bomb griefing.
    function _boundedCall(address target, bytes calldata data)
        private
        returns (bool ok, bytes memory ret)
    {
        uint256 maxBytes = _MAX_REVERT_BYTES;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, data.offset, data.length)
            ok := call(gas(), target, 0, ptr, data.length, 0, 0)
            if iszero(ok) {
                let sz := returndatasize()
                if gt(sz, maxBytes) { sz := maxBytes }
                ret := mload(0x40)
                mstore(ret, sz)
                returndatacopy(add(ret, 0x20), 0, sz)
                mstore(0x40, add(add(ret, 0x20), and(add(sz, 0x1f), not(0x1f))))
            }
        }
    }
}
