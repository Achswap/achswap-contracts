// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IWETH} from "@1inch/solidity-utils/contracts/interfaces/IWETH.sol";
import {OrderMixin} from "./vendor/1inch/OrderMixin.sol";

/**
 * @title AchLimitOrderProtocol
 * @notice Arc Mainnet (chain 5042) non-custodial limit order settlement protocol.
 *
 * Verbatim MIT-licensed fork of audited 1inch Limit Order Protocol v4.3.5 (`OrderMixin`)
 * with zero modifications to order validation, signature verification, partial-fill
 * accounting (`RemainingInvalidator` / `BitInvalidator` / `SeriesEpochManager`),
 * or atomic token settlement.
 *
 * Differences from upstream `LimitOrderProtocol.sol` (strictly branding + Safe governance):
 * 1. EIP-712 domain name is `"AchSwap Limit Orders"` (version `"4"`).
 * 2. Constructor accepts explicit `initialOwner_` (AchSwap Safe `0x0dbd…BCf0`) with
 *    `Ownable2Step` so atomic CreateX vanity deployment never assigns ownership to CreateX
 *    or a deployer EOA, and `renounceOwnership()` is disabled.
 * 3. `cancelOrder`, `cancelOrders`, `bitsInvalidateForOrder`, and `increaseEpoch` remain
 *    callable even while paused so makers can always cancel open orders on-chain.
 */
contract AchLimitOrderProtocol is
    EIP712("AchSwap Limit Orders", "4"),
    Ownable2Step,
    Pausable,
    OrderMixin
{
    error ZeroOwner();
    error RenounceOwnershipDisabled();

    constructor(IWETH weth_, address initialOwner_)
        OrderMixin(weth_)
        Ownable(initialOwner_)
    {
        if (initialOwner_ == address(0)) revert ZeroOwner();
    }

    /// @notice Returns the EIP-712 domain separator for the current chain.
    // solhint-disable-next-line func-name-mixedcase
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @notice Emergency pause for all new fills (Safe owner only; cancellations remain open).
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Resume fills after an emergency pause (Safe owner only).
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Disabled to prevent accidental permanent loss of emergency pause control.
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }
}
