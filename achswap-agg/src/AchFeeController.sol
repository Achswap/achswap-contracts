// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

/**
 * @title AchFeeController
 * @notice Shared, bounded fee authority for the AchSwap quote and execution layers.
 *
 * Security properties:
 * - The initial protocol fee is 5 bps (0.05%).
 * - The fee can never exceed 15 bps (0.15%).
 * - Fee increases require a two-day public delay.
 * - Fee decreases are immediate.
 * - Admin and fee-recipient transfers are both two-step operations.
 * - Ownership cannot be renounced accidentally.
 */
contract AchFeeController {
    uint16 public constant INITIAL_FEE_BPS = 5;
    uint16 public constant MAX_FEE_BPS = 15;
    uint48 public constant FEE_INCREASE_DELAY = 2 days;

    address public owner;
    address public pendingOwner;
    address public feeRecipient;
    address public pendingFeeRecipient;

    uint16 public feeBps;
    uint16 public pendingFeeBps;
    uint48 public pendingFeeValidAt;

    event FeeIncreaseScheduled(uint16 indexed currentFeeBps, uint16 indexed pendingFeeBps, uint48 validAt);
    event FeeIncreaseCancelled(uint16 indexed cancelledFeeBps);
    event FeeUpdated(uint16 indexed previousFeeBps, uint16 indexed newFeeBps);
    event FeeRecipientTransferStarted(address indexed previousRecipient, address indexed pendingRecipient);
    event FeeRecipientTransferred(address indexed previousRecipient, address indexed newRecipient);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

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

        uint16 previousFee = feeBps;
        feeBps = newFeeBps;
        pendingFeeBps = 0;
        pendingFeeValidAt = 0;
        emit FeeUpdated(previousFee, newFeeBps);
    }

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
