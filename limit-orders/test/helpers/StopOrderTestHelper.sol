// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Address} from "@1inch/solidity-utils/contracts/libraries/AddressLib.sol";
import {AchStopPrice} from "../../src/AchStopPrice.sol";
import {IOrderMixin} from "../../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {TakerTraits} from "../../src/vendor/1inch/libraries/TakerTraitsLib.sol";
import {LimitOrderTestHelper} from "./LimitOrderTestHelper.sol";

interface ILop is IOrderMixin {
    function increaseEpoch(uint96 series) external;
    function eq(uint256 value, bytes calldata data) external view returns (bool);
}

/// @notice A Chainlink feed whose answer the test sets, broken answers included.
contract MockFeed {
    uint8 public immutable decimals;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;

    enum Mode {
        Normal,
        Reverts,
        Short,
        BurnsGas,
        HugeAnswer,
        RevertsWithAnswer
    }

    Mode public mode;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    function set(int256 answer_, uint256 at) external {
        (answer, startedAt, updatedAt, mode) = (answer_, at, at, Mode.Normal);
    }

    /// @dev A real feed starts a round before it answers it.
    function setTimes(uint256 startedAt_, uint256 updatedAt_) external {
        (startedAt, updatedAt) = (startedAt_, updatedAt_);
    }

    function breakIt(Mode mode_) external {
        mode = mode_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        if (mode == Mode.Reverts) revert("feed");
        if (mode == Mode.Short) {
            bytes memory cut = abi.encode(uint80(1), answer, startedAt, updatedAt); // a good answer without its last word
            assembly {
                return(add(cut, 0x20), mload(cut))
            }
        }
        if (mode == Mode.BurnsGas) {
            while (true) {}
        }
        if (mode == Mode.HugeAnswer) {
            assembly {
                return(0, 0x30000)
            }
        }
        if (mode == Mode.RevertsWithAnswer) {
            bytes memory good = abi.encode(uint80(1), answer, startedAt, updatedAt, uint80(1));
            assembly {
                revert(add(good, 0x20), mload(good))
            }
        }
        return (1, answer, startedAt, updatedAt, 1);
    }
}

/// @notice Builds the orders AchSwap's `shared/stop-orders.js` builds, and fills them.
abstract contract StopOrderTestHelper is LimitOrderTestHelper {
    address internal constant TREASURY = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    uint256 internal constant MAKER_KEY = 0xB0B1;

    ILop internal lop;
    address internal feeTaker;
    AchStopPrice internal stop;
    address internal sell;
    address internal buy;
    address internal maker = vm.addr(MAKER_KEY);
    address internal filler = makeAddr("filler");
    uint256 internal lastFillGas;

    function _terms(uint256 id, uint256 trigger, uint256 takeProfit, uint256 discount)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(1), uint16(id), uint112(trigger), uint112(takeProfit), uint16(discount));
    }

    function _feeBytes() internal pure returns (bytes memory) {
        return abi.encodePacked(uint16(10), uint8(100), uint16(0), uint8(0), hex"00");
    }

    function _extensionFor(address getter, bytes memory terms, bytes memory predicate)
        internal
        view
        returns (bytes memory)
    {
        bytes memory fee = _feeBytes();
        bytes memory slot =
            terms.length == 0 ? abi.encodePacked(feeTaker, fee) : abi.encodePacked(feeTaker, fee, getter, terms);
        return _packExtension(
            "", "", slot, slot, predicate, "", "", abi.encodePacked(feeTaker, bytes1(0), TREASURY, TREASURY, fee)
        );
    }

    /// @dev True once `entry` can no longer be filled.
    function _afterOrder(address owner, bytes32 entry) internal pure returns (bytes memory) {
        return abi.encodeCall(
            ILop.eq,
            (type(uint256).max, abi.encodeCall(IOrderMixin.rawRemainingInvalidatorForOrder, (owner, entry)))
        );
    }

    function _orderOf(
        address owner,
        address makerAsset,
        address takerAsset,
        uint256 making,
        uint256 taking,
        bytes memory extension
    ) internal view returns (IOrderMixin.Order memory) {
        return IOrderMixin.Order({
            salt: _saltWithExtension(7, extension),
            maker: Address.wrap(uint160(owner)),
            receiver: Address.wrap(uint160(feeTaker)),
            makerAsset: Address.wrap(uint160(makerAsset)),
            takerAsset: Address.wrap(uint160(takerAsset)),
            makingAmount: making,
            takingAmount: taking,
            makerTraits: _buildMakerTraits(uint40(block.timestamp + 30 days), 0, 0, true, true, true, true, true, false)
        });
    }

    function _stopOrder(uint256 making, uint256 floor, bytes memory terms)
        internal
        view
        returns (IOrderMixin.Order memory order, bytes memory extension)
    {
        extension = _extensionFor(address(stop), terms, "");
        order = _orderOf(maker, sell, buy, making, floor, extension);
    }

    function _tryFill(IOrderMixin.Order memory order, bytes memory extension, uint256 amount, bool byMaking, uint256 cap)
        internal
        returns (bool ok, bytes memory why)
    {
        (bytes32 r, bytes32 vs,) = _signOrderCompact(lop, order, MAKER_KEY);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(byMaking, extension);
        bytes memory data = abi.encodeCall(IOrderMixin.fillOrderArgs, (order, r, vs, amount, traits, args));
        vm.prank(filler);
        (ok, why) = cap == 0 ? address(lop).call(data) : address(lop).call{gas: cap}(data);
        lastFillGas = vm.lastCallGas().gasTotalUsed;
    }

    /// @dev Fills and answers what the maker received and the filler paid.
    function _fill(IOrderMixin.Order memory order, bytes memory extension, uint256 amount)
        internal
        returns (uint256 net, uint256 gross)
    {
        IERC20 out = IERC20(address(uint160(Address.unwrap(order.takerAsset))));
        uint256 makerBefore = out.balanceOf(maker);
        uint256 fillerBefore = out.balanceOf(filler);
        (bool ok, bytes memory why) = _tryFill(order, extension, amount, true, 0);
        if (!ok) {
            assembly {
                revert(add(why, 0x20), mload(why))
            }
        }
        net = out.balanceOf(maker) - makerBefore;
        gross = fillerBefore - out.balanceOf(filler);
    }

    function _refused(IOrderMixin.Order memory order, bytes memory extension, uint256 amount, bytes4 selector) internal {
        (bool ok, bytes memory why) = _tryFill(order, extension, amount, true, 0);
        assertFalse(ok, "must be refused");
        assertEq(bytes4(why), selector, "reason");
    }
}
