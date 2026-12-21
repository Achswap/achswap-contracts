// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AmountGetterBase} from "./vendor/1inch/extensions/AmountGetterBase.sol";
import {FeeTaker} from "./vendor/1inch/extensions/FeeTaker.sol";
import {IOrderMixin} from "./vendor/1inch/interfaces/IOrderMixin.sol";

/**
 * @title AchFeeTakerV2
 * @notice Governed, capped, permissionless-capable AchSwap fee-taking extension inheriting
 *         verbatim audited 1inch `FeeTaker` (v4.3.5).
 *
 * Fee & Governance Invariants:
 * - Hard immutable ceiling: `MAX_FEE_1E5 = 500` (`0.50%` = `50 bps` on `_BASE_1E5 = 100_000`).
 *   Can be configured anywhere in `[0, 500]` (`0%` to `0.50%`), initialized at `10` (`0.01%` = `1 bp`).
 * - Two-role governance (`owner` = Treasury Safe via `Ownable2Step`, `feeProposer` = deployer EOA):
 *   1. Lowering the fee (`newFee1e5 < protocolFee1e5`, down to `0`):
 *      Callable by `feeProposer` (deployer) OR `owner` (Safe). Effective IMMEDIATELY and cancels
 *      any pending fee increase request.
 *   2. Increasing the fee (`newFee1e5 > protocolFee1e5`, capped at `<= 500` / `0.50%`):
 *      - Step 1 (`requestFeeChange`): `feeProposer` (deployer) or `owner` (Safe) submits a fee
 *        increase request. Modifying an open request resets any prior approval and cooldown.
 *      - Step 2 (`approveFeeIncrease`): STRICTLY `owner` (Safe multisig) approves the exact
 *        `expectedNewFee1e5` to unlock and start the mandatory `48 hours` public cooldown.
 *      - Step 3 (`releaseFeeIncrease`): After `block.timestamp >= unlockAt` (48h elapsed),
 *        `owner` or `feeProposer` releases and activates the new fee.
 *      - Step 4 (`cancelFeeIncrease`): `owner` or `feeProposer` can cancel at any time before release.
 * - Consistent on-chain math: `_getMakingAmount`, `_getTakingAmount`, and `_getFeeAmounts` all
 *   evaluate the live governed `protocolFee1e5` identically, guaranteeing `makerReceives >= signed
 *   net order.takingAmount` across every fee in `[0, 500]`, full or partial fills, and zero resting balance.
 * - Safe-only `Ownable2Step` ownership + `setFeeProposer` + `rescueFunds`; `renounceOwnership()` disabled.
 */
contract AchFeeTakerV2 is FeeTaker, Ownable2Step {
    using Math for uint256;

    /// @notice Hard immutable fee ceiling: 500 / 100,000 = 0.50% (50 bps).
    uint16 public constant MAX_FEE_1E5 = 500;
    /// @notice Convenience ceiling in basis points (50 bps = 0.50%).
    uint16 public constant MAX_FEE_BPS = 50;
    /// @notice Mandatory public cooldown after Safe owner approves a fee increase unlock.
    uint256 public constant FEE_INCREASE_DELAY = 48 hours;

    struct PendingFeeIncrease {
        uint16 proposedFee1e5;
        uint48 requestedAt;
        uint48 approvedAt;
        uint48 unlockAt;
        bool active;
    }

    error ZeroLimitOrderProtocol();
    error ZeroProposer();
    error InvalidProposer();
    error Unauthorized();
    error FeeTooHigh();
    error FeeUnchanged();
    error FeeNotLower();
    error NoPendingFeeIncrease();
    error FeeIncreaseAlreadyApproved();
    error FeeIncreaseNotApproved();
    error ProposedFeeMismatch();
    error TimelockNotElapsed();
    error RenounceOwnershipDisabled();

    event FeeProposerUpdated(address indexed previousProposer, address indexed newProposer);
    event ProtocolFeeUpdated(uint16 previousFee1e5, uint16 newFee1e5, uint64 version);
    event FeeIncreaseRequested(address indexed requester, uint16 currentFee1e5, uint16 proposedFee1e5);
    event FeeIncreaseApproved(uint16 proposedFee1e5, uint48 approvedAt, uint48 unlockAt);
    event FeeIncreaseReleased(uint16 newFee1e5, uint64 version);
    event FeeIncreaseCancelled(address indexed canceller, uint16 cancelledFee1e5);

    IERC20 private immutable _ACH_ACCESS_TOKEN;

    /// @notice Active protocol fee in 1e5 units (10 = 0.01% = 1 bp, 500 = 0.50% = 50 bps, 0 = 0%).
    uint16 public protocolFee1e5;
    /// @notice Monotonic config version incremented on every live fee change.
    uint64 public feeConfigVersion;
    /// @notice Deployer/operator account authorized to lower fees immediately and submit fee increase requests.
    address public feeProposer;
    /// @notice Pending fee increase state (requires Safe owner approval + 48h cooldown + explicit release).
    PendingFeeIncrease public pendingFeeIncrease;

    modifier onlyOwnerOrProposer() {
        if (msg.sender != owner() && msg.sender != feeProposer) revert Unauthorized();
        _;
    }

    constructor(
        address limitOrderProtocol_,
        IERC20 accessToken_,
        address weth_,
        address initialOwner_,
        address initialProposer_,
        uint16 initialFee1e5_
    ) FeeTaker(limitOrderProtocol_, accessToken_, weth_, initialOwner_) {
        if (limitOrderProtocol_ == address(0)) revert ZeroLimitOrderProtocol();
        if (initialProposer_ == address(0)) revert ZeroProposer();
        if (initialProposer_ == address(this)) revert InvalidProposer();
        if (initialFee1e5_ > MAX_FEE_1E5) revert FeeTooHigh();

        _ACH_ACCESS_TOKEN = accessToken_;
        feeProposer = initialProposer_;
        protocolFee1e5 = initialFee1e5_;
        feeConfigVersion = 1;

        emit FeeProposerUpdated(address(0), initialProposer_);
        emit ProtocolFeeUpdated(0, initialFee1e5_, 1);
    }

    // ── Fee Views ────────────────────────────────────────────────────────────────

    /// @notice Active protocol fee expressed in whole basis points (`protocolFee1e5 / 10`).
    function protocolFeeBps() external view returns (uint16) {
        return protocolFee1e5 / 10;
    }

    /// @notice Single-call view returning live fee, cap, proposer, and pending timelock state.
    function feeConfig()
        external
        view
        returns (
            uint16 fee1e5,
            uint16 maxFee1e5,
            uint64 version,
            address proposer,
            uint16 pendingProposedFee1e5,
            uint48 requestedAt,
            uint48 approvedAt,
            uint48 unlockAt,
            bool pendingActive
        )
    {
        PendingFeeIncrease memory p = pendingFeeIncrease;
        return (
            protocolFee1e5,
            MAX_FEE_1E5,
            feeConfigVersion,
            feeProposer,
            p.proposedFee1e5,
            p.requestedAt,
            p.approvedAt,
            p.unlockAt,
            p.active
        );
    }

    // ── Governed Fee Controls ────────────────────────────────────────────────────

    /**
     * @notice Request a protocol fee change within `[0, MAX_FEE_1E5]` (`0%` to `0.50%`).
     * - If `newFee1e5 < protocolFee1e5`: takes effect IMMEDIATELY and cancels any pending increase.
     * - If `newFee1e5 > protocolFee1e5`: opens a pending increase request that requires Safe `owner()`
     *   to call `approveFeeIncrease(newFee1e5)` (unlocking the 48h cooldown) followed by
     *   `releaseFeeIncrease()` once 48 hours have elapsed.
     */
    function requestFeeChange(uint16 newFee1e5) external onlyOwnerOrProposer {
        if (newFee1e5 > MAX_FEE_1E5) revert FeeTooHigh();
        uint16 current = protocolFee1e5;
        if (newFee1e5 == current) revert FeeUnchanged();

        if (newFee1e5 < current) {
            _cancelPendingIfActive();
            _applyFee(newFee1e5);
            return;
        }

        // Higher fee: always reset any prior pending request (and its approval/cooldown).
        _cancelPendingIfActive();
        pendingFeeIncrease = PendingFeeIncrease({
            proposedFee1e5: newFee1e5,
            requestedAt: uint48(block.timestamp),
            approvedAt: 0,
            unlockAt: 0,
            active: true
        });
        emit FeeIncreaseRequested(msg.sender, current, newFee1e5);
    }

    /**
     * @notice Explicit helper to lower the protocol fee immediately (down to `0`).
     */
    function decreaseFee(uint16 newFee1e5) external onlyOwnerOrProposer {
        if (newFee1e5 >= protocolFee1e5) revert FeeNotLower();
        _cancelPendingIfActive();
        _applyFee(newFee1e5);
    }

    /**
     * @notice Strictly `owner()` (Treasury Safe) approves the pending fee increase unlock and
     *         starts the 48-hour public cooldown timer. Passing `expectedNewFee1e5` prevents
     *         any race where the pending request changes before Safe execution.
     */
    function approveFeeIncrease(uint16 expectedNewFee1e5) external onlyOwner {
        PendingFeeIncrease storage p = pendingFeeIncrease;
        if (!p.active) revert NoPendingFeeIncrease();
        if (p.approvedAt != 0) revert FeeIncreaseAlreadyApproved();
        if (p.proposedFee1e5 != expectedNewFee1e5) revert ProposedFeeMismatch();
        if (expectedNewFee1e5 <= protocolFee1e5) revert FeeUnchanged();
        if (expectedNewFee1e5 > MAX_FEE_1E5) revert FeeTooHigh();

        uint48 nowTs = uint48(block.timestamp);
        uint48 unlockTs = uint48(block.timestamp + FEE_INCREASE_DELAY);
        p.approvedAt = nowTs;
        p.unlockAt = unlockTs;

        emit FeeIncreaseApproved(expectedNewFee1e5, nowTs, unlockTs);
    }

    /**
     * @notice Releases and activates a Safe-approved fee increase once the 48-hour cooldown has elapsed.
     */
    function releaseFeeIncrease() external onlyOwnerOrProposer {
        PendingFeeIncrease memory p = pendingFeeIncrease;
        if (!p.active) revert NoPendingFeeIncrease();
        if (p.approvedAt == 0 || p.unlockAt == 0) revert FeeIncreaseNotApproved();
        if (block.timestamp < p.unlockAt) revert TimelockNotElapsed();
        if (p.proposedFee1e5 > MAX_FEE_1E5) revert FeeTooHigh();

        delete pendingFeeIncrease;
        uint64 nextVersion = _applyFee(p.proposedFee1e5);
        emit FeeIncreaseReleased(p.proposedFee1e5, nextVersion);
    }

    /**
     * @notice Cancels an open (unapproved or cooling-down) fee increase request.
     */
    function cancelFeeIncrease() external onlyOwnerOrProposer {
        if (!pendingFeeIncrease.active) revert NoPendingFeeIncrease();
        _cancelPendingIfActive();
    }

    /**
     * @notice Allows Safe `owner()` to rotate the deployer/proposer address if ever needed.
     */
    function setFeeProposer(address newProposer) external onlyOwner {
        if (newProposer == address(0)) revert ZeroProposer();
        if (newProposer == address(this)) revert InvalidProposer();
        address prev = feeProposer;
        feeProposer = newProposer;
        emit FeeProposerUpdated(prev, newProposer);
    }

    // ── AmountGetter & PostInteraction Overrides (Live Governed Fee) ─────────────

    function _getMakingAmount(
        IOrderMixin.Order calldata order,
        bytes calldata extension,
        bytes32 orderHash,
        address taker,
        uint256 takingAmount,
        uint256 remainingMakingAmount,
        bytes calldata extraData
    ) internal view override returns (uint256) {
        (uint256 integratorFee,, uint256 resolverFee, bytes calldata tail) =
            _resolveEffectiveFees(extraData, taker, orderHash, _isWhitelistedGetterImpl, false);
        uint256 baseMaking = AmountGetterBase._getMakingAmount(
            order, extension, orderHash, taker, takingAmount, remainingMakingAmount, tail
        );
        uint256 totalFee = integratorFee + resolverFee;
        if (totalFee == 0) return baseMaking;
        return baseMaking.mulDiv(_BASE_1E5, _BASE_1E5 + totalFee);
    }

    function _getTakingAmount(
        IOrderMixin.Order calldata order,
        bytes calldata extension,
        bytes32 orderHash,
        address taker,
        uint256 makingAmount,
        uint256 remainingMakingAmount,
        bytes calldata extraData
    ) internal view override returns (uint256) {
        (uint256 integratorFee,, uint256 resolverFee, bytes calldata tail) =
            _resolveEffectiveFees(extraData, taker, orderHash, _isWhitelistedGetterImpl, false);
        uint256 baseTaking = AmountGetterBase._getTakingAmount(
            order, extension, orderHash, taker, makingAmount, remainingMakingAmount, tail
        );
        uint256 totalFee = integratorFee + resolverFee;
        if (totalFee == 0) return baseTaking;
        return baseTaking.mulDiv(_BASE_1E5 + totalFee, _BASE_1E5, Math.Rounding.Ceil);
    }

    function _getFeeAmounts(
        IOrderMixin.Order calldata /* order */,
        bytes32 orderHash,
        address taker,
        uint256 takingAmount,
        uint256 /* makingAmount */,
        bytes calldata extraData
    )
        internal
        view
        override
        returns (uint256 integratorFeeAmount, uint256 protocolFeeAmount, bytes calldata tail)
    {
        (uint256 integratorFee, uint256 integratorShare, uint256 resolverFee, bytes calldata parsedTail) =
            _resolveEffectiveFees(extraData, taker, orderHash, _isWhitelistedPostInteractionImpl, true);
        tail = parsedTail;

        uint256 totalFee = integratorFee + resolverFee;
        if (totalFee == 0) {
            return (0, 0, tail);
        }

        uint256 denominator = _BASE_1E5 + totalFee;
        uint256 integratorFeeTotal = takingAmount.mulDiv(integratorFee, denominator);
        integratorFeeAmount = integratorFeeTotal.mulDiv(integratorShare, _BASE_1E2);
        protocolFeeAmount =
            takingAmount.mulDiv(resolverFee, denominator) + integratorFeeTotal - integratorFeeAmount;
    }

    function _resolveEffectiveFees(
        bytes calldata extraData,
        address taker,
        bytes32 orderHash,
        function(bytes calldata, address, bytes32) internal view returns (bool, bytes calldata) isWhitelistedFn,
        bool enforceWhitelist
    )
        internal
        view
        returns (
            uint256 effectiveIntegratorFee,
            uint256 integratorShare,
            uint256 effectiveResolverFee,
            bytes calldata tail
        )
    {
        (
            bool isWhitelisted,
            , // Live governed `protocolFee1e5` is authoritative (capped at MAX_FEE_1E5 = 0.50%).
            uint256 parsedShare,
            uint256 parsedResolverFee,
            bytes calldata parsedTail
        ) = _parseFeeData(extraData, taker, orderHash, isWhitelistedFn);

        tail = parsedTail;
        integratorShare = parsedShare;
        effectiveIntegratorFee = protocolFee1e5;

        // `extraData[6]` is the 1-byte whitelist count already validated by `_parseFeeData`.
        bool openOrder = uint8(extraData[6]) == 0;
        if (openOrder) {
            effectiveResolverFee = 0;
        } else {
            if (enforceWhitelist && !isWhitelisted) {
                if (address(_ACH_ACCESS_TOKEN) == address(0) || _ACH_ACCESS_TOKEN.balanceOf(taker) == 0) {
                    revert OnlyWhitelistOrAccessToken();
                }
            }
            effectiveResolverFee = parsedResolverFee;
            if (effectiveIntegratorFee + effectiveResolverFee > MAX_FEE_1E5) {
                revert FeeTooHigh();
            }
        }
    }

    function _applyFee(uint16 newFee1e5) internal returns (uint64 nextVersion) {
        uint16 prev = protocolFee1e5;
        protocolFee1e5 = newFee1e5;
        nextVersion = feeConfigVersion + 1;
        feeConfigVersion = nextVersion;
        emit ProtocolFeeUpdated(prev, newFee1e5, nextVersion);
    }

    function _cancelPendingIfActive() internal {
        if (!pendingFeeIncrease.active) return;
        uint16 cancelled = pendingFeeIncrease.proposedFee1e5;
        delete pendingFeeIncrease;
        emit FeeIncreaseCancelled(msg.sender, cancelled);
    }

    // ── Safe-First Ownership ─────────────────────────────────────────────────────

    function transferOwnership(address newOwner) public override(Ownable, Ownable2Step) onlyOwner {
        Ownable2Step.transferOwnership(newOwner);
    }

    function _transferOwnership(address newOwner) internal override(Ownable, Ownable2Step) {
        Ownable2Step._transferOwnership(newOwner);
    }

    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }
}
