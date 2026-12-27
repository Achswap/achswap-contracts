// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {console2} from "forge-std/console2.sol";
import {AchStopPairs} from "../script/AchStopPairs.sol";
import {VerifyAchStopPrice} from "../script/VerifyAchStopPrice.s.sol";
import {AchLimitFiller} from "../src/AchLimitFiller.sol";
import {AchStopPrice} from "../src/AchStopPrice.sol";
import {IOrderMixin} from "../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {ILop, StopOrderTestHelper} from "./helpers/StopOrderTestHelper.sol";

interface ICreateX {
    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address newContract);
}

interface IToken {
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
}

/// @notice Stands in for Arc's USDC, which stock Foundry cannot execute.
contract PlainUsdc {
    uint8 public constant decimals = 6;
    string public constant symbol = "USDC";
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    /// @dev Arc's WETH asks USDC this about both sides of every transfer.
    function isBlacklisted(address) external pure returns (bool) {
        return false;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice Swaps at a set output. Its code replaces AchRouteExecutor's, so AchLimitFiller itself runs as deployed.
contract FixedSwap {
    function swap(IERC20 tokenIn, uint256 amountIn, IERC20 tokenOut, uint256 amountOut) external {
        require(tokenIn.transferFrom(msg.sender, address(this), amountIn), "in");
        require(tokenOut.transfer(msg.sender, amountOut), "out");
    }
}

/// @notice The contract as it will be deployed, against the live protocol, fee taker, filler, tokens and Chainlink feeds.
contract AchStopPriceForkTest is StopOrderTestHelper {
    ICreateX internal constant CREATEX = ICreateX(0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed);
    address internal constant KEEPER = 0x06e7Fca5bc37035e6700Fa3dA4a444AD1F0951De;
    address internal constant BLOCKLIST = 0x1800000000000000000000000000000000000001;

    function _start(string memory rpc, address protocol) internal {
        vm.createSelectFork(rpc);
        lop = ILop(protocol);
        feeTaker = 0x00000000c937a3d8ae5260F563C043f336612407;
        (address sequencer, uint256 wait, AchStopPrice.Pair[] memory pairs) = AchStopPairs.forChain(block.chainid);
        buy = pairs[0].buyToken;
        if (block.chainid == 5042) {
            vm.etch(buy, address(new PlainUsdc()).code);
            vm.mockCall(BLOCKLIST, abi.encodeWithSignature("isBlocklisted(address)"), abi.encode(false));
        }
        bytes memory initCode = abi.encodePacked(
            type(AchStopPrice).creationCode, abi.encode(AchStopPairs.SAFE, sequencer, wait, pairs)
        );
        vm.prank(AchStopPairs.DEPLOYER);
        stop = AchStopPrice(CREATEX.deployCreate3(AchStopPairs.SALT, initCode));
        console2.log("chain, deploy gas", block.chainid, vm.lastCallGas().gasTotalUsed);
        assertEq(address(stop), AchStopPairs.EXPECTED);
        assertEq(stop.owner(), AchStopPairs.SAFE);
        assertEq(stop.pairCount(), pairs.length);
        _give(buy, filler, 1e14);
        vm.prank(filler);
        IERC20(buy).approve(protocol, type(uint256).max);
    }

    function _give(address token, address to, uint256 amount) internal {
        if (token == buy && block.chainid == 5042) PlainUsdc(token).mint(to, amount);
        else deal(token, to, amount);
    }

    /// @dev A stop that is on (trigger a quarter above the price), a take-profit that is reached while the stop is off, and the
    ///      same stop filled in two parts. All with the pair's live feeds.
    function _everyPair() internal {
        for (uint256 id = 1; id <= stop.pairCount(); ++id) {
            sell = stop.pair(id).sellToken;
            uint256 unit = 10 ** IToken(sell).decimals();
            _give(sell, maker, 100 * unit);
            vm.prank(maker);
            IERC20(sell).approve(address(lop), type(uint256).max);

            AchStopPrice.Reference memory ref = stop.referencePrice(id);
            assertEq(uint256(ref.state), 0, IToken(sell).symbol());
            uint256 price = ref.sellAnswer * 1e18 / ref.buyAnswer;
            uint256 worth = ref.sellAnswer * 100 * 1e6 / ref.buyAnswer;

            uint256 before = vm.snapshotState();
            (IOrderMixin.Order memory order, bytes memory extension) =
                _stopOrder(100 * unit, worth * 3 / 4, _terms(id, price * 5 / 4, 0, 100));
            (uint256 net,) = _fill(order, extension, 100 * unit);
            _paid(net, 100, ref, 1, "stop");
            console2.log(IToken(sell).symbol(), price / 1e12, net, lastFillGas);
            vm.revertToState(before);

            (uint256 first,) = _fill(order, extension, 30 * unit);
            (uint256 second,) = _fill(order, extension, 100 * unit);
            _paid(first, 30, ref, 1, "first part");
            _paid(second, 70, ref, 1, "second part");
            vm.revertToState(before);

            (order, extension) = _stopOrder(100 * unit, worth * 3 / 8, _terms(id, price / 2, worth * 2, 100));
            (net,) = _fill(order, extension, 100 * unit);
            assertApproxEqAbs(net, worth * 2, 1, "take-profit");
            vm.revertToState(before);
        }
    }

    /// @dev Exactly Chainlink's price for `tokens` whole tokens less 1%, rounded up. The fee taker's rounding can add a unit.
    function _paid(uint256 net, uint256 tokens, AchStopPrice.Reference memory ref, uint256 extra, string memory why)
        internal
        pure
    {
        uint256 want = Math.ceilDiv(tokens * ref.sellAnswer * 1e6 * 9_900, ref.buyAnswer * 10_000);
        assertGe(net, want, why);
        assertLe(net, want + extra, why);
    }

    /// @dev The buy and what is attached to it, against the live protocol: locked until the buy has filled completely.
    function _attached() internal {
        AchStopPrice.Reference memory ref = stop.referencePrice(1);
        sell = stop.pair(1).sellToken;
        uint256 unit = 10 ** IToken(sell).decimals();
        uint256 worth = ref.sellAnswer * 1e6 / ref.buyAnswer;
        uint256 price = ref.sellAnswer * 1e18 / ref.buyAnswer;
        _give(buy, maker, worth);
        _give(sell, filler, 2 * unit);
        vm.startPrank(maker);
        IERC20(buy).approve(address(lop), type(uint256).max);
        IERC20(sell).approve(address(lop), type(uint256).max);
        vm.stopPrank();
        vm.prank(filler);
        IERC20(sell).approve(address(lop), type(uint256).max);

        bytes memory plain = _extensionFor(address(0), "", "");
        IOrderMixin.Order memory entry = _orderOf(maker, buy, sell, worth, unit, plain);
        bytes memory locked = _afterOrder(maker, lop.hashOrder(entry));
        bytes memory withStop = _extensionFor(address(stop), _terms(1, price * 5 / 4, worth * 3, 100), locked);
        IOrderMixin.Order memory exit = _orderOf(maker, sell, buy, unit, worth * 3 / 4, withStop);
        bytes memory profitOnly = _extensionFor(address(0), "", locked);
        IOrderMixin.Order memory exitTp = _orderOf(maker, sell, buy, unit, worth * 2, profitOnly);
        _give(sell, maker, 5 * unit); // tokens the maker already had must not be sold by it

        uint256 before = vm.snapshotState();
        _refused(exit, withStop, unit, IOrderMixin.PredicateIsNotTrue.selector);
        _refused(exitTp, profitOnly, unit, IOrderMixin.PredicateIsNotTrue.selector);
        _fill(entry, plain, worth / 3);
        _refused(exit, withStop, unit, IOrderMixin.PredicateIsNotTrue.selector);
        _fill(entry, plain, worth);
        uint256 filled = vm.snapshotState();
        (uint256 net,) = _fill(exit, withStop, unit);
        console2.log("attached stop, gas", lastFillGas);
        _paid(net, 1, ref, 1, "attached stop");
        vm.revertToState(filled);
        (net,) = _fill(exitTp, profitOnly, unit);
        assertApproxEqAbs(net, worth * 2, 1);
        vm.revertToState(before);
    }

    /// @dev A filler who starves Chainlink's own proxies of gas gets the take-profit price or nothing, never a lower one.
    function _starved() internal {
        AchStopPrice.Reference memory ref = stop.referencePrice(1);
        sell = stop.pair(1).sellToken;
        uint256 unit = 10 ** IToken(sell).decimals();
        uint256 worth = ref.sellAnswer * 1e6 / ref.buyAnswer;
        uint256 price = ref.sellAnswer * 1e18 / ref.buyAnswer;
        _give(sell, maker, unit);
        vm.prank(maker);
        IERC20(sell).approve(address(lop), type(uint256).max);
        (IOrderMixin.Order memory order, bytes memory extension) =
            _stopOrder(unit, worth * 3 / 4, _terms(1, price * 5 / 4, worth * 2, 100));
        uint256 before = vm.snapshotState();
        uint256 atStop;
        for (uint256 cap = 60_000; cap <= 500_000; cap += 4_000) {
            uint256 had = IERC20(buy).balanceOf(maker);
            (bool ok,) = _tryFill(order, extension, unit, true, cap);
            uint256 got = IERC20(buy).balanceOf(maker) - had;
            if (ok && got < worth * 2) {
                _paid(got, 1, ref, 1, "starved");
                ++atStop;
            } else {
                assertTrue(!ok ? got == 0 : got <= worth * 2 + 1);
            }
            vm.revertToState(before);
        }
        assertGt(atStop, 0);
    }

    /// @dev Through the deployed AchLimitFiller, as AchSwap's keeper fills. The market pays 0.5% more than needed.
    function _throughFiller(AchLimitFiller helper) internal {
        AchStopPrice.Reference memory ref = stop.referencePrice(1);
        sell = stop.pair(1).sellToken;
        uint256 unit = 10 ** IToken(sell).decimals();
        uint256 worth = ref.sellAnswer * 1e6 / ref.buyAnswer;
        address executor = helper.ACH_ROUTE_EXECUTOR();
        vm.etch(executor, address(new FixedSwap()).code);
        _give(buy, executor, worth);
        _give(sell, maker, unit);
        vm.prank(maker);
        IERC20(sell).approve(address(lop), type(uint256).max);
        (IOrderMixin.Order memory order, bytes memory extension) =
            _stopOrder(unit, worth * 3 / 4, _terms(1, ref.sellAnswer * 125e16 / ref.buyAnswer, 0, 100));
        (bytes32 r, bytes32 vs,) = _signOrderCompact(lop, order, MAKER_KEY);
        uint256 had = IERC20(buy).balanceOf(maker);
        vm.prank(KEEPER);
        uint256 left = gasleft();
        helper.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: unit,
                isMakingAmount: true,
                skipMakerPermit: true,
                threshold: uint184(worth),
                extension: extension,
                swapTarget: executor,
                swapCalldata: abi.encodeCall(FixedSwap.swap, (IERC20(sell), unit, IERC20(buy), worth)),
                minSurplus: worth / 200,
                surplusRecipient: KEEPER
            })
        );
        console2.log("through AchLimitFiller, gas", left - gasleft());
        _paid(IERC20(buy).balanceOf(maker) - had, 1, ref, 1, "through the filler");
        assertEq(IERC20(buy).balanceOf(address(helper)), 0);
    }

    function test_Base() public {
        _start("https://mainnet.base.org", 0x111111125421cA6dc452d289314280a0f8842A65);
        _everyPair();
        _attached();
        _starved();
        new VerifyAchStopPrice().run();
        _throughFiller(AchLimitFiller(0x6E9FC8d50f6630DC037d2ab737BBBD9bca41458A));
    }

    function test_Arc() public {
        _start("https://rpc.mainnet.arc.io", 0x00000000889E547Cee4774354dF428D4eD9C2aeB);
        _everyPair();
        _attached();
        _starved();
        new VerifyAchStopPrice().run();
        _throughFiller(AchLimitFiller(0x9FD2abd409d4972E059a252f3d5B54F129B77596));
    }

    /// @dev The address says nothing about the list behind it: the check after the deployment has to notice another one.
    function test_TheCheckNoticesAnotherListOrOwner() public {
        vm.createSelectFork("https://rpc.mainnet.arc.io");
        (address sequencer, uint256 wait, AchStopPrice.Pair[] memory pairs) = AchStopPairs.forChain(block.chainid);
        VerifyAchStopPrice check = new VerifyAchStopPrice();
        vm.expectRevert("Nothing is deployed at the planned address");
        check.run();
        uint256 before = vm.snapshotState();
        _deployAt(AchStopPairs.DEPLOYER, sequencer, wait, pairs);
        vm.expectRevert("The owner is not the Safe");
        check.run();
        vm.revertToState(before);
        _deployAt(AchStopPairs.SAFE, sequencer, wait + 1, pairs);
        vm.expectRevert("The deployed code is not this source");
        check.run();
        vm.revertToState(before);
        pairs[1].sellFeed = pairs[0].sellFeed;
        _deployAt(AchStopPairs.SAFE, sequencer, wait, pairs);
        vm.expectRevert("Pair 2 differs from the list");
        check.run();
    }

    function _deployAt(address owner, address sequencer, uint256 wait, AchStopPrice.Pair[] memory pairs) internal {
        bytes memory code = abi.encodePacked(type(AchStopPrice).creationCode, abi.encode(owner, sequencer, wait, pairs));
        vm.prank(AchStopPairs.DEPLOYER);
        CREATEX.deployCreate3(AchStopPairs.SALT, code);
    }
}
