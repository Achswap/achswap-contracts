// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Address, AddressLib} from "@1inch/solidity-utils/contracts/libraries/AddressLib.sol";
import {IAmountGetter} from "./vendor/1inch/interfaces/IAmountGetter.sol";
import {IOrderMixin} from "./vendor/1inch/interfaces/IOrderMixin.sol";

interface IDecimals {
    function decimals() external view returns (uint8);
}

/**
 * @title AchStopPrice
 * @notice Prices stop-loss orders, and orders with a take-profit and a stop-loss, at the moment they are filled.
 *
 * A 1inch Limit Order Protocol order can leave its price to an `IAmountGetter`. `AchFeeTakerV2` already is one; it asks
 * the getter whose address follows its own fee bytes in the signed extension for the amount before the fee. For these
 * orders that is this contract, which compares Chainlink's price with the trigger the maker signed:
 *
 *   price at or below the trigger  ->  Chainlink's price less the signed discount, never less than the signed floor
 *   price above it, or unavailable ->  the signed take-profit amount; without one the fill reverts
 *
 * It is one order with one remaining balance, so the same tokens can never be sold at both prices.
 *
 * The floor must be at least half of what the order is worth at its trigger. So whatever a feed says, and whatever a
 * wallet or website got a maker to sign, no order can sell for less than half of its stop price.
 *
 * Trust:
 * - Holds no tokens, has no approvals and is never called with value. It can only answer a price or revert.
 * - The list of pairs only grows. `addPair` (owner only) is the single function that changes a price setting: no entry
 *   can be changed or removed, and an order signs the id of its entry. So nobody, the owner included, can change what a
 *   signed order pays.
 * - Not a proxy.
 */
contract AchStopPrice is IAmountGetter, Ownable2Step {
    using AddressLib for Address;
    using Math for uint256;

    /// @notice A pair as it is added. The maximum ages are in seconds.
    struct Pair {
        address sellToken;
        address sellFeed;
        uint32 sellMaxAge;
        address buyToken;
        address buyFeed;
        uint32 buyMaxAge;
        /// An answer of the buy token's feed at or above this counts as unavailable: some feeds stop at a highest value.
        uint96 buyAnswerCap;
    }

    /// @notice A pair as it is stored, in four slots.
    struct Entry {
        address sellToken;
        uint96 buyAnswerCap;
        address buyToken;
        uint32 sellMaxAge;
        uint32 buyMaxAge;
        uint8 sellDecimals;
        uint8 buyDecimals;
        address sellFeed;
        address buyFeed;
    }

    /// @notice Whether a pair has a usable price now, and if not, why.
    enum State {
        Ok,
        SellFeed,
        BuyFeed,
        SequencerDown,
        SequencerWait
    }

    /// @notice What decides the amount of a fill.
    enum Branch {
        None,
        TakeProfit,
        Stop,
        Floor
    }

    /// @notice Both feeds' raw answers with their times, and when the sequencer last came back (0 without that feed).
    struct Reference {
        State state;
        uint256 sellAnswer;
        uint256 buyAnswer;
        uint256 sellUpdatedAt;
        uint256 buyUpdatedAt;
        uint256 sequencerStartedAt;
    }

    struct Terms {
        uint256 trigger;
        uint256 takeProfit;
        uint256 discount;
    }

    error SellAmountOnly();
    error BadTerms();
    error BadPair();
    error NotActive(State state);
    error RenounceOwnershipDisabled();

    event PairAdded(
        uint256 indexed id,
        address indexed sellToken,
        address indexed buyToken,
        address sellFeed,
        address buyFeed,
        uint32 sellMaxAge,
        uint32 buyMaxAge,
        uint96 buyAnswerCap
    );

    /// @notice Length of the signed terms: version (1), pair id (2), trigger (14), take-profit (14), discount (2).
    uint256 public constant TERMS_LENGTH = 33;
    bytes1 public constant TERMS_VERSION = 0x01;
    uint256 public constant MAX_DISCOUNT_BPS = 300;
    uint256 private constant _BPS = 10_000;
    uint256 private constant _E18 = 1e18;
    /// @dev Enough for a Chainlink proxy with cold storage. With less left the read fails, which never lowers a price.
    uint256 private constant _FEED_GAS = 150_000;
    uint256 private constant _BASE_CHAIN_ID = 8453;

    /// @notice Chainlink's sequencer feed of an L2, or zero on a chain without one.
    address public immutable SEQUENCER_FEED;
    /// @notice Seconds after the sequencer came back during which no stop is on.
    uint256 public immutable SEQUENCER_WAIT;

    /// @dev Entry `id` is at `id - 1`.
    Entry[] private _entries;

    constructor(address owner_, address sequencerFeed, uint256 sequencerWait, Pair[] memory first) Ownable(owner_) {
        if (sequencerFeed == address(0)) {
            if (block.chainid == _BASE_CHAIN_ID) revert BadPair();
        } else if (sequencerFeed.code.length == 0) {
            revert BadPair();
        }
        SEQUENCER_FEED = sequencerFeed;
        SEQUENCER_WAIT = sequencerWait;
        for (uint256 i; i < first.length; ++i) {
            _add(first[i]);
        }
    }

    // ── The list of pairs ────────────────────────────────────────────────────────

    /// @notice Adds a pair and answers its id. A pair whose feed must change is added again and gets a new id.
    function addPair(Pair calldata pair_) external onlyOwner returns (uint256 id) {
        return _add(pair_);
    }

    /// @notice How many pairs there are. Ids run from 1 to this number.
    function pairCount() external view returns (uint256) {
        return _entries.length;
    }

    function pair(uint256 id) external view returns (Entry memory) {
        return _entry(id);
    }

    /// @notice Disabled: without an owner no pair could ever be added.
    function renounceOwnership() public pure override {
        revert RenounceOwnershipDisabled();
    }

    // ── Price of a fill, asked by AchFeeTakerV2 ──────────────────────────────────

    /// @notice Refused: a fill must name how much it sells, or its price would depend on the amount asked for.
    function getMakingAmount(
        IOrderMixin.Order calldata, /* order */
        bytes calldata, /* extension */
        bytes32, /* orderHash */
        address, /* taker */
        uint256, /* takingAmount */
        uint256, /* remainingMakingAmount */
        bytes calldata /* extraData */
    ) external pure returns (uint256) {
        revert SellAmountOnly();
    }

    /// @notice What the maker receives for `makingAmount`, before AchFeeTakerV2 adds its fee. `extraData`: the signed terms.
    function getTakingAmount(
        IOrderMixin.Order calldata order,
        bytes calldata, /* extension */
        bytes32, /* orderHash */
        address, /* taker */
        uint256 makingAmount,
        uint256, /* remainingMakingAmount */
        bytes calldata extraData
    ) external view returns (uint256) {
        (Branch branch, uint256 net, State state) = _price(order, makingAmount, extraData);
        if (branch == Branch.None) revert NotActive(state);
        return net;
    }

    // ── Views for wallets, keepers and other bots ────────────────────────────────

    /// @notice The price a pair's stops are compared with now: `sellAnswer / buyAnswer` buy tokens per sell token.
    function referencePrice(uint256 id) external view returns (Reference memory) {
        return _reference(_entry(id));
    }

    /**
     * @notice What a fill of `makingAmount` would pay the maker now, and why.
     * @return branch `None` when it cannot be filled now
     * @return net What the maker receives, without AchFeeTakerV2's fee
     * @return state Whether the pair has a usable price
     */
    function preview(IOrderMixin.Order calldata order, uint256 makingAmount, bytes calldata terms)
        external
        view
        returns (Branch branch, uint256 net, State state)
    {
        return _price(order, makingAmount, terms);
    }

    // ── Internals ────────────────────────────────────────────────────────────────

    function _price(IOrderMixin.Order calldata order, uint256 making, bytes calldata signed)
        private
        view
        returns (Branch, uint256, State)
    {
        (Entry memory entry, Terms memory terms) = _checked(order, signed);
        Reference memory ref = _reference(entry);
        uint256 total = order.makingAmount;

        if (ref.state == State.Ok && ref.sellAnswer * _E18 <= terms.trigger * ref.buyAnswer) {
            uint256 stopNet = making.mulDiv(
                ref.sellAnswer * 10 ** entry.buyDecimals * (_BPS - terms.discount),
                ref.buyAnswer * 10 ** entry.sellDecimals * _BPS,
                Math.Rounding.Ceil
            );
            uint256 floorNet = making.mulDiv(order.takingAmount, total, Math.Rounding.Ceil);
            return stopNet >= floorNet ? (Branch.Stop, stopNet, ref.state) : (Branch.Floor, floorNet, ref.state);
        }
        if (terms.takeProfit == 0) return (Branch.None, 0, ref.state);
        return (Branch.TakeProfit, making.mulDiv(terms.takeProfit, total, Math.Rounding.Ceil), ref.state);
    }

    /// @dev Everything that can be wrong with an order, checked before a feed is read. With both amounts and the terms at
    ///      or below uint112, and at most 18 and 9 decimals, no product here or in `_price` can overflow.
    function _checked(IOrderMixin.Order calldata order, bytes calldata signed)
        private
        view
        returns (Entry memory entry, Terms memory terms)
    {
        if (signed.length != TERMS_LENGTH || signed[0] != TERMS_VERSION) revert BadTerms();
        uint256 id = uint16(bytes2(signed[1:3]));
        terms.trigger = uint112(bytes14(signed[3:17]));
        terms.takeProfit = uint112(bytes14(signed[17:31]));
        terms.discount = uint16(bytes2(signed[31:33]));
        entry = _entry(id);

        uint256 total = order.makingAmount;
        uint256 floor = order.takingAmount;
        if (
            order.makerAsset.get() != entry.sellToken || order.takerAsset.get() != entry.buyToken || terms.trigger == 0
                || terms.discount > MAX_DISCOUNT_BPS || total == 0 || floor == 0 || total > type(uint112).max
                || floor > type(uint112).max
        ) revert BadTerms();

        // The whole order at the trigger, and a net amount brought to the same scale to compare with it.
        uint256 atTrigger = terms.trigger * total * 10 ** entry.buyDecimals;
        uint256 scale = 10 ** entry.sellDecimals * _E18;
        if (floor * scale > atTrigger || floor * scale < atTrigger / 2) revert BadTerms();
        if (terms.takeProfit != 0 && terms.takeProfit * scale <= atTrigger) revert BadTerms();
    }

    function _entry(uint256 id) private view returns (Entry memory) {
        if (id == 0 || id > _entries.length) revert BadTerms();
        return _entries[id - 1];
    }

    function _add(Pair memory p) private returns (uint256 id) {
        uint8 sellDecimals = IDecimals(p.sellToken).decimals();
        uint8 buyDecimals = IDecimals(p.buyToken).decimals();
        if (
            p.sellToken == p.buyToken || p.sellMaxAge == 0 || p.buyMaxAge == 0 || p.buyAnswerCap == 0
                || sellDecimals > 18 || buyDecimals > 9
                || IDecimals(p.sellFeed).decimals() != IDecimals(p.buyFeed).decimals()
                || _entries.length == type(uint16).max
        ) revert BadPair();
        _entries.push(
            Entry({
                sellToken: p.sellToken,
                buyAnswerCap: p.buyAnswerCap,
                buyToken: p.buyToken,
                sellMaxAge: p.sellMaxAge,
                buyMaxAge: p.buyMaxAge,
                sellDecimals: sellDecimals,
                buyDecimals: buyDecimals,
                sellFeed: p.sellFeed,
                buyFeed: p.buyFeed
            })
        );
        id = _entries.length;
        emit PairAdded(id, p.sellToken, p.buyToken, p.sellFeed, p.buyFeed, p.sellMaxAge, p.buyMaxAge, p.buyAnswerCap);
    }

    /// @dev Never reverts, whatever a feed does.
    function _reference(Entry memory entry) private view returns (Reference memory ref) {
        bool ok;
        if (SEQUENCER_FEED != address(0)) {
            uint256 down;
            (ok, down, ref.sequencerStartedAt,) = _read(SEQUENCER_FEED);
            uint256 since = ref.sequencerStartedAt;
            if (!ok || down != 0 || since == 0 || since > block.timestamp) {
                ref.state = State.SequencerDown;
                return ref;
            }
            if (block.timestamp - since <= SEQUENCER_WAIT) {
                ref.state = State.SequencerWait;
                return ref;
            }
        }
        (ok, ref.sellAnswer,, ref.sellUpdatedAt) = _read(entry.sellFeed);
        if (!ok || !_usable(ref.sellAnswer, ref.sellUpdatedAt, entry.sellMaxAge, type(uint96).max)) {
            ref.state = State.SellFeed;
            return ref;
        }
        (ok, ref.buyAnswer,, ref.buyUpdatedAt) = _read(entry.buyFeed);
        if (!ok || !_usable(ref.buyAnswer, ref.buyUpdatedAt, entry.buyMaxAge, entry.buyAnswerCap)) {
            ref.state = State.BuyFeed;
        }
    }

    /// @dev A negative answer is read as a number far above any cap.
    function _usable(uint256 answer, uint256 updatedAt, uint256 maxAge, uint256 cap) private view returns (bool) {
        return answer != 0 && answer < cap && updatedAt != 0 && updatedAt <= block.timestamp
            && block.timestamp - updatedAt <= maxAge;
    }

    /// @dev `latestRoundData()` with bounded gas and a bounded copy of what comes back. A failed or short answer, or a
    ///      target without code, is `ok == false`.
    function _read(address feed)
        private
        view
        returns (bool ok, uint256 answer, uint256 startedAt, uint256 updatedAt)
    {
        uint256 gasLimit = _FEED_GAS;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0xfeaf968c00000000000000000000000000000000000000000000000000000000)
            ok := staticcall(gasLimit, feed, ptr, 0x04, ptr, 0xa0)
            ok := and(ok, gt(returndatasize(), 0x9f))
            if ok {
                answer := mload(add(ptr, 0x20))
                startedAt := mload(add(ptr, 0x40))
                updatedAt := mload(add(ptr, 0x60))
            }
        }
    }
}
