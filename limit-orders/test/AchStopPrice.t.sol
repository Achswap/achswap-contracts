// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IWETH} from "@1inch/solidity-utils/contracts/interfaces/IWETH.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";

import {AchFeeTakerV2} from "../src/AchFeeTakerV2.sol";
import {AchLimitFiller} from "../src/AchLimitFiller.sol";
import {AchLimitOrderProtocol} from "../src/AchLimitOrderProtocol.sol";
import {AchStopPrice} from "../src/AchStopPrice.sol";
import {IAmountGetter} from "../src/vendor/1inch/interfaces/IAmountGetter.sol";
import {IOrderMixin} from "../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {MakerTraits} from "../src/vendor/1inch/libraries/MakerTraitsLib.sol";
import {TakerTraits} from "../src/vendor/1inch/libraries/TakerTraitsLib.sol";
import {ILop, MockFeed, StopOrderTestHelper} from "./helpers/StopOrderTestHelper.sol";

contract StopToken is ERC20 {
    uint8 private immutable _decimals;

    constructor(uint8 decimals_) ERC20("Token", "TKN") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract StopRouter {
    function swap(IERC20 tokenIn, uint256 amountIn, IERC20 tokenOut, uint256 amountOut) external {
        require(tokenIn.transferFrom(msg.sender, address(this), amountIn), "in");
        require(tokenOut.transfer(msg.sender, amountOut), "out");
    }
}

contract StopWallet {
    address private immutable _signer;

    constructor(address signer) {
        _signer = signer;
    }

    function approve(IERC20 token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        (bytes32 r, bytes32 s, uint8 v) = (bytes32(signature[:32]), bytes32(signature[32:64]), uint8(signature[64]));
        return ecrecover(hash, v, r, s) == _signer ? this.isValidSignature.selector : bytes4(0xffffffff);
    }
}

/// @notice AchStopPrice behind the real settlement protocol and fee taker, with feeds the tests control.
abstract contract StopSetup is StopOrderTestHelper {
    MockFeed internal sellFeed;
    MockFeed internal buyFeed;
    AchFeeTakerV2 internal fees;
    uint256 internal unit;
    uint256 internal constant ONE = 1e8; // a feed answer of 1 USD

    function _deploy(uint8 sellDecimals, uint8 buyDecimals) internal {
        vm.warp(1_800_000_000);
        lop = ILop(address(new AchLimitOrderProtocol(IWETH(makeAddr("weth")), TREASURY)));
        fees = new AchFeeTakerV2(address(lop), IERC20(address(0)), makeAddr("weth"), TREASURY, address(this), 10);
        feeTaker = address(fees);
        sell = address(new StopToken(sellDecimals));
        buy = address(new StopToken(buyDecimals));
        sellFeed = new MockFeed(8);
        buyFeed = new MockFeed(8);
        unit = 10 ** sellDecimals;
        AchStopPrice.Pair[] memory pairs = new AchStopPrice.Pair[](1);
        pairs[0] = _pair(sell);
        stop = new AchStopPrice(TREASURY, address(0), 0, pairs);
        _price(1_995 * ONE, ONE);
        _fund(maker);
        StopToken(buy).mint(filler, type(uint128).max);
        vm.prank(filler);
        IERC20(buy).approve(address(lop), type(uint256).max);
    }

    function _fund(address owner) internal {
        StopToken(sell).mint(owner, type(uint112).max);
        vm.prank(owner);
        IERC20(sell).approve(address(lop), type(uint256).max);
    }

    function _pair(address token) internal view returns (AchStopPrice.Pair memory) {
        return AchStopPrice.Pair(token, address(sellFeed), 1_800, buy, address(buyFeed), 90_000, 105_000_000);
    }

    function _price(uint256 sellAnswer, uint256 buyAnswer) internal {
        sellFeed.set(int256(sellAnswer), block.timestamp);
        buyFeed.set(int256(buyAnswer), block.timestamp);
    }
}

contract AchStopPriceTest is StopSetup {
    IOrderMixin.Order internal both; // TP 3,000, stop 2,000, floor 1,700, 1% discount
    bytes internal bothExtension;
    IOrderMixin.Order internal only; // the same without a take-profit
    bytes internal onlyExtension;

    function setUp() public {
        _deploy(18, 6);
        (both, bothExtension) = _stopOrder(1e18, 1_700e6, _terms(1, 2_000e18, 3_000e6, 100));
        (only, onlyExtension) = _stopOrder(1e18, 1_700e6, _terms(1, 2_000e18, 0, 100));
    }

    // ── What the maker receives ──────────────────────────────────────────────────

    function test_ExampleTable() public {
        uint256[6] memory price = [uint256(3_100), 2_010, 2_000, 1_995, 1_717, 1_600];
        uint256[6] memory net = [uint256(3_000e6), 3_000e6, 1_980e6, 1_975_050_000, 1_700e6, 1_700e6];
        for (uint256 i; i < price.length; ++i) {
            _price(price[i] * ONE, ONE);
            uint256 before = vm.snapshotState();
            (uint256 got, uint256 paid) = _fill(both, bothExtension, 1e18);
            assertEq(got, net[i], "net");
            assertEq(paid, (net[i] * 100_010 + 99_999) / 100_000, "gross");
            vm.revertToState(before);
            if (i < 2) {
                _refused(only, onlyExtension, 1e18, AchStopPrice.NotActive.selector);
            } else {
                (got,) = _fill(only, onlyExtension, 1e18);
                assertEq(got, net[i], "stop only");
            }
            vm.revertToState(before);
        }
    }

    function test_TriggerIsExact() public {
        _price(2_000 * ONE + 1, ONE);
        _refused(only, onlyExtension, 1e18, AchStopPrice.NotActive.selector);
        _price(2_000 * ONE, ONE);
        (uint256 net,) = _fill(only, onlyExtension, 1e18);
        assertEq(net, 1_980e6);
    }

    function test_UsdcHasItsOwnPrice() public {
        _price(1_995 * ONE, 99_000_000); // about 2,015.15 USDC per token: the stop is off
        (uint256 net,) = _fill(both, bothExtension, 1e18);
        assertEq(net, 3_000e6);
    }

    function test_PartialFillsAtBothPrices() public {
        _price(3_001 * ONE, ONE);
        (uint256 first,) = _fill(both, bothExtension, 0.4e18);
        assertEq(first, 1_200e6);
        _price(1_995 * ONE, ONE);
        (uint256 second,) = _fill(both, bothExtension, 1e18); // asks for more than is left
        assertEq(second, 1_185_030_000);
        _refusedAfterFull(both, bothExtension);
        assertEq(IERC20(buy).balanceOf(feeTaker), 0, "nothing stays in the fee taker");
    }

    function _refusedAfterFull(IOrderMixin.Order memory order, bytes memory extension) internal {
        (bool ok,) = _tryFill(order, extension, 1, true, 0);
        assertFalse(ok);
    }

    function test_RecoveredPriceSwitchesTheStopOff() public {
        _price(1_995 * ONE, ONE);
        (AchStopPrice.Branch branch,,) = stop.preview(only, 1e18, _terms(1, 2_000e18, 0, 100));
        assertEq(uint256(branch), uint256(AchStopPrice.Branch.Stop));
        _price(2_010 * ONE, ONE);
        _refused(only, onlyExtension, 1e18, AchStopPrice.NotActive.selector);
    }

    function test_NamingTheBoughtAmountIsRefused() public {
        (bool ok, bytes memory why) = _tryFill(both, bothExtension, 1_900e6, false, 0);
        assertFalse(ok);
        assertEq(bytes4(why), AchStopPrice.SellAmountOnly.selector);
    }

    function test_Preview() public {
        bytes memory terms = _terms(1, 2_000e18, 3_000e6, 100);
        _price(1_600 * ONE, ONE);
        (AchStopPrice.Branch branch, uint256 net, AchStopPrice.State state) = stop.preview(both, 1e18, terms);
        assertEq(uint256(branch), uint256(AchStopPrice.Branch.Floor));
        assertEq(net, 1_700e6);
        _price(2_500 * ONE, ONE);
        (branch, net, state) = stop.preview(both, 0.5e18, terms);
        assertEq(uint256(branch), uint256(AchStopPrice.Branch.TakeProfit));
        assertEq(net, 1_500e6);
        (branch, net, state) = stop.preview(only, 1e18, _terms(1, 2_000e18, 0, 100));
        assertEq(uint256(branch), 0);
        assertEq(net, 0);
        assertEq(uint256(state), 0);
    }

    /// @dev What a keeper reads with `eth_call` on the deployed fee taker before it fills.
    function test_GrossQuoteOnTheFeeTaker() public view {
        bytes memory data = abi.encodePacked(_feeBytes(), address(stop), _terms(1, 2_000e18, 3_000e6, 100));
        assertEq(
            IAmountGetter(feeTaker).getTakingAmount(both, bothExtension, bytes32(0), filler, 1e18, 1e18, data),
            1_975_247_505
        );
    }

    // ── Broken feeds ─────────────────────────────────────────────────────────────

    function _expectUnavailable(AchStopPrice.State state) internal {
        assertEq(uint256(stop.referencePrice(1).state), uint256(state), "state");
        uint256 before = vm.snapshotState();
        (uint256 net,) = _fill(both, bothExtension, 1e18);
        assertEq(net, 3_000e6, "the take-profit still works");
        vm.revertToState(before);
        _refused(only, onlyExtension, 1e18, AchStopPrice.NotActive.selector);
        _price(1_995 * ONE, ONE);
    }

    function test_BrokenFeedsNeverSwitchAStopOn() public {
        for (uint256 i; i < 2; ++i) {
            MockFeed feed = i == 0 ? sellFeed : buyFeed;
            AchStopPrice.State state = i == 0 ? AchStopPrice.State.SellFeed : AchStopPrice.State.BuyFeed;
            uint256 maxAge = i == 0 ? 1_800 : 90_000;
            feed.set(1, block.timestamp - maxAge - 1);
            _expectUnavailable(state);
            feed.set(1, block.timestamp + 1);
            _expectUnavailable(state);
            feed.set(1, 0);
            _expectUnavailable(state);
            feed.set(0, block.timestamp);
            _expectUnavailable(state);
            feed.set(-1, block.timestamp);
            _expectUnavailable(state);
            feed.breakIt(MockFeed.Mode.Reverts);
            _expectUnavailable(state);
            feed.breakIt(MockFeed.Mode.RevertsWithAnswer);
            _expectUnavailable(state);
            feed.breakIt(MockFeed.Mode.Short);
            _expectUnavailable(state);
            feed.breakIt(MockFeed.Mode.BurnsGas);
            _expectUnavailable(state);
        }
        buyFeed.set(105_000_000, block.timestamp);
        _expectUnavailable(AchStopPrice.State.BuyFeed);
        sellFeed.set(int256(uint256(type(uint96).max)), block.timestamp);
        _expectUnavailable(AchStopPrice.State.SellFeed);
    }

    function test_AgesAndCapAreInclusive() public {
        sellFeed.set(int256(1_995 * ONE), block.timestamp - 1_800);
        buyFeed.set(int256(ONE), block.timestamp - 90_000);
        assertEq(uint256(stop.referencePrice(1).state), 0);
        buyFeed.set(104_999_999, block.timestamp);
        assertEq(uint256(stop.referencePrice(1).state), 0);
    }

    /// @dev Also when a pair allows an age longer than the time since 1970, an answer without a time is no answer.
    function test_AnAnswerWithoutATimeIsNone() public {
        AchStopPrice.Pair memory p = _pair(sell);
        p.sellMaxAge = type(uint32).max;
        vm.prank(TREASURY);
        uint256 id = stop.addPair(p);
        sellFeed.set(int256(1_995 * ONE), 0);
        assertEq(uint256(stop.referencePrice(id).state), uint256(AchStopPrice.State.SellFeed));
        sellFeed.set(int256(1_995 * ONE), 1);
        assertEq(uint256(stop.referencePrice(id).state), 0);
    }

    function test_HugeAnswerIsNotCopied() public {
        sellFeed.breakIt(MockFeed.Mode.HugeAnswer);
        uint256 before = gasleft();
        AchStopPrice.State state = stop.referencePrice(1).state; // all zeros
        assertLt(before - gasleft(), 130_000, "paid for the copy");
        assertEq(uint256(state), uint256(AchStopPrice.State.SellFeed));
    }

    /// @dev The age counts from the answer (`updatedAt`), not from the start of its round.
    function test_TheAgeIsTheAnswers() public {
        sellFeed.setTimes(block.timestamp, block.timestamp - 1_801);
        assertEq(uint256(stop.referencePrice(1).state), uint256(AchStopPrice.State.SellFeed));
        sellFeed.setTimes(block.timestamp - 1_801, block.timestamp);
        AchStopPrice.Reference memory ref = stop.referencePrice(1);
        assertEq(uint256(ref.state), 0);
        assertEq(ref.sellUpdatedAt, block.timestamp);
    }

    function test_Sequencer() public {
        MockFeed sequencer = new MockFeed(0);
        AchStopPrice.Pair[] memory pairs = new AchStopPrice.Pair[](1);
        pairs[0] = _pair(sell);
        stop = new AchStopPrice(TREASURY, address(sequencer), 3_600, pairs);
        (both, bothExtension) = _stopOrder(1e18, 1_700e6, _terms(1, 2_000e18, 3_000e6, 100));
        (only, onlyExtension) = _stopOrder(1e18, 1_700e6, _terms(1, 2_000e18, 0, 100));

        sequencer.set(1, block.timestamp - 10_000);
        _expectUnavailable(AchStopPrice.State.SequencerDown);
        sequencer.set(0, 0);
        _expectUnavailable(AchStopPrice.State.SequencerDown);
        sequencer.set(0, block.timestamp + 1);
        _expectUnavailable(AchStopPrice.State.SequencerDown);
        sequencer.breakIt(MockFeed.Mode.Reverts);
        _expectUnavailable(AchStopPrice.State.SequencerDown);
        sequencer.set(0, block.timestamp - 3_600);
        _expectUnavailable(AchStopPrice.State.SequencerWait);
        sequencer.set(0, block.timestamp - 3_601);
        assertEq(uint256(stop.referencePrice(1).state), 0);
        assertEq(stop.referencePrice(1).sequencerStartedAt, block.timestamp - 3_601);
        (uint256 net,) = _fill(both, bothExtension, 1e18);
        assertEq(net, 1_975_050_000);
    }

    /// @dev A filler who starves the feed read of gas gets the take-profit price or nothing, never a lower one.
    function test_NoGasLimitGivesALowerPrice() public {
        uint256 before = vm.snapshotState();
        uint256 atStop;
        for (uint256 cap = 60_000; cap <= 420_000; cap += 1_000) {
            uint256 held = IERC20(buy).balanceOf(maker);
            (bool ok,) = _tryFill(both, bothExtension, 1e18, true, cap);
            uint256 got = IERC20(buy).balanceOf(maker) - held;
            assertTrue(!ok || got == 1_975_050_000 || got == 3_000e6, "another price");
            if (ok && got == 1_975_050_000) ++atStop;
            vm.revertToState(before);
        }
        assertGt(atStop, 0);
    }

    // ── A real crash ─────────────────────────────────────────────────────────────

    /// @dev Every update Chainlink sent for ETH/USD on 4 December 2026 from 22:25 to 22:55 UTC.
    function test_ReplayOf4DecemberOnBase() public {
        uint256[26] memory afterStart = [
            uint256(0), 240, 421, 452, 480, 513, 571, 661, 751, 781, 810, 841, 871, 900, 961, 990, 1021, 1051,
            1080, 1110, 1140, 1170, 1200, 1230, 1261, 1290
        ];
        uint256[26] memory answers = [
            uint256(150_078_000_000), 149_667_606_827, 149_134_845_544, 149_439_527_428, 148_967_000_000,
            147_780_595_219, 148_153_255_677, 147_833_000_000, 146_876_399_664, 146_446_143_384, 145_480_252_897,
            145_174_859_432, 143_328_928_054, 139_865_864_485, 140_168_620_000, 136_150_000_000, 137_061_330_000,
            138_218_210_000, 139_640_531_728, 140_755_513_950, 141_103_744_486, 141_626_522_957, 140_291_000_000,
            139_947_000_000, 140_206_659_720, 141_090_702_506
        ];
        uint256[2][] memory updates = new uint256[2][](26);
        for (uint256 i; i < 26; ++i) {
            updates[i] = [1_796_423_551 + afterStart[i], answers[i]];
        }
        _replay(updates, 1_500, 149_667_606_827);
        _replay(updates, 1_425, 139_865_864_485);
        _replay(updates, 1_395, 136_150_000_000);
    }

    function test_ReplayOf4DecemberOnArc() public {
        uint256[14] memory afterStart = [
            uint256(0), 90, 332, 390, 451, 481, 571, 600, 631, 661, 721, 811, 840, 871
        ];
        uint256[14] memory answers = [
            uint256(149_172_380_000), 147_786_000_000, 146_918_382_803, 145_489_000_000, 142_404_014_779,
            140_481_396_938, 135_930_000_000, 137_350_540_000, 138_690_000_000, 139_639_840_609, 140_784_000_000,
            139_293_000_000, 140_057_000_000, 140_945_213_270
        ];
        uint256[2][] memory updates = new uint256[2][](14);
        for (uint256 i; i < 14; ++i) {
            updates[i] = [1_796_423_973 + afterStart[i], answers[i]];
        }
        _replay(updates, 1_500, 149_172_380_000);
        _replay(updates, 1_425, 142_404_014_779);
        _replay(updates, 1_395, 135_930_000_000);
    }

    /// @dev Turns on at the first update at or below the stop, pays that update less the discount, and is off above it.
    function _replay(uint256[2][] memory updates, uint256 trigger, uint256 firstBelow) internal {
        bool seen;
        for (uint256 i; i < updates.length; ++i) {
            vm.warp(updates[i][0]);
            uint256 answer = updates[i][1];
            _price(answer, ONE);
            (IOrderMixin.Order memory order, bytes memory extension) =
                _stopOrder(1e18, trigger * 85e4, _terms(1, trigger * 1e18, 0, 50));
            if (answer > trigger * ONE) {
                _refused(order, extension, 1e18, AchStopPrice.NotActive.selector);
                continue;
            }
            if (!seen) assertEq(answer, firstBelow, "first update at or below the stop");
            seen = true;
            (uint256 net,) = _fill(order, extension, 1e18);
            uint256 want = (answer * 9_950 + 1e6 - 1) / 1e6;
            assertTrue(net == want || net == want + 1, "that update less 0.5%");
        }
        assertTrue(seen);
    }

    // ── Terms ────────────────────────────────────────────────────────────────────

    function _bad(uint256 making, uint256 floor, bytes memory terms) internal {
        (IOrderMixin.Order memory order, bytes memory extension) = _stopOrder(making, floor, terms);
        _refused(order, extension, making, AchStopPrice.BadTerms.selector);
    }

    function test_BadTerms() public {
        _bad(1e18, 1_700e6, _terms(0, 2_000e18, 0, 100));
        _bad(1e18, 1_700e6, _terms(2, 2_000e18, 0, 100));
        _bad(1e18, 1_700e6, _terms(1, 0, 0, 100));
        _bad(1e18, 1_700e6, _terms(1, 2_000e18, 0, 301));
        _bad(1e18, 2_000e6 + 1, _terms(1, 2_000e18, 0, 100)); // a floor above the trigger
        _bad(1e18, 1_000e6 - 1, _terms(1, 2_000e18, 0, 100)); // a floor under half of the trigger
        _bad(1e18, 1, _terms(1, 2_000e18, 3_000e6, 100));
        _bad(1e18, 1_700e6, _terms(1, 2_000e18, 2_000e6, 100)); // a take-profit at the trigger
        _bad(uint256(type(uint112).max) + 1, 1_700e6, _terms(1, 2_000e18, 0, 100));
        bytes memory good = _terms(1, 2_000e18, 0, 100);
        _bad(1e18, 1_700e6, bytes.concat(good, hex"00"));
        bytes memory version = good;
        version[0] = 0x02;
        _bad(1e18, 1_700e6, version);
        (IOrderMixin.Order memory order, bytes memory extension) = _stopOrder(1e18, 2_000e6, _terms(1, 2_000e18, 0, 300));
        (uint256 net,) = _fill(order, extension, 1e18); // a floor at the trigger is allowed
        assertEq(net, 2_000e6);
        _price(1, ONE); // a feed that says the token is worth nothing
        (order, extension) = _stopOrder(1e18, 1_000e6, _terms(1, 2_000e18, 0, 100));
        (net,) = _fill(order, extension, 1e18); // half of the trigger is the lowest floor
        assertEq(net, 1_000e6);
    }

    /// @dev Amounts above uint112 whose floor would fit, and nothing sold or paid at all.
    function test_AmountsOutOfRange() public {
        uint256 big = uint256(type(uint112).max) + 1;
        _bad(big, big * 1_700 / 1e12, _terms(1, 2_000e18, 0, 100));
        uint256 trigger = 1e33; // 1e33 tokens at 1e15 are worth 1e54: far above uint112
        bytes memory terms = _terms(1, trigger, 0, 100);
        (IOrderMixin.Order memory order,) = _stopOrder(1e33, 9e35, terms);
        vm.expectRevert(AchStopPrice.BadTerms.selector);
        stop.preview(order, 1, terms);
        _deploy(0, 0); // whole tokens only: the one case where nothing else refuses a floor of 0
        terms = _terms(1, 1, 0, 0);
        (order,) = _stopOrder(1, 0, terms);
        vm.expectRevert(AchStopPrice.BadTerms.selector);
        stop.preview(order, 1, terms);
    }

    function test_TheOrdersTokensMustBeThePairs() public {
        bytes memory terms = _terms(1, 2_000e18, 0, 100);
        IOrderMixin.Order memory order = _orderOf(maker, sell, address(new StopToken(6)), 1e18, 1_700e6, "");
        vm.expectRevert(AchStopPrice.BadTerms.selector);
        stop.preview(order, 1e18, terms);
        order = _orderOf(maker, address(new StopToken(18)), buy, 1e18, 1_700e6, "");
        vm.expectRevert(AchStopPrice.BadTerms.selector);
        stop.preview(order, 1e18, terms);
    }

    function test_ShorterTermsAreRefused() public {
        bytes memory cut = _terms(1, 2_000e18, 0, 100);
        assembly {
            mstore(cut, 32)
        }
        _bad(1e18, 1_700e6, cut);
    }

    function test_TokensOfAnotherPair() public {
        AchStopPrice.Pair memory other = _pair(address(new StopToken(18)));
        vm.prank(TREASURY);
        assertEq(stop.addPair(other), 2);
        _bad(1e18, 1_700e6, _terms(2, 2_000e18, 0, 100));
    }

    // ── The list ─────────────────────────────────────────────────────────────────

    function test_OnlyTheOwnerAddsAndNothingChangesASignedOrder() public {
        AchStopPrice.Pair memory again = _pair(sell);
        again.sellFeed = address(new MockFeed(8));
        vm.prank(filler);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, filler));
        stop.addPair(again);

        uint256 before = vm.snapshotState();
        (uint256 net,) = _fill(both, bothExtension, 1e18);
        vm.revertToState(before);
        AchStopPrice.Pair memory other = _pair(address(new StopToken(8)));
        vm.startPrank(TREASURY);
        assertEq(stop.addPair(again), 2);
        assertEq(stop.addPair(other), 3);
        vm.expectRevert(AchStopPrice.RenounceOwnershipDisabled.selector);
        stop.renounceOwnership();
        stop.transferOwnership(maker);
        vm.stopPrank();
        assertEq(stop.owner(), TREASURY, "two steps");
        assertEq(stop.pairCount(), 3);
        assertEq(stop.pair(1).sellFeed, address(sellFeed));
        assertEq(stop.pair(2).sellFeed, again.sellFeed);
        (uint256 later,) = _fill(both, bothExtension, 1e18);
        assertEq(later, net, "the signed order pays the same");
    }

    function test_BadPairs() public {
        AchStopPrice.Pair memory p = _pair(sell);
        vm.startPrank(TREASURY);
        p.buyToken = sell;
        _badPair(p);
        p = _pair(sell);
        p.sellMaxAge = 0;
        _badPair(p);
        p = _pair(sell);
        p.buyMaxAge = 0;
        _badPair(p);
        p = _pair(sell);
        p.buyAnswerCap = 0;
        _badPair(p);
        p = _pair(buy); // the same token twice, with decimals that would do
        _badPair(p);
        p = _pair(address(new StopToken(19)));
        _badPair(p);
        p = _pair(sell);
        p.buyToken = address(new StopToken(10));
        _badPair(p);
        p = _pair(sell);
        p.sellFeed = address(new MockFeed(18));
        _badPair(p);
        p = _pair(sell);
        p.sellFeed = makeAddr("no code");
        vm.expectRevert();
        stop.addPair(p);
        p = _pair(makeAddr("no code either"));
        vm.expectRevert();
        stop.addPair(p);
        assertEq(stop.pairCount(), 1);
        vm.stopPrank();
        vm.expectRevert(AchStopPrice.BadTerms.selector);
        stop.pair(0);
        vm.expectRevert(AchStopPrice.BadTerms.selector);
        stop.referencePrice(2);
    }

    function _badPair(AchStopPrice.Pair memory p) internal {
        vm.expectRevert(AchStopPrice.BadPair.selector);
        stop.addPair(p);
    }

    /// @dev Outside of the test itself: a deployment that reverts here would end the test as passed.
    function deployStop(address owner, address sequencer, AchStopPrice.Pair[] memory pairs) external returns (AchStopPrice) {
        return new AchStopPrice(owner, sequencer, 3_600, pairs);
    }

    function test_Constructor() public {
        AchStopPrice.Pair[] memory none = new AchStopPrice.Pair[](0);
        AchStopPrice.Pair[] memory one = new AchStopPrice.Pair[](1);
        one[0] = _pair(sell);
        address sequencer = address(new MockFeed(0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        this.deployStop(address(0), address(0), none);
        vm.expectRevert(AchStopPrice.BadPair.selector);
        this.deployStop(TREASURY, makeAddr("no code"), none);
        AchStopPrice made = this.deployStop(TREASURY, address(0), one);
        assertEq(made.pairCount(), 1);
        one[0].sellMaxAge = 0;
        vm.expectRevert(AchStopPrice.BadPair.selector);
        this.deployStop(TREASURY, address(0), one);
        vm.chainId(8453);
        vm.expectRevert(AchStopPrice.BadPair.selector);
        this.deployStop(TREASURY, address(0), none);
        made = this.deployStop(TREASURY, sequencer, none);
        assertEq(made.SEQUENCER_FEED(), sequencer);
        assertEq(made.SEQUENCER_WAIT(), 3_600);
        assertEq(made.owner(), TREASURY);
    }

    // ── Cancelling, contract makers and the keeper's filler ──────────────────────

    function test_CancelledExpiredOrBulkCancelled() public {
        _fill(both, bothExtension, 0.25e18);
        uint256 before = vm.snapshotState();
        vm.prank(maker);
        lop.increaseEpoch(0);
        _refused(both, bothExtension, 1e18, IOrderMixin.WrongSeriesNonce.selector);
        vm.revertToState(before);
        bytes32 hash = lop.hashOrder(both);
        vm.prank(maker);
        lop.cancelOrder(both.makerTraits, hash);
        (bool ok,) = _tryFill(both, bothExtension, 1e18, true, 0);
        assertFalse(ok, "cancelled");
        vm.revertToState(before);
        vm.warp(block.timestamp + 31 days);
        _price(1_995 * ONE, ONE);
        _refused(both, bothExtension, 1e18, IOrderMixin.OrderExpired.selector);
    }

    function _keeper() internal returns (AchLimitFiller helper, StopRouter router) {
        router = new StopRouter();
        address[] memory keepers = new address[](1);
        keepers[0] = filler;
        helper = new AchLimitFiller(address(lop), address(router), makeAddr("kyber"), keepers, address(0), TREASURY);
        StopToken(buy).mint(address(router), 1_000_000e6);
    }

    function test_FillThroughAchLimitFiller() public {
        (AchLimitFiller helper, StopRouter router) = _keeper();
        (bytes32 r, bytes32 vs,) = _signOrderCompact(lop, both, MAKER_KEY);
        AchLimitFiller.FillParams memory p = AchLimitFiller.FillParams({
            order: both,
            r: r,
            vs: vs,
            amount: 1e18,
            isMakingAmount: true,
            skipMakerPermit: true,
            threshold: 1_975_247_505,
            extension: bothExtension,
            swapTarget: address(router),
            swapCalldata: abi.encodeCall(StopRouter.swap, (IERC20(sell), 1e18, IERC20(buy), 1_995e6)),
            minSurplus: 1e6,
            surplusRecipient: filler
        });
        uint256 before = vm.snapshotState();
        vm.prank(filler);
        (, uint256 taking,, uint256 surplus) = helper.fillOrder(p);
        assertEq(IERC20(buy).balanceOf(maker), 1_975_050_000);
        assertEq(taking, 1_975_247_505);
        assertEq(surplus, 1_995e6 - 1_975_247_505);
        assertEq(IERC20(buy).balanceOf(address(helper)), 0);
        // The price recovers between the quote and the fill: the threshold stops it.
        vm.revertToState(before);
        _price(2_010 * ONE, ONE);
        vm.prank(filler);
        vm.expectRevert(IOrderMixin.TakingAmountTooHigh.selector);
        helper.fillOrder(p);
    }

    function test_ContractMaker() public {
        StopWallet wallet = new StopWallet(maker);
        _fund(address(wallet));
        wallet.approve(IERC20(sell), address(lop));
        IOrderMixin.Order memory order = _orderOf(address(wallet), sell, buy, 1e18, 1_700e6, bothExtension);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(MAKER_KEY, lop.hashOrder(order));
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, bothExtension);
        vm.prank(filler);
        lop.fillContractOrderArgs(order, abi.encodePacked(r, s, v), 1e18, traits, args);
        assertEq(IERC20(buy).balanceOf(address(wallet)), 1_975_050_000);
    }

    // ── A take-profit or stop-loss attached to a buy order ───────────────────────

    /// @dev Buys 1 token for 1,900, then sells it at 3,000 or at the stop. The second order is signed with the first.
    function test_AttachedOrderWaitsForItsBuy() public {
        bytes memory buyExtension = _extensionFor(address(0), "", "");
        IOrderMixin.Order memory entry = _orderOf(maker, buy, sell, 1_900e6, 1e18, buyExtension);
        StopToken(buy).mint(maker, 1_900e6);
        StopToken(sell).mint(filler, 2e18);
        vm.prank(maker);
        IERC20(buy).approve(address(lop), type(uint256).max);
        vm.prank(filler);
        IERC20(sell).approve(address(lop), type(uint256).max);
        bytes memory extension =
            _extensionFor(address(stop), _terms(1, 1_800e18, 3_000e6, 100), _afterOrder(maker, lop.hashOrder(entry)));
        IOrderMixin.Order memory exit = _orderOf(maker, sell, buy, 1e18, 1_500e6, extension);

        _price(1_700 * ONE, ONE); // below the stop already, and the maker holds other tokens
        _refused(exit, extension, 1e18, IOrderMixin.PredicateIsNotTrue.selector);
        _fill(entry, buyExtension, 1_000e6);
        _refused(exit, extension, 1e18, IOrderMixin.PredicateIsNotTrue.selector);
        _fill(entry, buyExtension, 900e6);
        (uint256 net,) = _fill(exit, extension, 1e18);
        assertEq(net, 1_683e6);
    }

    function test_CancellingBothInOneTransaction() public {
        bytes memory extension = _extensionFor(address(0), "", "");
        IOrderMixin.Order memory entry = _orderOf(maker, buy, sell, 1_900e6, 1e18, extension);
        bytes memory exitExtension =
            _extensionFor(address(0), "", _afterOrder(maker, lop.hashOrder(entry)));
        IOrderMixin.Order memory exit = _orderOf(maker, sell, buy, 1e18, 3_000e6, exitExtension);
        MakerTraits[] memory traits = new MakerTraits[](2);
        bytes32[] memory hashes = new bytes32[](2);
        (traits[0], traits[1]) = (entry.makerTraits, exit.makerTraits);
        (hashes[0], hashes[1]) = (lop.hashOrder(entry), lop.hashOrder(exit));
        vm.prank(maker);
        lop.cancelOrders(traits, hashes);
        (bool ok,) = _tryFill(exit, exitExtension, 1e18, true, 0);
        assertFalse(ok);
    }

    // ── The encoding the app uses ────────────────────────────────────────────────

    function test_EncodingVectors() public {
        feeTaker = 0x00000000c937a3d8ae5260F563C043f336612407;
        bytes memory terms = _terms(1, 2_000e18, 3_000e6, 100);
        assertEq(terms, hex"01000100000000006c6b935b8bbd40000000000000000000000000b2d05e000064");
        bytes memory extension = _extensionFor(0x1111111111111111111111111111111111111111, terms, "");
        assertEq(extension.length, 260);
        assertEq(keccak256(extension), 0xb20894e732bb2401efb5e6ab6c568e0332731ce20c0d8750f1b3a5c8cdc0c5f3);
        bytes memory predicate = _afterOrder(0x2222222222222222222222222222222222222222, bytes32(uint256(1)));
        assertEq(predicate.length, 196);
    }
}

/// @notice Amounts, prices, decimals and fees at random: never below the signed price, never more than one order's tokens.
contract AchStopPriceFuzzTest is StopSetup {
    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_PayoutIsExact(
        uint256 decimalsSeed,
        uint256 making,
        uint256 trigger,
        uint256 price,
        uint256 usdc,
        uint256 discount,
        uint256 part,
        uint256 fee
    ) public {
        uint8 sellDecimals = [6, 8, 18][decimalsSeed % 3];
        _deploy(sellDecimals, 6);
        making = bound(making, unit / 1_000, unit * 1e6);
        trigger = bound(trigger, 1e14, 1e24); // 0.0001 to 1,000,000 per token
        price = bound(price, 1e4, 1e14);
        usdc = bound(usdc, 90_000_000, 104_999_999);
        discount = bound(discount, 0, 300);
        fee = bound(fee, 0, 500);
        uint256 atTrigger = making * trigger / 1e18 * 1e6 / unit;
        vm.assume(atTrigger > 100 && atTrigger < type(uint112).max / 4);
        uint256 floor = atTrigger * 85 / 100;
        uint256 takeProfit = atTrigger * 3 / 2 + 10;
        part = bound(part, 1, making);
        if (fee < 10) fees.decreaseFee(uint16(fee));

        (IOrderMixin.Order memory order, bytes memory extension) =
            _stopOrder(making, floor, _terms(1, trigger, takeProfit, discount));
        _price(price, usdc);
        bool on = price * 1e18 <= trigger * usdc;
        for (uint256 i; i < 2; ++i) {
            uint256 amount = i == 0 ? part : making - part;
            if (amount == 0) break;
            uint256 want = on
                ? _max(
                    _ceil(amount * price * 1e6 * (10_000 - discount), usdc * unit * 10_000),
                    _ceil(amount * floor, making)
                )
                : _ceil(amount * takeProfit, making);
            uint256 before = IERC20(buy).balanceOf(maker);
            _fill(order, extension, amount);
            uint256 got = IERC20(buy).balanceOf(maker) - before;
            // Rounding in the fee taker can leave the maker one unit more, never less.
            assertGe(got, want, "net");
            assertLe(got, want + 1, "net");
            assertGe(got * making, amount * floor, "never below the floor");
        }
        assertEq(IERC20(sell).balanceOf(filler), making, "exactly one order sold");
        assertEq(IERC20(buy).balanceOf(feeTaker), 0);
    }

    function _ceil(uint256 a, uint256 b) internal pure returns (uint256) {
        return (a + b - 1) / b;
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }

    /// @dev Whatever is signed, the getter answers BadTerms or a price at or above the floor; it never panics.
    function testFuzz_AnyTermsNeverOverflow(uint112 trigger, uint112 tp, uint16 discount, uint112 making, uint112 floor, uint96 answer)
        public
    {
        _deploy(18, 6);
        _price(uint256(answer), ONE);
        bytes memory terms = _terms(1, trigger, tp, discount);
        (IOrderMixin.Order memory order,) = _stopOrder(making, floor, terms);
        try stop.preview(order, making, terms) returns (AchStopPrice.Branch branch, uint256 net, AchStopPrice.State) {
            if (branch != AchStopPrice.Branch.None) assertGe(net, floor);
        } catch (bytes memory why) {
            assertEq(bytes4(why), AchStopPrice.BadTerms.selector);
        }
    }
}

/// @notice Random fills, price moves, new pairs and fee changes against one signed order.
contract StopHandler is StopSetup {
    IOrderMixin.Order internal order;
    bytes internal extension;
    uint256 public sold;
    uint256 public owedAtLeast;

    constructor() {
        _deploy(18, 6);
        (order, extension) = _stopOrder(10e18, 17_000e6, _terms(1, 2_000e18, 30_000e6, 100));
    }

    function movePrice(uint256 price, uint256 usdc, uint256 age) external {
        sellFeed.set(int256(bound(price, 0, 4_000 * ONE)), block.timestamp - bound(age, 0, 3_000));
        buyFeed.set(int256(bound(usdc, 95_000_000, 106_000_000)), block.timestamp);
    }

    function fill(uint256 amount) external {
        amount = bound(amount, 1, 4e18);
        uint256 had = IERC20(sell).balanceOf(filler);
        uint256 before = IERC20(buy).balanceOf(maker);
        (bool ok,) = _tryFill(order, extension, amount, true, 0);
        if (!ok) return;
        uint256 took = IERC20(sell).balanceOf(filler) - had;
        sold += took;
        owedAtLeast += took * 17_000e6 / 10e18;
        require(IERC20(buy).balanceOf(maker) - before >= took * 17_000e6 / 10e18, "below the floor");
    }

    function addPair(uint256 maxAge) external {
        AchStopPrice.Pair memory p = _pair(sell);
        p.sellMaxAge = uint32(bound(maxAge, 1, 1e6));
        vm.prank(TREASURY);
        stop.addPair(p);
    }

    function lowerFee() external {
        if (fees.protocolFee1e5() > 0) fees.decreaseFee(fees.protocolFee1e5() - 1);
    }

    function received() external view returns (uint256) {
        return IERC20(buy).balanceOf(maker);
    }

    function leftInFeeTaker() external view returns (uint256) {
        return IERC20(buy).balanceOf(feeTaker);
    }

    function firstEntry() external view returns (AchStopPrice.Entry memory) {
        return stop.pair(1);
    }
}

contract AchStopPriceInvariantTest is StdInvariant, StopOrderTestHelper {
    StopHandler internal handler;
    bytes32 internal entry;

    function setUp() public {
        handler = new StopHandler();
        entry = keccak256(abi.encode(handler.firstEntry()));
        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = StopHandler.movePrice.selector;
        selectors[1] = StopHandler.fill.selector;
        selectors[2] = StopHandler.addPair.selector;
        selectors[3] = StopHandler.lowerFee.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }

    function invariant_OneOrderOneBalanceNeverBelowTheFloor() public view {
        assertLe(handler.sold(), 10e18);
        assertGe(handler.received(), handler.owedAtLeast());
        assertEq(handler.leftInFeeTaker(), 0);
        assertEq(keccak256(abi.encode(handler.firstEntry())), entry);
    }
}
