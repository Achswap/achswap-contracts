// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

/**
 * @title AchFeeController
 * @notice Shared, bounded fee authority for the AchSwap quote and execution layers.
 *
 * Security properties:
 * - The initial protocol fee is 30 bps (0.30%).
 * - The fee can never exceed 100 bps (1%) or fall below 1 bps (0.01%).
 * - Fee increases require a two-day public delay.
 * - Fee decreases are immediate.
 * - Admin and fee-recipient transfers are both two-step operations.
 * - Ownership cannot be renounced accidentally.
 *
 * ── Holder discounts ─────────────────────────────────────────────────────────
 *
 * A tier says "hold at least `minBalance` of `asset` and your fee is reduced by
 * `discountBps` of itself". The discount is proportional, not a second hard-coded
 * fee: at a 30 bps base, 5000 (50%) yields 15 bps and 6666 yields 10 bps, and both
 * keep tracking the base fee if it ever moves. The arithmetic truncates, so check the
 * resulting figure when configuring a tier rather than assuming it rounds upward. A tier that would push the fee under
 * MIN_FEE_BPS is clamped there rather than rejected, so the floor holds no matter
 * what combination of base fee and discount is configured.
 *
 * Only the single best matching tier applies. Discounts do not stack, because
 * stacking makes the effective fee depend on which assets a user happens to hold
 * together — which is neither predictable for the user nor bounded for the protocol.
 *
 * Cost matters here: `feeBpsFor` runs inside every swap. With no tiers configured it
 * is one SLOAD and no external calls, so a deployment that does not use discounts
 * pays nothing for the feature. Each active tier adds one staticcall, which is why
 * MAX_TIERS is small and deliberately so.
 */
/// @dev ERC20 and ERC721 share this shape.
interface IHolderBalance {
    function balanceOf(address account) external view returns (uint256);
}

/// @dev ERC1155 and most SBT implementations. Split from IHolderBalance because an
///      overloaded balanceOf cannot be addressed by abi.encodeCall.
interface IHolderBalanceById {
    function balanceOf(address account, uint256 id) external view returns (uint256);
}

contract AchFeeController {
    /// @notice Fee charged to a user with no qualifying discount, in basis points.
    uint16 public constant INITIAL_FEE_BPS = 30;
    /// @notice 1%. No fee, discounted or not, can exceed this.
    uint16 public constant MAX_FEE_BPS = 100;
    /// @notice 0.01%. No fee, discounted or not, can fall below this.
    uint16 public constant MIN_FEE_BPS = 1;
    uint48 public constant FEE_INCREASE_DELAY = 2 days;

    /// @notice Upper bound on discount tiers. Each one costs a staticcall per swap.
    uint8 public constant MAX_TIERS = 8;

    /// @notice Gas ceiling for one tier balance lookup. Bounds what a misbehaving or
    ///         later-upgraded discount asset can cost a swap: at most MAX_TIERS times
    ///         this, instead of every swap's remaining gas. See `_holds`.
    uint256 public constant BALANCE_GAS = 50_000;

    /// @dev Asset interface a tier checks.
    uint8 public constant KIND_BALANCE = 0; // ERC20 or ERC721: balanceOf(account)
    uint8 public constant KIND_ID_BALANCE = 1; // ERC1155/SBT: balanceOf(account, id)

    struct DiscountTier {
        /// @notice Token, NFT or SBT a user must hold.
        address asset;
        /// @notice KIND_BALANCE or KIND_ID_BALANCE.
        uint8 kind;
        /// @notice Whether this tier is consulted at all.
        bool active;
        /// @notice Proportion of the fee waived, in bps (5000 = half off, 10000 = all).
        uint16 discountBps;
        /// @notice Token id, for KIND_ID_BALANCE only.
        uint256 tokenId;
        /// @notice Minimum holding that qualifies. Must be non-zero.
        uint256 minBalance;
    }

    address public owner;
    address public pendingOwner;
    address public feeRecipient;
    address public pendingFeeRecipient;

    uint16 public feeBps;
    uint16 public pendingFeeBps;
    uint48 public pendingFeeValidAt;

    DiscountTier[] public discountTiers;

    event FeeIncreaseScheduled(uint16 indexed currentFeeBps, uint16 indexed pendingFeeBps, uint48 validAt);
    event FeeIncreaseCancelled(uint16 indexed cancelledFeeBps);
    event FeeUpdated(uint16 indexed previousFeeBps, uint16 indexed newFeeBps);
    event FeeRecipientTransferStarted(address indexed previousRecipient, address indexed pendingRecipient);
    event FeeRecipientTransferred(address indexed previousRecipient, address indexed newRecipient);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event DiscountTierAdded(uint256 indexed index, address indexed asset, uint16 discountBps, uint256 minBalance);
    event DiscountTierUpdated(uint256 indexed index, uint16 discountBps, uint256 minBalance, bool active);
    event DiscountTierRemoved(uint256 indexed index, address indexed asset);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor(address initialFeeRecipient) {
        require(initialFeeRecipient != address(0), "zero recipient");
        owner = msg.sender;
        feeRecipient = initialFeeRecipient;
        feeBps = INITIAL_FEE_BPS;
    }

    /* ── Base fee ──────────────────────────────────────────────────── */

    function scheduleFeeIncrease(uint16 newFeeBps) external onlyOwner {
        require(newFeeBps > feeBps, "not increase");
        require(newFeeBps <= MAX_FEE_BPS, "fee too high");

        pendingFeeBps = newFeeBps;
        pendingFeeValidAt = uint48(block.timestamp + FEE_INCREASE_DELAY);
        emit FeeIncreaseScheduled(feeBps, newFeeBps, pendingFeeValidAt);
    }

    function executeFeeIncrease() external {
        uint16 nextFee = pendingFeeBps;
        uint48 validAt = pendingFeeValidAt;
        require(nextFee > feeBps && validAt != 0, "no increase");
        require(block.timestamp >= validAt, "fee timelocked");

        uint16 previousFee = feeBps;
        feeBps = nextFee;
        pendingFeeBps = 0;
        pendingFeeValidAt = 0;
        emit FeeUpdated(previousFee, nextFee);
    }

    function cancelFeeIncrease() external onlyOwner {
        uint16 cancelledFee = pendingFeeBps;
        require(cancelledFee != 0, "no increase");
        pendingFeeBps = 0;
        pendingFeeValidAt = 0;
        emit FeeIncreaseCancelled(cancelledFee);
    }

    function decreaseFee(uint16 newFeeBps) external onlyOwner {
        require(newFeeBps < feeBps, "not decrease");
        // The floor is enforced on the base fee as well as on the discounted result,
        // so no configuration can produce a zero-fee swap by accident.
        require(newFeeBps >= MIN_FEE_BPS, "fee too low");

        uint16 previousFee = feeBps;
        feeBps = newFeeBps;
        pendingFeeBps = 0;
        pendingFeeValidAt = 0;
        emit FeeUpdated(previousFee, newFeeBps);
    }

    /* ── Holder discounts ──────────────────────────────────────────── */

    /**
     * @notice Register an asset whose holders pay a reduced fee.
     * @param asset Token, NFT or SBT contract.
     * @param kind KIND_BALANCE for ERC20/ERC721, KIND_ID_BALANCE for ERC1155.
     * @param tokenId Token id for KIND_ID_BALANCE; ignored otherwise.
     * @param minBalance Smallest qualifying holding. Non-zero so "holds nothing"
     *        can never qualify.
     * @param discountBps Proportion of the fee waived, in bps of the fee itself.
     */
    function addDiscountTier(
        address asset,
        uint8 kind,
        uint256 tokenId,
        uint256 minBalance,
        uint16 discountBps
    ) external onlyOwner returns (uint256 index) {
        require(asset != address(0) && asset.code.length > 0, "asset");
        require(kind <= KIND_ID_BALANCE, "kind");
        require(minBalance > 0, "min balance");
        require(discountBps > 0 && discountBps <= 10000, "discount");
        require(discountTiers.length < MAX_TIERS, "too many tiers");

        index = discountTiers.length;
        discountTiers.push(DiscountTier({
            asset: asset,
            kind: kind,
            active: true,
            discountBps: discountBps,
            tokenId: tokenId,
            minBalance: minBalance
        }));
        emit DiscountTierAdded(index, asset, discountBps, minBalance);
    }

    /// @notice Retune or switch off a tier without changing which asset it tracks.
    function setDiscountTier(
        uint256 index,
        uint256 minBalance,
        uint16 discountBps,
        bool active
    ) external onlyOwner {
        require(index < discountTiers.length, "index");
        require(minBalance > 0, "min balance");
        require(discountBps > 0 && discountBps <= 10000, "discount");

        DiscountTier storage tier = discountTiers[index];
        tier.minBalance = minBalance;
        tier.discountBps = discountBps;
        tier.active = active;
        emit DiscountTierUpdated(index, discountBps, minBalance, active);
    }

    /**
     * @notice Remove a tier.
     *
     * Swap-and-pop, so indexes are not stable across removals — read
     * `discountTierCount` and the tiers themselves rather than caching an index.
     * Keeping the array dense is what keeps `feeBpsFor` cheap.
     */
    function removeDiscountTier(uint256 index) external onlyOwner {
        uint256 length = discountTiers.length;
        require(index < length, "index");

        address asset = discountTiers[index].asset;
        if (index != length - 1) discountTiers[index] = discountTiers[length - 1];
        discountTiers.pop();
        emit DiscountTierRemoved(index, asset);
    }

    function discountTierCount() external view returns (uint256) {
        return discountTiers.length;
    }

    /* ── Effective fee ─────────────────────────────────────────────── */

    /**
     * @notice The fee `account` actually pays, after any holder discount.
     *
     * Returns the base fee unchanged when no tiers are configured, which is the
     * common case and costs one SLOAD. Never returns less than MIN_FEE_BPS.
     *
     * A tier whose asset reverts or returns nothing decodable is skipped rather than
     * allowed to revert: a discount asset that breaks must not be able to stop swaps.
     */
    function feeBpsFor(address account) public view returns (uint16) {
        uint16 base = feeBps;
        uint256 tierCount = discountTiers.length;
        if (tierCount == 0 || account == address(0)) return base;

        uint16 bestDiscount;
        for (uint256 i = 0; i < tierCount; i++) {
            DiscountTier storage tier = discountTiers[i];
            if (!tier.active || tier.discountBps <= bestDiscount) continue;
            if (_holds(tier, account)) bestDiscount = tier.discountBps;
        }
        if (bestDiscount == 0) return base;

        uint16 discounted = uint16(uint256(base) * (10000 - bestDiscount) / 10000);
        return discounted < MIN_FEE_BPS ? MIN_FEE_BPS : discounted;
    }

    /// @notice Which tier applies to `account`, for display. `applies` is false when none do.
    function bestDiscountFor(address account)
        external
        view
        returns (bool applies, uint256 index, uint16 discountBps, uint16 effectiveFeeBps)
    {
        uint256 tierCount = discountTiers.length;
        for (uint256 i = 0; i < tierCount; i++) {
            DiscountTier storage tier = discountTiers[i];
            if (!tier.active || tier.discountBps <= discountBps) continue;
            if (_holds(tier, account)) {
                applies = true;
                index = i;
                discountBps = tier.discountBps;
            }
        }
        effectiveFeeBps = feeBpsFor(account);
    }

    /**
     * @dev True when `account` meets the tier's threshold.
     *
     * staticcall rather than a typed call so a non-conforming asset — one that
     * reverts, returns short data, or is not a token at all — simply fails to match.
     *
     * The gas cap is what makes that guarantee real. This runs inside every swap, on
     * an address the owner chose but does not control the code of, and a plain
     * staticcall hands over 63/64 of the remaining gas. An asset that burns it all —
     * a deliberate gas bomb, or an upgradeable token that becomes one later — would
     * leave the swap too little gas to finish, so a tier could brick trading rather
     * than merely fail to match. A balanceOf is a cold account access plus a storage
     * read; BALANCE_GAS is far above what an honest one needs and far below what a
     * swap needs to survive.
     */
    function _holds(DiscountTier storage tier, address account) private view returns (bool) {
        bytes memory payload = tier.kind == KIND_ID_BALANCE
            ? abi.encodeCall(IHolderBalanceById.balanceOf, (account, tier.tokenId))
            : abi.encodeCall(IHolderBalance.balanceOf, (account));

        (bool ok, bytes memory result) = tier.asset.staticcall{gas: BALANCE_GAS}(payload);
        if (!ok || result.length < 32) return false;
        return abi.decode(result, (uint256)) >= tier.minBalance;
    }

    /* ── Administration ────────────────────────────────────────────── */

    function transferFeeRecipient(address newRecipient) external onlyOwner {
        require(newRecipient != address(0), "zero recipient");
        pendingFeeRecipient = newRecipient;
        emit FeeRecipientTransferStarted(feeRecipient, newRecipient);
    }

    function acceptFeeRecipient() external {
        require(msg.sender == pendingFeeRecipient, "not pending recipient");
        address previousRecipient = feeRecipient;
        feeRecipient = pendingFeeRecipient;
        pendingFeeRecipient = address(0);
        emit FeeRecipientTransferred(previousRecipient, feeRecipient);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero owner");
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner, "not pending owner");
        address previousOwner = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferred(previousOwner, owner);
    }
}
