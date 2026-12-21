// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FeeTaker} from "./vendor/1inch/extensions/FeeTaker.sol";
import {IOrderMixin} from "./vendor/1inch/interfaces/IOrderMixin.sol";

/**
 * @title AchFeeTaker
 * @notice Permissionless-capable AchSwap fee-taking extension inheriting verbatim audited
 *         1inch `FeeTaker` (v4.3.5) with zero edits to upstream fee/settlement arithmetic.
 *
 * Behavior:
 * - When an order encodes an empty whitelist (`extraData[6] == 0x00`), ANY public keeper
 *   may fill immediately (`0s` head-start) while the order's signed `integratorFee`
 *   (e.g., `50 / 1e5 = 0.05%` to AchSwap Safe `0x0dbd…BCf0`) remains cryptographically
 *   locked in `order.extension` / `order.salt` and atomically collected on-chain.
 * - Because `_parseFeeData` evaluates `_isWhitelistedPostInteractionImpl` identically to
 *   `AmountGetterWithFee._isWhitelistedGetterImpl`, getter quotes and `postInteraction`
 *   fee splits stay 100% consistent across every fee parameter combination.
 * - When `extraData[6] > 0`, standard audited 1inch `FeeTaker` whitelist + access-token
 *   enforcement applies unchanged.
 * - Safe-first `Ownable2Step` governance (`owner = Safe` from block 0, 2-step ownership
 *   transfer, `renounceOwnership()` disabled).
 * - Non-custodial: 100% of `takingAmount` entering `AchFeeTaker` during `postInteraction`
 *   is forwarded atomically to fee recipient(s) and maker; resting balance is 0.
 */
contract AchFeeTaker is FeeTaker, Ownable2Step {
    using Math for uint256;

    error ZeroLimitOrderProtocol();
    error RenounceOwnershipDisabled();

    IERC20 private immutable _ACH_ACCESS_TOKEN;

    constructor(
        address limitOrderProtocol_,
        IERC20 accessToken_,
        address weth_,
        address initialOwner_
    ) FeeTaker(limitOrderProtocol_, accessToken_, weth_, initialOwner_) {
        if (limitOrderProtocol_ == address(0)) revert ZeroLimitOrderProtocol();
        _ACH_ACCESS_TOKEN = accessToken_;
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
        (
            bool isWhitelisted,
            uint256 integratorFee,
            uint256 integratorShare,
            uint256 resolverFee,
            bytes calldata parsedTail
        ) = _parseFeeData(extraData, taker, orderHash, _isWhitelistedPostInteractionImpl);
        tail = parsedTail;

        // `extraData[6]` is the 1-byte whitelist entry count already validated by `_parseFeeData`.
        // Count == 0 explicitly opts the order into permissionless 0-second public keeper fills.
        bool openOrder = uint8(extraData[6]) == 0;
        if (!openOrder && !isWhitelisted) {
            if (address(_ACH_ACCESS_TOKEN) == address(0) || _ACH_ACCESS_TOKEN.balanceOf(taker) == 0) {
                revert OnlyWhitelistOrAccessToken();
            }
        }

        uint256 denominator = _BASE_1E5 + integratorFee + resolverFee;
        uint256 integratorFeeTotal = takingAmount.mulDiv(integratorFee, denominator);
        integratorFeeAmount = integratorFeeTotal.mulDiv(integratorShare, _BASE_1E2);
        protocolFeeAmount =
            takingAmount.mulDiv(resolverFee, denominator) + integratorFeeTotal - integratorFeeAmount;
    }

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
