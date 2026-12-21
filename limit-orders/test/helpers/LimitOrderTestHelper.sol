// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Address} from "@1inch/solidity-utils/contracts/libraries/AddressLib.sol";
import {IOrderMixin} from "../../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {MakerTraits} from "../../src/vendor/1inch/libraries/MakerTraitsLib.sol";
import {TakerTraits} from "../../src/vendor/1inch/libraries/TakerTraitsLib.sol";

/// @notice Canonical EIP-712 / extension / traits packing helper matching 1inch LOP v4.3.5.
abstract contract LimitOrderTestHelper is Test {
    uint256 internal constant _NO_PARTIAL_FILLS_FLAG = 1 << 255;
    uint256 internal constant _ALLOW_MULTIPLE_FILLS_FLAG = 1 << 254;
    uint256 internal constant _NEED_PREINTERACTION_FLAG = 1 << 252;
    uint256 internal constant _NEED_POSTINTERACTION_FLAG = 1 << 251;
    uint256 internal constant _NEED_EPOCH_CHECK_FLAG = 1 << 250;
    uint256 internal constant _HAS_EXTENSION_FLAG = 1 << 249;
    uint256 internal constant _USE_PERMIT2_FLAG = 1 << 248;
    uint256 internal constant _UNWRAP_WETH_FLAG = 1 << 247;

    uint256 internal constant _TAKER_MAKER_AMOUNT_FLAG = 1 << 255;
    uint256 internal constant _TAKER_ARGS_HAS_TARGET = 1 << 251;
    uint256 internal constant _TAKER_EXT_LEN_OFFSET = 224;
    uint256 internal constant _TAKER_INT_LEN_OFFSET = 200;

    /// @dev 50 / 100,000 = 0.05% (5 bps)
    uint16 internal constant ACH_FEE_1E5 = 50;
    uint8 internal constant ACH_INTEGRATOR_SHARE_1E2 = 100;

    function _buildMakerTraits(
        uint40 expiry,
        uint40 nonceOrEpoch,
        uint40 series,
        bool allowPartialFills,
        bool allowMultipleFills,
        bool needPostInteraction,
        bool needEpochCheck,
        bool hasExtension,
        bool unwrapWeth
    ) internal pure returns (MakerTraits) {
        uint256 raw = (uint256(series) << 160)
            | (uint256(nonceOrEpoch) << 120)
            | (uint256(expiry) << 80);
        if (!allowPartialFills) raw |= _NO_PARTIAL_FILLS_FLAG;
        if (allowMultipleFills) raw |= _ALLOW_MULTIPLE_FILLS_FLAG;
        if (needPostInteraction) raw |= _NEED_POSTINTERACTION_FLAG;
        if (needEpochCheck) raw |= _NEED_EPOCH_CHECK_FLAG;
        if (hasExtension) raw |= _HAS_EXTENSION_FLAG;
        if (unwrapWeth) raw |= _UNWRAP_WETH_FLAG;
        return MakerTraits.wrap(raw);
    }

    function _packExtension(
        bytes memory makerAssetSuffix,
        bytes memory takerAssetSuffix,
        bytes memory makingAmountData,
        bytes memory takingAmountData,
        bytes memory predicate,
        bytes memory makerPermit,
        bytes memory preInteraction,
        bytes memory postInteraction
    ) internal pure returns (bytes memory) {
        uint256 o0 = makerAssetSuffix.length;
        uint256 o1 = o0 + takerAssetSuffix.length;
        uint256 o2 = o1 + makingAmountData.length;
        uint256 o3 = o2 + takingAmountData.length;
        uint256 o4 = o3 + predicate.length;
        uint256 o5 = o4 + makerPermit.length;
        uint256 o6 = o5 + preInteraction.length;
        uint256 o7 = o6 + postInteraction.length;

        uint256 offsets = o0
            | (o1 << 32)
            | (o2 << 64)
            | (o3 << 96)
            | (o4 << 128)
            | (o5 << 160)
            | (o6 << 192)
            | (o7 << 224);

        return abi.encodePacked(
            bytes32(offsets),
            makerAssetSuffix,
            takerAssetSuffix,
            makingAmountData,
            takingAmountData,
            predicate,
            makerPermit,
            preInteraction,
            postInteraction
        );
    }

    /// @notice Builds the canonical AchFeeTaker extension (open public fill when `whitelist == hex"00"`).
    function _buildAchFeeExtension(
        address feeTaker,
        address feeRecipient,
        uint16 integratorFee1e5,
        bytes memory whitelist,
        bytes memory makerPermit
    ) internal pure returns (bytes memory) {
        bytes memory getterData = abi.encodePacked(
            feeTaker,
            integratorFee1e5,
            ACH_INTEGRATOR_SHARE_1E2,
            uint16(0), // resolverFee = 0
            uint8(0),  // whitelistDiscount = 0
            whitelist
        );
        bytes memory postData = abi.encodePacked(
            feeTaker,
            bytes1(0x00), // customReceiver = false -> send net to order.maker
            feeRecipient,
            feeRecipient,
            integratorFee1e5,
            ACH_INTEGRATOR_SHARE_1E2,
            uint16(0),
            uint8(0),
            whitelist
        );
        return _packExtension("", "", getterData, getterData, "", makerPermit, "", postData);
    }

    function _saltWithExtension(uint96 entropy, bytes memory extension) internal pure returns (uint256) {
        uint256 extHashLow160 = uint256(uint160(uint256(keccak256(extension))));
        return (uint256(entropy) << 160) | extHashLow160;
    }

    function _buildPublicAchOrder(
        uint96 entropy,
        address maker,
        address feeTaker,
        address feeRecipient,
        address makerAsset,
        address takerAsset,
        uint256 makingAmount,
        uint256 takingAmount,
        uint40 expiry,
        uint40 epoch,
        bool unwrapWeth,
        bytes memory makerPermit
    ) internal pure returns (IOrderMixin.Order memory order, bytes memory extension) {
        extension = _buildAchFeeExtension(feeTaker, feeRecipient, ACH_FEE_1E5, hex"00", makerPermit);
        order = IOrderMixin.Order({
            salt: _saltWithExtension(entropy, extension),
            maker: Address.wrap(uint256(uint160(maker))),
            receiver: Address.wrap(uint256(uint160(feeTaker))),
            makerAsset: Address.wrap(uint256(uint160(makerAsset))),
            takerAsset: Address.wrap(uint256(uint160(takerAsset))),
            makingAmount: makingAmount,
            takingAmount: takingAmount,
            makerTraits: _buildMakerTraits(
                expiry,
                epoch,
                0,     // series 0
                true,  // allowPartialFills
                true,  // allowMultipleFills (RemainingInvalidator)
                true,  // needPostInteraction (AchFeeTaker)
                true,  // needEpochCheck (1-tx Cancel All via increaseEpoch)
                true,  // hasExtension
                unwrapWeth
            )
        });
    }

    /// @notice Signs an order in EIP-2098 compact `(r, vs)` format using Foundry `vm.sign`.
    function _signOrderCompact(
        IOrderMixin lop,
        IOrderMixin.Order memory order,
        uint256 makerPk
    ) internal view returns (bytes32 r, bytes32 vs, bytes32 orderHash) {
        orderHash = lop.hashOrder(order);
        uint8 v;
        bytes32 s;
        (v, r, s) = vm.sign(makerPk, orderHash);
        // EIP-2098 compact vs: bit 255 = (v - 27)
        uint256 yParity = uint256(v - 27);
        vs = bytes32((yParity << 255) | uint256(s));
    }

    function _buildPublicTakerArgs(
        bool isMakingAmount,
        bytes memory extension
    ) internal pure returns (TakerTraits traits, bytes memory args) {
        uint256 raw = (isMakingAmount ? _TAKER_MAKER_AMOUNT_FLAG : 0)
            | (extension.length << _TAKER_EXT_LEN_OFFSET);
        traits = TakerTraits.wrap(raw);
        args = extension;
    }
}
