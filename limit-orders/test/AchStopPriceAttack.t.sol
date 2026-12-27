// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AchStopPrice} from "../src/AchStopPrice.sol";
import {IOrderMixin} from "../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {TakerTraits} from "../src/vendor/1inch/libraries/TakerTraitsLib.sol";
import {StopSetup, StopToken} from "./AchStopPrice.t.sol";
import {MockFeed, StopOrderTestHelper} from "./helpers/StopOrderTestHelper.sol";

/// @notice A feed that tries to change something while it is asked for a price.
contract ReentrantFeed {
    uint8 public constant decimals = 8;
    uint256 public writes;

    function latestRoundData() external returns (uint80, int256, uint256, uint256, uint80) {
        ++writes;
        return (1, 1, block.timestamp, block.timestamp, 1);
    }
}

/// @notice What an attacker could try: broken or lying feeds, starved calls, split fills, other chains, extreme numbers.
contract AchStopPriceAttackTest is StopSetup {
    IOrderMixin.Order internal order;
    bytes internal extension;

    function setUp() public {
        _deploy(18, 6);
        (order, extension) = _stopOrder(1e18, 1_700e6, _terms(1, 2_000e18, 3_000e6, 100));
    }

    /// @dev Whatever a feed answers, right or wrong, a valid order never sells for less than half of its stop price.
    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_NoFeedAnswerSellsBelowHalfOfTheStop(
        int256 sellAnswer,
        int256 buyAnswer,
        uint256 sellAt,
        uint256 buyAt,
        uint256 trigger,
        uint256 floorPart,
        uint256 part,
        bool withProfit
    ) public {
        trigger = bound(trigger, 1e15, 1e24);
        uint256 worth = trigger / 1e12; // one whole token, 6 decimals
        uint256 floor = Math.mulDiv(worth, bound(floorPart, 5_000, 10_000), 10_000, Math.Rounding.Ceil);
        if (floor > worth) floor = worth;
        part = bound(part, 1, 1e18);
        sellFeed.set(sellAnswer, bound(sellAt, 0, block.timestamp + 10));
        buyFeed.set(buyAnswer, bound(buyAt, 0, block.timestamp + 10));
        (IOrderMixin.Order memory o, bytes memory e) =
            _stopOrder(1e18, floor, _terms(1, trigger, withProfit ? worth * 2 : 0, 300));
        uint256 before = IERC20(buy).balanceOf(maker);
        (bool ok,) = _tryFill(o, e, part, true, 0);
        uint256 got = IERC20(buy).balanceOf(maker) - before;
        if (!ok) assertEq(got, 0);
        else assertGe(got * 1e18 * 2, part * worth, "half of the stop price");
    }

    /// @dev The largest and smallest valid numbers, with every number of decimals a pair may have: no overflow, and never
    ///      below the floor.
    /// forge-config: default.fuzz.runs = 3000
    function testFuzz_ExtremeButValidTerms(uint256 dSell, uint256 dBuy, uint256 making, uint256 trigger, uint256 answer, uint256 usdc)
        public
    {
        uint8 sellDecimals = uint8(bound(dSell, 0, 18));
        uint8 buyDecimals = uint8(bound(dBuy, 0, 9));
        _deploy(sellDecimals, buyDecimals);
        making = bound(making, 1, type(uint112).max);
        // The triggers at which this amount is worth 2 units to uint112: below and above, no floor would fit.
        uint256 scale = 10 ** sellDecimals * 1e18;
        uint256 least = Math.mulDiv(2, scale, making * 10 ** buyDecimals, Math.Rounding.Ceil);
        uint256 most = Math.min(Math.mulDiv(type(uint112).max - 2, scale, making * 10 ** buyDecimals), type(uint112).max);
        vm.assume(least <= most); // a dust amount that is worth nothing at any trigger
        trigger = bound(trigger, least, most);
        _price(bound(answer, 1, type(uint96).max - 1), bound(usdc, 1, 104_999_999));
        uint256 worth = Math.mulDiv(trigger * making, 10 ** buyDecimals, scale);
        bytes memory terms = _terms(1, trigger, worth + 1, 300);
        (IOrderMixin.Order memory o,) = _stopOrder(making, worth, terms);
        (AchStopPrice.Branch branch, uint256 net,) = stop.preview(o, making, terms);
        assertTrue(branch != AchStopPrice.Branch.None);
        assertGe(net, worth);
        (, uint256 half,) = stop.preview(o, making / 2, terms);
        assertGe(half * making, (making / 2) * worth);
    }

    /// @dev Splitting an order never saves a filler anything: every part is rounded up for the maker.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_SplittingNeverPaysLess(uint256 seed, uint256 price) public {
        _price(bound(price, 1_000 * ONE, 4_000 * ONE), ONE);
        uint256 snapshot = vm.snapshotState();
        (uint256 whole,) = _fill(order, extension, 1e18);
        vm.revertToState(snapshot);
        uint256 left = 1e18;
        uint256 total;
        for (uint256 i; i < 6 && left > 0; ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 amount = i == 5 ? left : bound(seed, 1, left);
            (uint256 net,) = _fill(order, extension, amount);
            total += net;
            left -= amount;
        }
        assertGe(total, whole);
    }

    /// @dev A signature for one chain is worth nothing on another, where the contract has the same address and other pairs.
    function test_AnotherChainRefusesTheSignature() public {
        (bytes32 r, bytes32 vs,) = _signOrderCompact(lop, order, MAKER_KEY);
        vm.chainId(5042);
        _expectBadSignature(r, vs);
    }

    function _expectBadSignature(bytes32 r, bytes32 vs) internal {
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, extension);
        vm.prank(filler);
        (bool ok, bytes memory why) =
            address(lop).call(abi.encodeCall(IOrderMixin.fillOrderArgs, (order, r, vs, 1e18, traits, args)));
        assertFalse(ok);
        assertEq(bytes4(why), IOrderMixin.BadSignature.selector);
    }

    /// @dev A feed is only ever read: one that writes makes the read fail, which switches the stop off.
    function test_AFeedCannotChangeAnything() public {
        AchStopPrice.Pair memory p = _pair(sell);
        ReentrantFeed feed = new ReentrantFeed();
        p.sellFeed = address(feed);
        vm.prank(TREASURY);
        uint256 id = stop.addPair(p);
        assertEq(uint256(stop.referencePrice(id).state), uint256(AchStopPrice.State.SellFeed));
        assertEq(feed.writes(), 0);
        (IOrderMixin.Order memory o, bytes memory e) = _stopOrder(1e18, 1_700e6, _terms(id, 2_000e18, 0, 100));
        _refused(o, e, 1e18, AchStopPrice.NotActive.selector);
    }

    /// @dev Two failures at once are still a failure, and the first one is the one that is named.
    function test_BothFeedsBroken() public {
        sellFeed.breakIt(MockFeed.Mode.BurnsGas);
        buyFeed.breakIt(MockFeed.Mode.Reverts);
        assertEq(uint256(stop.referencePrice(1).state), uint256(AchStopPrice.State.SellFeed));
        (uint256 net,) = _fill(order, extension, 1e18);
        assertEq(net, 3_000e6);
    }

    /// @dev Should Chainlink ever answer with other decimals: more of them switches stops off, fewer end at the floor.
    function test_AFeedThatChangesItsDecimals() public {
        sellFeed.set(1_995e18, block.timestamp);
        (uint256 net,) = _fill(order, extension, 0.5e18);
        assertEq(net, 1_500e6);
        sellFeed.set(1_995e6, block.timestamp);
        (net,) = _fill(order, extension, 0.5e18);
        assertEq(net, 850e6);
    }

    /// @dev It holds nothing and takes nothing.
    function test_TakesNoMoney() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(stop).call{value: 1}("");
        assertFalse(ok);
        (ok,) = address(stop).call{value: 1}(abi.encodeCall(AchStopPrice.pairCount, ()));
        assertFalse(ok);
    }

    /// @dev The id is two bytes in the terms, so the list ends where they do.
    function test_TheListEndsWhereTheIdsDo() public {
        // `_entries` is the third storage slot, after the owner and the next owner.
        assertEq(uint256(vm.load(address(stop), bytes32(uint256(2)))), stop.pairCount());
        vm.store(address(stop), bytes32(uint256(2)), bytes32(uint256(type(uint16).max) - 1));
        vm.startPrank(TREASURY);
        assertEq(stop.addPair(_pair(sell)), type(uint16).max);
        vm.expectRevert(AchStopPrice.BadPair.selector);
        stop.addPair(_pair(sell));
        vm.stopPrank();
    }
}

/// @notice Several orders of one maker, and everything others can do to them in any order. Each fill is checked against the
///         price worked out here from the rules in words, not from the contract.
contract StopAttackHandler is StopSetup {
    struct Signed {
        IOrderMixin.Order order;
        bytes extension;
        uint256 trigger;
        uint256 takeProfit;
        uint256 discount;
        uint256 sold;
        bool cancelled;
        bool waits;
    }

    Signed[] internal orders;
    IOrderMixin.Order internal entry;
    bytes internal entryExtension;
    uint256 public entryBought;
    uint256 public fills;
    uint256 public stopFills;
    uint256 public waitingFills;

    constructor() {
        _deploy(18, 6);
        StopToken(sell).mint(filler, type(uint112).max);
        StopToken(buy).mint(maker, 1e12);
        vm.prank(filler);
        IERC20(sell).approve(address(lop), type(uint256).max);
        vm.prank(maker);
        IERC20(buy).approve(address(lop), type(uint256).max);
        entryExtension = _extensionFor(address(0), "", "");
        entry = _orderOf(maker, buy, sell, 1_900e6, 1e18, entryExtension);
        _sign(5e18, 8_500e6, 2_000e18, 15_000e6, 100, "");
        _sign(3e18, 3_000e6, 2_000e18, 0, 0, "");
        _sign(1e18, 1_500e6, 1_800e18, 3_000e6, 300, _afterOrder(maker, lop.hashOrder(entry)));
    }

    function _sign(uint256 making, uint256 floor, uint256 trigger, uint256 tp, uint256 discount, bytes memory predicate)
        internal
    {
        bytes memory e = _extensionFor(address(stop), _terms(1, trigger, tp, discount), predicate);
        orders.push(Signed(_orderOf(maker, sell, buy, making, floor, e), e, trigger, tp, discount, 0, false, predicate.length > 0));
    }

    // ── What can happen ──────────────────────────────────────────────────────────

    function feeds(int256 sellAnswer, int256 buyAnswer, uint256 sellAge, uint256 buyAge, uint256 broken) external {
        broken %= 12;
        sellFeed.set(broken == 0 ? sellAnswer : int256(bound(uint256(sellAnswer), 500 * ONE, 4_000 * ONE)), block.timestamp - bound(sellAge, 0, 2_400));
        buyFeed.set(broken == 1 ? buyAnswer : int256(bound(uint256(buyAnswer), 90_000_000, 110_000_000)), block.timestamp - bound(buyAge, 0, 95_000));
        if (broken == 2) sellFeed.breakIt(MockFeed.Mode.Reverts);
        if (broken == 3) buyFeed.breakIt(MockFeed.Mode.BurnsGas);
        if (broken == 4) sellFeed.breakIt(MockFeed.Mode.Short);
    }

    function fill(uint256 which, uint256 amount, uint256 gasCap, bool nameTheBoughtAmount) external {
        Signed storage s = orders[which % orders.length];
        amount = bound(amount, 1, 6e18);
        uint256 cap = gasCap % 3 == 0 ? bound(gasCap, 60_000, 600_000) : 0;
        uint256 had = IERC20(sell).balanceOf(filler);
        uint256 before = IERC20(buy).balanceOf(maker);
        (bool ok,) = _tryFill(s.order, s.extension, amount, !nameTheBoughtAmount, cap);
        uint256 took = IERC20(sell).balanceOf(filler) - had;
        uint256 got = IERC20(buy).balanceOf(maker) - before;
        if (!ok) {
            require(took == 0 && got == 0, "a refused fill moved money");
            return;
        }
        ++fills;
        s.sold += took;
        require(!nameTheBoughtAmount, "the bought amount was named");
        require(!s.cancelled, "a cancelled order sold");
        require(!s.waits || entryBought == 1e18 || entryCancelled, "sold before its buy had filled");
        if (s.waits) ++waitingFills;
        (bool usable, uint256 sellPrice, uint256 buyPrice) = _now();
        uint256 floorPays = _up(took * s.order.takingAmount, s.order.makingAmount);
        require(got >= floorPays, "below the floor");
        bool on = usable && sellPrice * 1e18 <= s.trigger * buyPrice;
        uint256 profitPays = _up(took * s.takeProfit, s.order.makingAmount);
        if (on) {
            uint256 stopPays = _up(took * sellPrice * (10_000 - s.discount), buyPrice * 1e12 * 10_000);
            uint256 due = stopPays > floorPays ? stopPays : floorPays;
            // Too little gas for the feeds leaves the take-profit, which is more.
            require(_near(got, due) || (cap != 0 && s.takeProfit != 0 && _near(got, profitPays)), "not the price of the stop");
            ++stopFills;
        } else {
            require(s.takeProfit != 0, "a stop alone sold while it was off");
            require(_near(got, profitPays), "not the take-profit");
        }
    }

    bool public entryCancelled;

    function fillTheBuy(uint256 amount) external {
        uint256 before = IERC20(sell).balanceOf(maker);
        (bool ok,) = _tryFill(entry, entryExtension, bound(amount, 1e6, 1_900e6), true, 0);
        if (ok) entryBought += IERC20(sell).balanceOf(maker) - before;
        if (entryBought > 1e18) entryBought = 1e18; // each part is rounded up
    }

    function cancel(uint256 which) external {
        if (which % 5 != 0) return; // or nothing would be left to fill
        Signed storage s = orders[(which / 5) % orders.length];
        bytes32 hash = lop.hashOrder(s.order);
        vm.prank(maker);
        lop.cancelOrder(s.order.makerTraits, hash);
        s.cancelled = true;
    }

    /// @dev The owner adds the same tokens with a feed that lies.
    function hostilePair(uint256 answer) external {
        AchStopPrice.Pair memory p = _pair(sell);
        MockFeed liar = new MockFeed(8);
        liar.set(int256(bound(answer, 1, 1e8)), block.timestamp);
        p.sellFeed = address(liar);
        vm.prank(TREASURY);
        stop.addPair(p);
    }

    function wait_(uint256 time) external {
        vm.warp(block.timestamp + bound(time, 1, 2 hours));
    }

    // ── The rules in words ───────────────────────────────────────────────────────

    function _now() internal view returns (bool usable, uint256 a, uint256 b) {
        if (sellFeed.mode() != MockFeed.Mode.Normal || buyFeed.mode() != MockFeed.Mode.Normal) return (false, 0, 0);
        int256 x = sellFeed.answer();
        int256 y = buyFeed.answer();
        if (x <= 0 || y <= 0 || y >= 105_000_000 || x >= int256(uint256(type(uint96).max))) return (false, 0, 0);
        if (block.timestamp - sellFeed.updatedAt() > 1_800 || block.timestamp - buyFeed.updatedAt() > 90_000) return (false, 0, 0);
        return (true, uint256(x), uint256(y));
    }

    function _up(uint256 a, uint256 b) internal pure returns (uint256) {
        return (a + b - 1) / b;
    }

    /// @dev Rounding in the fee taker can leave the maker one unit more, never less.
    function _near(uint256 got, uint256 due) internal pure returns (bool) {
        return got == due || got == due + 1;
    }

    function count() external view returns (uint256) {
        return orders.length;
    }

    function soldOf(uint256 i) external view returns (uint256 sold, uint256 making) {
        return (orders[i].sold, orders[i].order.makingAmount);
    }

    function leftBehind() external view returns (uint256) {
        return IERC20(buy).balanceOf(feeTaker) + IERC20(sell).balanceOf(feeTaker) + IERC20(buy).balanceOf(address(stop))
            + IERC20(sell).balanceOf(address(stop));
    }
}

contract AchStopPriceAttackInvariantTest is StdInvariant, StopOrderTestHelper {
    StopAttackHandler internal handler;

    function setUp() public {
        handler = new StopAttackHandler();
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = StopAttackHandler.feeds.selector;
        selectors[1] = StopAttackHandler.fill.selector;
        selectors[2] = StopAttackHandler.fill.selector;
        selectors[3] = StopAttackHandler.fill.selector;
        selectors[4] = StopAttackHandler.fillTheBuy.selector;
        selectors[5] = StopAttackHandler.cancel.selector;
        selectors[6] = StopAttackHandler.hostilePair.selector;
        selectors[7] = StopAttackHandler.wait_.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }

    /// @dev The random runs mean something only if orders really fill in them, at their stops and after their buy too.
    function test_TheRandomStepsReallyFill() public {
        uint256 seed = 1;
        uint256 stops;
        uint256 waiting;
        for (uint256 run; run < 12; ++run) {
            handler = new StopAttackHandler();
            for (uint256 i; i < 60; ++i) {
                seed = uint256(keccak256(abi.encode(seed)));
                uint256 step = seed % 8;
                uint256 x = seed >> 8;
                if (step < 2) handler.feeds(int256(x >> 40), int256(x >> 90), x, x >> 50, x >> 100);
                else if (step < 5) handler.fill(x, bound(x, 1, 1e18), x >> 100, x % 9 == 0);
                else if (step == 5) handler.fillTheBuy(x);
                else if (step == 6) handler.hostilePair(x);
                else handler.wait_(x % 300);
            }
            stops += handler.stopFills();
            waiting += handler.waitingFills();
        }
        assertGt(stops, 20, "fills at a stop");
        assertGt(waiting, 5, "fills of the order that waited");
    }

    /// @dev The checks of every single fill are in the handler; a failed one reverts and fails the run.
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_EveryFillPaysWhatWasSigned() public view {
        for (uint256 i; i < handler.count(); ++i) {
            (uint256 sold, uint256 making) = handler.soldOf(i);
            assertLe(sold, making, "more sold than signed");
        }
        assertEq(handler.leftBehind(), 0, "money left in a contract");
    }
}
