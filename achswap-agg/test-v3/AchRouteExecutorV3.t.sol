// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AchRouteExecutorV3} from "../src/v3/AchRouteExecutorV3.sol";
import {AchV2PairAdapterV3} from "../src/v3/AchV2PairAdapterV3.sol";
import {AchV3PoolAdapterV3} from "../src/v3/AchV3PoolAdapterV3.sol";
import {AchV4HookAdapterV3} from "../src/v3/AchV4HookAdapterV3.sol";
import {AchLunyaPoolAdapterV3} from "../src/v3/AchLunyaPoolAdapterV3.sol";
import {AchVirtualsBondingAdapterV3} from "../src/v3/AchVirtualsBondingAdapterV3.sol";
import {AchInfinityCLAdapterV3} from "../src/v3/AchInfinityCLAdapterV3.sol";
import {RouteAdapterV3Base} from "../src/v3/RouteAdapterV3Base.sol";
import {AchRouteExecutorV2} from "../src/v2/AchRouteExecutorV2.sol";
import {AchV2PairAdapterV2} from "../src/v2/AchV2PairAdapterV2.sol";
import {AchV3PoolAdapterV2} from "../src/v2/AchV3PoolAdapterV2.sol";
import {PoolKey, Currency} from "../src/interfaces/IShared.sol";
import {InfinityCLPoolKey} from "../src/interfaces/IInfinityCL.sol";
import {MockERC20, MockFeeOnTransferERC20} from "../src/mocks/MockERC20.sol";
import {MockArcUsdc} from "../src/mocks/MockArcNative.sol";
import {MockPermit2Witness} from "../src/mocks/MockPermit2Witness.sol";
import {MockV2Factory, MockV3Factory} from "../src/mocks/MockDexRouters.sol";
import {MockPoolManager} from "../src/mocks/MockPoolManager.sol";
import {MockForwardNativeRecipient, MockRejectNativeRecipient} from "../src/mocks/MockRouteExecution.sol";
import {MockVirtualsFactory, MockVirtualsRouter, MockVirtualsBonding, MockVirtualsPair} from "../src/mocks/MockVirtuals.sol";
import {MockSpacingPoolFactory, MockLunyaFactory, MockDirectCLPool, MockDirectV2Pair, MockTaxedToken}
    from "../src/execution/test/DirectPoolTestMocks.sol";
import {ExecutionV4ManagerMock} from "../src/execution/test/V4ManagerTestMock.sol";
import {MockSurplusTaxToken} from "../src/v2/test/RouteV2TestMocks.sol";
import {InfinityVaultMock, InfinityCLManagerMock, InfinityVaultTaxToken} from "../src/v2/test/InfinityCLTestMocks.sol";
import {
    MockRouteAdapterV3,
    MockPairPayingAdapterV3,
    MockSingleUseAdapterV3,
    MockStrangerPayerV3
} from "./MocksV3.sol";
import {RouteBuilderV3} from "./RouteBuilderV3.sol";

contract AchRouteExecutorV3Test is Test {
    uint256 internal constant SCALE = 1e12;
    bytes4 internal constant UNI_CALLBACK = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant ACH_CALLBACK = bytes4(keccak256("AchSwapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant LUNYA_CALLBACK = bytes4(0xd9c40d3a);

    uint256 internal userPk = 0xB0B;
    address internal user;
    address internal safe = makeAddr("safe");
    address internal safe2 = makeAddr("safe2");
    address internal operator = makeAddr("operator");
    address internal operator2 = makeAddr("operator2");
    address internal partner = makeAddr("partner");
    address internal sink = makeAddr("sink");
    address internal attacker = makeAddr("attacker");

    MockArcUsdc internal usdc;
    MockPermit2Witness internal permit2;
    AchRouteExecutorV3 internal ex;
    MockRouteAdapterV3 internal mockAdapter;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    MockERC20 internal tokenC;
    MockERC20 internal tokenD;

    function setUp() public {
        user = vm.addr(userPk);
        vm.deal(user, 100 ether);
        vm.deal(address(this), 100 ether);

        usdc = new MockArcUsdc();
        permit2 = new MockPermit2Witness();
        ex = new AchRouteExecutorV3(safe, operator, safe, 25, address(usdc), SCALE, address(permit2));

        tokenA = new MockERC20("TokenA", "A", 6);
        tokenB = new MockERC20("TokenB", "B", 6);
        tokenC = new MockERC20("TokenC", "C", 6);
        tokenD = new MockERC20("TokenD", "D", 6);

        mockAdapter = new MockRouteAdapterV3(address(ex));
        vm.startPrank(safe);
        ex.addInitialAdapter(1, address(mockAdapter));
        ex.activate();
        vm.stopPrank();

        tokenA.mint(user, 1e18);
        vm.startPrank(user);
        tokenA.approve(address(ex), type(uint256).max);
        tokenA.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function _req(address tIn, address tOut, uint256 amountIn, uint256 minOut, uint64 ver)
        internal
        view
        returns (AchRouteExecutorV3.SwapRequest memory)
    {
        return AchRouteExecutorV3.SwapRequest({
            tokenIn: tIn,
            tokenOut: tOut,
            recipient: user,
            amountIn: amountIn,
            minNetAmountOut: minOut,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
    }

    function _req(uint256 amountIn) internal view returns (AchRouteExecutorV3.SwapRequest memory) {
        return _req(address(tokenA), address(tokenB), amountIn, 1, 1);
    }

    function _partner0() internal pure returns (AchRouteExecutorV3.PartnerFeeConfig memory) {
        return AchRouteExecutorV3.PartnerFeeConfig(address(0), 0);
    }

    function _payload(uint256 rate, uint8 mode, bytes memory reentry) internal pure returns (bytes memory) {
        return abi.encode(rate, mode, reentry);
    }

    function _signPermit2(
        AchRouteExecutorV3.SwapRequest memory req,
        AchRouteExecutorV3.PartnerFeeConfig memory p,
        bytes memory route,
        uint256 nonce,
        uint256 pDeadline,
        uint256 pk
    ) internal view returns (bytes memory) {
        bytes32 digest = ex.permit2SigningDigest(req, p, keccak256(route), nonce, pDeadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    /* ═══════════════════════════════════════════════════════════════════════
       1. LINEAR V2 ROUTES & SINGLE-PULL VS PER-BRANCH PULL (ARGUS)
       ═══════════════════════════════════════════════════════════════════════ */

    function test_LinearSplitsAndHopsWithBothPullFlags() public {
        RouteBuilderV3.LinearBranch[] memory b = new RouteBuilderV3.LinearBranch[](2);
        b[0].amountIn = 6000;
        b[0].steps = new RouteBuilderV3.LinearStep[](2);
        b[0].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenC), _payload(10000, 0, ""));
        b[0].steps[1] = RouteBuilderV3.LinearStep(1, address(tokenB), _payload(10000, 0, ""));
        b[1].amountIn = 4000;
        b[1].steps = new RouteBuilderV3.LinearStep[](1);
        b[1].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenB), _payload(10000, 0, ""));

        // Per-branch pull (flags = 0)
        bytes memory r0 = RouteBuilderV3.encodeV3Linear(0x00, b);
        vm.prank(user);
        uint256 out0 = ex.execute(_req(10000), AchRouteExecutorV3.PartnerFeeConfig(partner, 15), r0);
        assertEq(out0, 9960);
        assertEq(tokenB.balanceOf(user), 9960);
        assertEq(tokenB.balanceOf(safe), 25);
        assertEq(tokenB.balanceOf(partner), 15);

        // Single upfront pull (flags = FLAG_SINGLE_PULL = 0x01)
        bytes memory r1 = RouteBuilderV3.encodeV3Linear(0x01, b);
        vm.prank(user);
        uint256 out1 = ex.execute(_req(10000), AchRouteExecutorV3.PartnerFeeConfig(partner, 15), r1);
        assertEq(out1, 9960);

        for (uint256 k; k < 3; ++k) {
            MockERC20 t = k == 0 ? tokenA : k == 1 ? tokenB : tokenC;
            assertEq(t.balanceOf(address(ex)), 0);
            assertEq(t.balanceOf(address(mockAdapter)), 0);
        }
    }

    function test_ArgusSurplusTaxProtection_PerBranchVsSinglePull() public {
        MockSurplusTaxToken tax = new MockSurplusTaxToken();
        address pair = sink;
        tax.setPair(pair, true);

        AchRouteExecutorV3 argusEx =
            new AchRouteExecutorV3(safe, operator, safe, 25, address(usdc), SCALE, address(permit2));
        MockPairPayingAdapterV3 pairAdapter = new MockPairPayingAdapterV3(address(argusEx), pair);
        vm.startPrank(safe);
        argusEx.addInitialAdapter(1, address(pairAdapter));
        argusEx.activate();
        vm.stopPrank();

        tax.mint(user, 100000);
        vm.prank(user);
        tax.approve(address(argusEx), 100000);

        RouteBuilderV3.LinearBranch[] memory b = new RouteBuilderV3.LinearBranch[](2);
        b[0].amountIn = 10000;
        b[0].steps = new RouteBuilderV3.LinearStep[](1);
        b[0].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenB), "");
        b[1].amountIn = 20000;
        b[1].steps = new RouteBuilderV3.LinearStep[](1);
        b[1].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenB), "");

        AchRouteExecutorV3.SwapRequest memory req = _req(address(tax), address(tokenB), 30000, 1, 1);

        // With FLAG_SINGLE_PULL = 1: executor holds 30000 all at once, so first 10000 payment to pair
        // loses 1% = 100 from remaining 20000 surplus, making branch 2 revert!
        bytes memory rSingle = RouteBuilderV3.encodeV3Linear(0x01, b);
        vm.prank(user);
        vm.expectRevert("balance");
        argusEx.execute(req, _partner0(), rSingle);

        // With flags = 0 (per-branch pull): executor holds ONLY branch amount at each step -> 0 tax!
        bytes memory rPerBranch = RouteBuilderV3.encodeV3Linear(0x00, b);
        vm.prank(user);
        uint256 net = argusEx.execute(req, _partner0(), rPerBranch);
        assertEq(tax.balanceOf(tax.TAX()), 0);
        assertEq(tax.balanceOf(pair), 30000);
        assertEq(net, 30000 - 75);
        assertEq(tokenB.balanceOf(user), 30000 - 75);
    }

    function test_FeeRebateNeverSatisfiesMinNetAmountOut() public {
        bytes memory r = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(tokenB), _payload(10000, 0, ""));
        AchRouteExecutorV3.SwapRequest memory req = _req(address(tokenA), address(tokenB), 10000, 9980, 1);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.Slippage.selector);
        ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(user, 15), r);

        req.minNetAmountOut = 9960;
        vm.prank(user);
        uint256 net = ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(user, 15), r);
        assertEq(net, 9960);
        assertEq(tokenB.balanceOf(user), 9975); // 9960 net + 15 rebate
    }

    function test_PreservesDonatedBalancesAndBlocksStrangerPayAndReentry() public {
        tokenA.mint(address(ex), 123);
        tokenB.mint(address(ex), 123);
        tokenC.mint(address(ex), 123);
        vm.deal(address(ex), 17);

        bytes memory r = RouteBuilderV3.singleStepLinear(0x01, 10000, 1, address(tokenB), _payload(10000, 0, ""));
        vm.prank(user);
        ex.execute(_req(10000), _partner0(), r);
        assertEq(tokenA.balanceOf(address(ex)), 123);
        assertEq(tokenB.balanceOf(address(ex)), 123);
        assertEq(tokenC.balanceOf(address(ex)), 123);
        assertEq(address(ex).balance, 17);

        // Adapter pay invariants
        for (uint8 m = 2; m <= 5; ++m) {
            bytes memory badR = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(tokenB), _payload(10000, m, ""));
            vm.prank(user);
            vm.expectRevert();
            ex.execute(_req(10000), _partner0(), badR);
        }
        // Mode 6: two partial pays summing to exact amount succeeds
        bytes memory r6 = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(tokenB), _payload(10000, 6, ""));
        vm.prank(user);
        ex.execute(_req(10000), _partner0(), r6);

        // Stranger pay outside step reverts NotPayer
        MockStrangerPayerV3 stranger = new MockStrangerPayerV3();
        vm.expectRevert(AchRouteExecutorV3.NotPayer.selector);
        stranger.steal(address(ex), address(tokenA), 1);

        // Reentry from adapter into execute blocked
        bytes memory innerCall = abi.encodeWithSelector(ex.execute.selector, _req(10000), _partner0(), r);
        bytes memory rReenter =
            RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(tokenB), _payload(10000, 0, innerCall));
        uint256 execBefore = mockAdapter.executions();
        vm.prank(user);
        ex.execute(_req(10000), _partner0(), rReenter);
        assertEq(mockAdapter.executions(), execBefore + 1);
    }

    /* ═══════════════════════════════════════════════════════════════════════
       2. DAG V3 ROUTES (ROUTE_VERSION = 3)
       ═══════════════════════════════════════════════════════════════════════ */

    function test_DagDiamondMergeAndSingleUsePool() public {
        // 3 root splits tokenA -> tokenC (via adapter 1), merging into 1 singleUse pool tokenC -> tokenB (adapter 2)!
        MockSingleUseAdapterV3 singleUse = new MockSingleUseAdapterV3(address(ex));
        vm.prank(safe);
        ex.scheduleAdapter(2, address(singleUse));
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(safe);
        ex.activateAdapter(2);

        // Confirm linear V2 fails when hitting singleUse twice across 2 branches
        RouteBuilderV3.LinearBranch[] memory lin = new RouteBuilderV3.LinearBranch[](2);
        lin[0].amountIn = 5000;
        lin[0].steps = new RouteBuilderV3.LinearStep[](2);
        lin[0].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenC), _payload(10000, 0, ""));
        lin[0].steps[1] = RouteBuilderV3.LinearStep(2, address(tokenB), "");
        lin[1].amountIn = 5000;
        lin[1].steps = new RouteBuilderV3.LinearStep[](2);
        lin[1].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenC), _payload(10000, 0, ""));
        lin[1].steps[1] = RouteBuilderV3.LinearStep(2, address(tokenB), "");
        bytes memory badLin = RouteBuilderV3.encodeV3Linear(0x01, lin);
        vm.prank(user);
        vm.expectRevert("singleUse: already used in tx");
        ex.execute(_req(10000), _partner0(), badLin);

        // Now build DAG v4: 3 splits 0 -> 1 (3333, 5000 of rem 6667 = 3333, 10000 of rem 3334 = 3334), merged into 1 -> 2 on singleUse (shareBps = 10000)
        address[] memory inter = new address[](1);
        inter[0] = address(tokenC);
        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](4);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, 3333, _payload(10000, 0, ""));
        steps[1] = RouteBuilderV3.DagStep(0, 1, 1, 5000, _payload(12000, 0, ""));
        steps[2] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(15000, 0, ""));
        steps[3] = RouteBuilderV3.DagStep(1, 2, 2, 10000, "");

        uint256 expectedC = (uint256(3333) * 10000 / 10000) + (uint256(3333) * 12000 / 10000)
            + (uint256(3334) * 15000 / 10000);
        // expectedC = 3333 + 3999 + 5001 = 12333; singleUse 1.5x -> 18499
        uint256 gross = expectedC * 15000 / 10000;
        uint256 netExpected = gross - (gross * 25 / 10000);

        for (uint8 flag = 0; flag <= 1; ++flag) {
            bytes memory dagRoute = RouteBuilderV3.encodeV3Dag(flag, inter, steps);
            uint256 beforeB = tokenB.balanceOf(user);
            vm.prank(user);
            uint256 net = ex.execute(_req(10000), _partner0(), dagRoute);
            assertEq(net, netExpected);
            assertEq(tokenB.balanceOf(user) - beforeB, netExpected);
            assertEq(tokenA.balanceOf(address(ex)), 0);
            assertEq(tokenC.balanceOf(address(ex)), 0);
            assertEq(tokenB.balanceOf(address(ex)), 0);
        }
    }

    function test_DagMultiLayerFanOutFanInAndZeroDustOddRounding() public {
        // Tokens: 0=A, 1=C, 2=D, 3=B
        // Steps:
        //   0 -> 1: 4001 bps of 10000 = 4001 C (rem A = 5999)
        //   0 -> 1: 3334 bps of 5999 = 2000 C (total C = 6001 odd!, rem A = 3999)
        //   0 -> 2: 10000 bps of 3999 = 3999 D (rem A = 0)
        //   1 -> 2: 3333 bps of 6001 = 2000 C -> 2000 D
        //   1 -> 2: 10000 bps of remaining 4001 = 4001 C -> 4001 D (zero dust on C!)
        //   2 -> 3: 10000 bps of (3999 + 2000 + 4001 = 10000 D) -> 20000 B (2x rate)
        address[] memory inter = new address[](2);
        inter[0] = address(tokenC);
        inter[1] = address(tokenD);

        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](6);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, 4001, _payload(10000, 0, ""));
        steps[1] = RouteBuilderV3.DagStep(0, 1, 1, 3334, _payload(10000, 0, ""));
        steps[2] = RouteBuilderV3.DagStep(0, 2, 1, 10000, _payload(10000, 0, ""));
        steps[3] = RouteBuilderV3.DagStep(1, 2, 1, 3333, _payload(10000, 0, ""));
        steps[4] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        steps[5] = RouteBuilderV3.DagStep(2, 3, 1, 10000, _payload(20000, 0, ""));

        bytes memory dag = RouteBuilderV3.encodeV3Dag(0x01, inter, steps);
        vm.prank(user);
        uint256 net = ex.execute(_req(10000), _partner0(), dag);
        assertEq(net, 20000 - 50);
        assertEq(tokenC.balanceOf(address(ex)), 0);
        assertEq(tokenD.balanceOf(address(ex)), 0);
    }

    function test_DagDirectTwoTokenSplitAndNativeInOut() public {
        // tokenCount == 2 (0=native USDC -> 1=tokenB)
        address[] memory emptyInter = new address[](0);
        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](2);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, 6000, _payload(10000, 0, ""));
        steps[1] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(15000, 0, ""));

        // Native USDC input with dust 777
        bytes memory dagNativeIn = RouteBuilderV3.encodeV3Dag(0x01, emptyInter, steps);
        uint256 val = 10000 * SCALE + 777;
        uint256 balBefore = user.balance;
        vm.prank(user);
        uint256 net = ex.execute{value: val}(_req(address(0), address(tokenB), val, 1, 1), _partner0(), dagNativeIn);
        // 6000 + 6000 = 12000 gross, 25 bps fee = 30 -> 11970
        assertEq(net, 11970);
        assertEq(balBefore - user.balance, 10000 * SCALE); // 777 dust refunded

        // TokenA -> tokenC -> native USDC output via DAG
        vm.deal(address(mockAdapter), 100 ether);
        address[] memory inter = new address[](1);
        inter[0] = address(tokenC);
        RouteBuilderV3.DagStep[] memory stepsOut = new RouteBuilderV3.DagStep[](2);
        stepsOut[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 0, ""));
        stepsOut[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 7, ""));
        bytes memory dagNativeOut = RouteBuilderV3.encodeV3Dag(0x01, inter, stepsOut);

        uint256 userEthBefore = user.balance;
        vm.prank(user);
        uint256 netEth = ex.execute(_req(address(tokenA), address(0), 10000, 1, 1), _partner0(), dagNativeOut);
        assertEq(netEth, 9975 * SCALE);
        assertEq(user.balance - userEthBefore, 9975 * SCALE);

        // Non-USDC input -> 0x3600 intermediate -> non-USDC output via DAG
        address[] memory interUsdc = new address[](1);
        interUsdc[0] = address(usdc);
        RouteBuilderV3.DagStep[] memory stepsMidUsdc = new RouteBuilderV3.DagStep[](2);
        stepsMidUsdc[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 7, ""));
        stepsMidUsdc[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        bytes memory dagMidUsdc = RouteBuilderV3.encodeV3Dag(0x01, interUsdc, stepsMidUsdc);
        uint256 bBefore = tokenB.balanceOf(user);
        vm.prank(user);
        uint256 netMid = ex.execute(_req(address(tokenA), address(tokenB), 10000, 1, 1), _partner0(), dagMidUsdc);
        assertEq(netMid, 9975);
        assertEq(tokenB.balanceOf(user) - bBefore, 9975);
    }

    function test_DagRejectsAllMalformedEncodings() public {
        address[] memory inter1 = new address[](1);
        inter1[0] = address(tokenC);
        RouteBuilderV3.DagStep[] memory goodSteps = new RouteBuilderV3.DagStep[](2);
        goodSteps[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 0, ""));
        goodSteps[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));

        // 1. Unknown flag bit
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x02, inter1, goodSteps));

        // 2. Duplicate intermediate token
        address[] memory dupInter = new address[](2);
        dupInter[0] = address(tokenC);
        dupInter[1] = address(tokenC);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, dupInter, goodSteps));

        // 3. Intermediate == tokenIn or tokenOut or address(0)
        address[] memory badTok = new address[](1);
        badTok[0] = address(tokenA);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, badTok, goodSteps));

        badTok[0] = address(tokenB);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, badTok, goodSteps));

        badTok[0] = address(0);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, badTok, goodSteps));

        // 4. Unconsumed intermediate (shareBps = 9999 leaves 1 wei on C)
        RouteBuilderV3.DagStep[] memory dustSteps = new RouteBuilderV3.DagStep[](2);
        dustSteps[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 0, ""));
        dustSteps[1] = RouteBuilderV3.DagStep(1, 2, 1, 9999, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, dustSteps));

        // 5. Unconsumed root amountIn (shareBps = 9999 leaves 1 wei on bal[0])
        RouteBuilderV3.DagStep[] memory shortRoot = new RouteBuilderV3.DagStep[](2);
        shortRoot[0] = RouteBuilderV3.DagStep(0, 1, 1, 9999, _payload(10000, 0, ""));
        shortRoot[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, shortRoot));

        // 6. Cyclic / backward edge (inIdx >= outIdx)
        RouteBuilderV3.DagStep[] memory cycleSteps = new RouteBuilderV3.DagStep[](3);
        cycleSteps[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 0, ""));
        cycleSteps[1] = RouteBuilderV3.DagStep(1, 1, 1, 10000, _payload(10000, 0, ""));
        cycleSteps[2] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, cycleSteps));

        // 7. Trailing byte or truncated byte
        bytes memory goodDag = RouteBuilderV3.encodeV3Dag(0x00, inter1, goodSteps);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), bytes.concat(goodDag, hex"00"));

        bytes memory truncDag = new bytes(goodDag.length - 1);
        for (uint256 i; i < truncDag.length; ++i) truncDag[i] = goodDag[i];
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), truncDag);

        // 8. Unused declared intermediate token
        RouteBuilderV3.DagStep[] memory skipStep = new RouteBuilderV3.DagStep[](1);
        skipStep[0] = RouteBuilderV3.DagStep(0, 2, 1, 10000, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, skipStep));

        // 9. Zero shareBps, >10000 shareBps (on both root and intermediate), outIdx >= tokenCount, zero stepAmount
        RouteBuilderV3.DagStep[] memory zeroRootShare = new RouteBuilderV3.DagStep[](2);
        zeroRootShare[0] = RouteBuilderV3.DagStep(0, 1, 1, 0, _payload(10000, 0, ""));
        zeroRootShare[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, zeroRootShare));

        zeroRootShare[0].shareBps = 10001;
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, zeroRootShare));

        RouteBuilderV3.DagStep[] memory zeroShare = new RouteBuilderV3.DagStep[](2);
        zeroShare[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 0, ""));
        zeroShare[1] = RouteBuilderV3.DagStep(1, 2, 1, 0, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, zeroShare));

        zeroShare[1].shareBps = 10001;
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, zeroShare));

        RouteBuilderV3.DagStep[] memory smallRoundingZero = new RouteBuilderV3.DagStep[](2);
        smallRoundingZero[0] = RouteBuilderV3.DagStep(0, 1, 1, 1, _payload(10000, 0, ""));
        smallRoundingZero[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(100), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, smallRoundingZero));

        RouteBuilderV3.DagStep[] memory badOutIdx = new RouteBuilderV3.DagStep[](1);
        badOutIdx[0] = RouteBuilderV3.DagStep(0, 3, 1, 10000, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, badOutIdx));

        // 10. tokenCount < 2, tokenCount > 16, stepCount == 0, stepCount > 48
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), abi.encodePacked(uint8(4), uint8(0), uint8(1), uint8(1)));

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), abi.encodePacked(uint8(4), uint8(0), uint8(17), new bytes(15 * 20), uint8(1)));

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), abi.encodePacked(uint8(4), uint8(0), uint8(2), uint8(0)));

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(10000), _partner0(), abi.encodePacked(uint8(4), uint8(0), uint8(2), uint8(49)));

        // 11. Zero output from DAG step reverts Slippage
        RouteBuilderV3.DagStep[] memory zeroOut = new RouteBuilderV3.DagStep[](2);
        zeroOut[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 5, ""));
        zeroOut[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.Slippage.selector);
        ex.execute(_req(10000), _partner0(), RouteBuilderV3.encodeV3Dag(0x00, inter1, zeroOut));
    }

    /* ═══════════════════════════════════════════════════════════════════════
       3. ARC NATIVE USDC & L-02 FEE ACCOUNTING ON TAXED OUTPUT
       ═══════════════════════════════════════════════════════════════════════ */

    function test_NativeUsdcOutAndRefusingRecipient() public {
        vm.deal(address(mockAdapter), 100 ether);
        bytes memory r = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(usdc), _payload(10000, 7, ""));

        MockForwardNativeRecipient fwd = new MockForwardNativeRecipient(payable(sink));
        uint256 sinkBefore = sink.balance;
        uint256 safeBefore = usdc.balanceOf(safe);
        uint256 partnerBefore = usdc.balanceOf(partner);
        uint256 expectedNet = (10000 - 25 - 15) * SCALE;

        AchRouteExecutorV3.SwapRequest memory req = _req(address(tokenA), address(0), 10000, expectedNet + 1, 1);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.Slippage.selector);
        ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(partner, 15), r);

        req.recipient = address(fwd);
        req.minNetAmountOut = expectedNet;
        vm.prank(user);
        uint256 netOut = ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(partner, 15), r);
        assertEq(netOut, expectedNet);
        assertEq(sink.balance - sinkBefore, expectedNet);
        assertEq(usdc.balanceOf(safe) - safeBefore, 25);
        assertEq(usdc.balanceOf(partner) - partnerBefore, 15);

        MockRejectNativeRecipient rej = new MockRejectNativeRecipient();
        req.recipient = address(rej);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.NativeTransferFailed.selector);
        ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(partner, 15), r);
    }

    function test_L02_TaxedOutputMeasuresExactFeeReceiptsAndProtectsMinNetOut() public {
        // Output token takes 5% (500 bps) tax on transfer!
        MockFeeOnTransferERC20 taxOut = new MockFeeOnTransferERC20("TaxOut", "TXO", 6, 500);
        // Set protocolFeeBps = 100 (1%) and partnerBps = 100 (1%)
        vm.prank(safe);
        ex.scheduleProtocolFee(100);
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(safe);
        ex.executeProtocolFee();

        // Swap 10000 tokenA -> 10000 taxOut (minted directly to executor by MockRouteAdapterV3, so 10000 grossOut)
        // Nominal protocolFee = 100 -> 5% tax -> safe receives 95
        // Nominal partnerFee = 100 -> 5% tax -> partner receives 95
        // Nominal net = 9800 -> 5% tax -> user receives 9310
        bytes memory r = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(taxOut), _payload(10000, 0, ""));
        AchRouteExecutorV3.SwapRequest memory req = _req(address(tokenA), address(taxOut), 10000, 9310, 2);

        vm.recordLogs();
        vm.prank(user);
        uint256 netOut = ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(partner, 100), r);
        assertEq(netOut, 9310);
        assertEq(taxOut.balanceOf(safe), 95);
        assertEq(taxOut.balanceOf(partner), 95);
        assertEq(taxOut.balanceOf(user), 9310);

        // Verify Executed event emitted exact measured fees (95 and 95, NOT nominal 100 and 100!)
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256(
            "Executed(address,address,address,address,uint256,uint256,uint256,uint256,address,uint256,bytes32)"
        );
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == sig) {
                (, , uint256 grossOutEv, uint256 netOutEv, uint256 protoFeeEv,, uint256 partFeeEv,) =
                    abi.decode(logs[i].data, (address, uint256, uint256, uint256, uint256, address, uint256, bytes32));
                assertEq(grossOutEv, 10000);
                assertEq(netOutEv, 9310);
                assertEq(protoFeeEv, 95);
                assertEq(partFeeEv, 95);
                found = true;
            }
        }
        assertTrue(found);

        // Edge case: protocolFeeRecipient == partner.recipient == user (rebate)
        // User gets 95 (proto) + 95 (partner) + 9310 (net) = 9500 total,
        // but minNetAmountOut = 9311 MUST REVERT because rebate cannot satisfy minNetAmountOut!
        AchRouteExecutorV3.SwapRequest memory rebateReq = _req(address(tokenA), address(taxOut), 10000, 9311, 2);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.Slippage.selector);
        ex.execute(rebateReq, AchRouteExecutorV3.PartnerFeeConfig(user, 100), r);

        // Edge case: protocolFeeRecipient == partner.recipient == safe (both fees to same address)
        uint256 safeBefore = taxOut.balanceOf(safe);
        vm.prank(user);
        ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(safe, 100), r);
        assertEq(taxOut.balanceOf(safe) - safeBefore, 190); // 95 + 95 measured independently
    }

    /* ═══════════════════════════════════════════════════════════════════════
       4. EXECUTE WITH PERMIT2 WITNESS
       ═══════════════════════════════════════════════════════════════════════ */

    function test_ExecuteWithPermit2_HappyPathAndAllTamperingRejected() public {
        address[] memory inter = new address[](1);
        inter[0] = address(tokenC);
        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](2);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 0, ""));
        steps[1] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        bytes memory dag = RouteBuilderV3.encodeV3Dag(0x00, inter, steps);

        AchRouteExecutorV3.SwapRequest memory req = _req(address(tokenA), address(tokenB), 10000, 9960, 1);
        AchRouteExecutorV3.PartnerFeeConfig memory p = AchRouteExecutorV3.PartnerFeeConfig(partner, 15);
        uint256 pNonce = 42;
        uint256 pDeadline = block.timestamp + 1000;
        bytes memory sig = _signPermit2(req, p, dag, pNonce, pDeadline, userPk);

        // Tamper every field -> Permit2 InvalidSigner
        for (uint256 k; k < 10; ++k) {
            AchRouteExecutorV3.SwapRequest memory badReq = AchRouteExecutorV3.SwapRequest({
                tokenIn: req.tokenIn,
                tokenOut: req.tokenOut,
                recipient: req.recipient,
                amountIn: req.amountIn,
                minNetAmountOut: req.minNetAmountOut,
                deadline: req.deadline,
                feeConfigVersion: req.feeConfigVersion
            });
            AchRouteExecutorV3.PartnerFeeConfig memory badP =
                AchRouteExecutorV3.PartnerFeeConfig(p.recipient, p.bps);
            bytes memory badRoute = abi.encodePacked(dag);
            uint256 badNonce = pNonce;
            uint256 badDeadline = pDeadline;

            if (k == 0) badReq.recipient = attacker;
            else if (k == 1) badReq.minNetAmountOut = 9961;
            else if (k == 2) badReq.deadline += 1;
            else if (k == 3) badReq.amountIn += 1;
            else if (k == 4) badReq.tokenOut = address(tokenD);
            else if (k == 5) badP.bps = 16;
            else if (k == 6) badP.recipient = attacker;
            else if (k == 7) badRoute[badRoute.length - 1] = bytes1(uint8(badRoute[badRoute.length - 1]) ^ 0x01);
            else if (k == 8) badNonce += 1;
            else badDeadline += 1;

            vm.prank(user);
            vm.expectRevert();
            ex.executeWithPermit2(badReq, badP, badRoute, badNonce, badDeadline, sig);
        }

        // Wrong caller (not user) fails InvalidSigner
        vm.prank(attacker);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        ex.executeWithPermit2(req, p, dag, pNonce, pDeadline, sig);

        // Non-payable executeWithPermit2 rejects msg.value != 0 at entry
        vm.deal(user, 1 ether);
        vm.prank(user);
        (bool sentEth,) = address(ex).call{value: 1}(
            abi.encodeWithSelector(ex.executeWithPermit2.selector, req, p, dag, pNonce, pDeadline, sig)
        );
        assertFalse(sentEth);

        // tokenIn == address(0) fails UnsupportedToken
        AchRouteExecutorV3.SwapRequest memory zeroIn = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(0),
            tokenOut: req.tokenOut,
            recipient: req.recipient,
            amountIn: req.amountIn,
            minNetAmountOut: req.minNetAmountOut,
            deadline: req.deadline,
            feeConfigVersion: req.feeConfigVersion
        });
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.UnsupportedToken.selector);
        ex.executeWithPermit2(zeroIn, p, dag, pNonce, pDeadline, sig);

        // Honest execution succeeds
        vm.prank(user);
        uint256 netOut = ex.executeWithPermit2(req, p, dag, pNonce, pDeadline, sig);
        assertEq(netOut, 9960);

        // Replay fails InvalidNonce
        vm.prank(user);
        vm.expectRevert(MockPermit2Witness.InvalidNonce.selector);
        ex.executeWithPermit2(req, p, dag, pNonce, pDeadline, sig);

        // Taxed input through Permit2 fails UnsupportedToken
        MockFeeOnTransferERC20 taxIn = new MockFeeOnTransferERC20("TaxIn", "TIN", 6, 100);
        taxIn.mint(user, 10000);
        vm.prank(user);
        taxIn.approve(address(permit2), type(uint256).max);
        AchRouteExecutorV3.SwapRequest memory taxReq = _req(address(taxIn), address(tokenB), 10000, 1, 1);
        bytes memory taxRoute = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(tokenB), _payload(10000, 0, ""));
        bytes memory taxSig = _signPermit2(taxReq, _partner0(), taxRoute, 99, pDeadline, userPk);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.UnsupportedToken.selector);
        ex.executeWithPermit2(taxReq, _partner0(), taxRoute, 99, pDeadline, taxSig);

        // Disabled Permit2 mode
        AchRouteExecutorV3 noPermit =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(0));
        vm.prank(safe);
        noPermit.activate();
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.Permit2NotConfigured.selector);
        noPermit.executeWithPermit2(req, p, dag, 1, pDeadline, sig);

        // Expired request deadline & expired permit deadline
        AchRouteExecutorV3.SwapRequest memory expReq = _req(address(tokenA), address(tokenB), 10000, 1, 1);
        expReq.deadline = block.timestamp - 1;
        bytes memory expSig = _signPermit2(expReq, p, dag, 100, pDeadline, userPk);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.Expired.selector);
        ex.executeWithPermit2(expReq, p, dag, 100, pDeadline, expSig);

        uint256 pastPermit = block.timestamp - 1;
        bytes memory expPermitSig = _signPermit2(req, p, dag, 101, pastPermit, userPk);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(MockPermit2Witness.SignatureExpired.selector, pastPermit));
        ex.executeWithPermit2(req, p, dag, 101, pastPermit, expPermitSig);
    }

    /* ═══════════════════════════════════════════════════════════════════════
       5. ADMINISTRATION, TIMELOCKS & CANCELLATION EVENTS
       ═══════════════════════════════════════════════════════════════════════ */

    function test_AdminTimelocksAndCancellationEvents() public {
        assertEq(ex.owner(), safe);

        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.OwnershipRequired.selector);
        ex.renounceOwnership();

        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        ex.addInitialAdapter(2, address(mockAdapter));

        // Ownable2Step
        vm.prank(safe);
        ex.transferOwnership(safe2);
        assertEq(ex.owner(), safe);
        vm.prank(safe2);
        ex.acceptOwnership();
        assertEq(ex.owner(), safe2);
        vm.prank(safe2);
        ex.transferOwnership(safe);
        vm.prank(safe);
        ex.acceptOwnership();

        // Schedule & cancel adapter with AdapterCancelled event
        MockRouteAdapterV3 a2 = new MockRouteAdapterV3(address(ex));
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.NoPendingChange.selector);
        ex.cancelAdapter(2);

        vm.prank(safe);
        ex.scheduleAdapter(2, address(a2));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        ex.activateAdapter(2);
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.Timelocked.selector);
        ex.activateAdapter(2);

        vm.prank(safe);
        vm.expectEmit(true, true, false, false, address(ex));
        emit AchRouteExecutorV3.AdapterCancelled(2, address(a2));
        ex.cancelAdapter(2);
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.Timelocked.selector);
        ex.activateAdapter(2);

        // Schedule & cancel protocol fee + decrease cancels pending increase
        vm.prank(safe);
        ex.scheduleProtocolFee(80);
        vm.prank(safe);
        vm.expectEmit(false, false, false, true, address(ex));
        emit AchRouteExecutorV3.ProtocolFeeCancelled(80);
        ex.cancelProtocolFee();

        vm.prank(safe);
        ex.scheduleProtocolFee(90);
        vm.prank(safe);
        vm.expectEmit(false, false, false, true, address(ex));
        emit AchRouteExecutorV3.ProtocolFeeCancelled(90);
        ex.decreaseProtocolFee(0);
        (,, uint64 ver) = ex.feeConfig();
        assertEq(ver, 2);

        // Stale feeConfigVersion rejected
        bytes memory r = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(tokenB), _payload(10000, 0, ""));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.StaleFeeConfig.selector);
        ex.execute(_req(10000), _partner0(), r);

        // Schedule & cancel fee recipient
        vm.prank(safe);
        ex.scheduleProtocolFeeRecipient(safe2);
        vm.prank(safe);
        vm.expectEmit(true, false, false, false, address(ex));
        emit AchRouteExecutorV3.FeeRecipientCancelled(safe2);
        ex.cancelProtocolFeeRecipient();

        vm.prank(safe);
        ex.scheduleProtocolFeeRecipient(safe2);
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(safe2);
        ex.acceptProtocolFeeRecipient();
        (address rec,, uint64 ver2) = ex.feeConfig();
        assertEq(rec, safe2);
        assertEq(ver2, 3);

        // Disable adapter is permanent & pause stops execution
        vm.prank(safe);
        ex.disableAdapter(1);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(address(tokenA), address(tokenB), 10000, 1, 3), _partner0(), r);

        vm.prank(safe);
        ex.pause();
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.Paused.selector);
        ex.execute(_req(address(tokenA), address(tokenB), 10000, 1, 3), _partner0(), r);
    }

    /* ═══════════════════════════════════════════════════════════════════════
       6. ALL 6 ARC V3 ADAPTERS (COMPACT & LEGACY PAYLOADS + SECURITY)
       ═══════════════════════════════════════════════════════════════════════ */

    function test_V2PairAdapterV3_CompactAndLegacyAndSecurity() public {
        MockV2Factory factory = new MockV2Factory();
        MockDirectV2Pair pair = new MockDirectV2Pair(address(tokenA), address(tokenB), 997, 1000);
        factory.setPair(address(tokenA), address(tokenB), address(pair));
        tokenA.mint(address(pair), 1_000_000);
        tokenB.mint(address(pair), 2_500_000);
        pair.sync();

        address[] memory fs = new address[](1);
        fs[0] = address(factory);
        uint32[] memory ms = new uint32[](1);
        ms[0] = 997;
        uint32[] memory ds = new uint32[](1);
        ds[0] = 1000;

        AchRouteExecutorV3 exec =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchV2PairAdapterV3 v2 = new AchV2PairAdapterV3(address(exec), fs, ms, ds);
        vm.startPrank(safe);
        exec.addInitialAdapter(2, address(v2));
        exec.activate();
        vm.stopPrank();

        tokenA.mint(user, 1_000_000);
        tokenB.mint(user, 1_000_000);
        vm.startPrank(user);
        tokenA.approve(address(exec), type(uint256).max);
        tokenB.approve(address(exec), type(uint256).max);
        vm.stopPrank();

        // 20-byte compact payload A -> B
        uint256 outB = (uint256(50000) * 997 * 2_500_000) / (1_000_000 * 1000 + 50000 * 997);
        bytes memory rCompact =
            RouteBuilderV3.singleStepLinear(0x01, 50000, 2, address(tokenB), RouteBuilderV3.packV2Pair(address(factory)));
        vm.prank(user);
        assertEq(exec.execute(_req(address(tokenA), address(tokenB), 50000, 1, 1), _partner0(), rCompact), outB);

        // 32-byte legacy payload B -> A
        uint256 outA = (uint256(30000) * 997 * 1_050_000) / ((2_500_000 - outB) * 1000 + 30000 * 997);
        bytes memory rLegacy =
            RouteBuilderV3.singleStepLinear(0x01, 30000, 2, address(tokenA), abi.encode(address(factory)));
        vm.prank(user);
        assertEq(exec.execute(_req(address(tokenB), address(tokenA), 30000, 1, 1), _partner0(), rLegacy), outA);

        // Wrong caller, invalid payload length, unknown factory, missing pool
        vm.prank(attacker);
        vm.expectRevert(RouteAdapterV3Base.NotExecutor.selector);
        v2.swap(address(tokenA), address(tokenB), 100, RouteBuilderV3.packV2Pair(address(factory)));

        bytes memory badLen = RouteBuilderV3.singleStepLinear(0x01, 100, 2, address(tokenB), hex"1234");
        vm.prank(user);
        vm.expectRevert(AchV2PairAdapterV3.InvalidPayload.selector);
        exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), badLen);

        MockV2Factory rogue = new MockV2Factory();
        bytes memory rogueR =
            RouteBuilderV3.singleStepLinear(0x01, 100, 2, address(tokenB), RouteBuilderV3.packV2Pair(address(rogue)));
        vm.prank(user);
        vm.expectRevert(AchV2PairAdapterV3.UnknownFactory.selector);
        exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), rogueR);
    }

    function test_V3PoolAdapterV3_CompactAndLegacyAndCallbackAttacks() public {
        MockV3Factory feeFactory = new MockV3Factory();
        MockSpacingPoolFactory spacingFactory = new MockSpacingPoolFactory();
        MockDirectCLPool uniPool = new MockDirectCLPool(address(tokenA), address(tokenB), UNI_CALLBACK);
        MockDirectCLPool achPool = new MockDirectCLPool(address(tokenA), address(tokenB), ACH_CALLBACK);
        feeFactory.setPool(address(tokenA), address(tokenB), 500, address(uniPool));
        spacingFactory.setPool(address(tokenA), address(tokenB), 50, address(achPool));
        tokenA.mint(address(uniPool), 100_000);
        tokenB.mint(address(uniPool), 100_000);
        tokenA.mint(address(achPool), 100_000);
        tokenB.mint(address(achPool), 100_000);

        address[] memory fs = new address[](2);
        fs[0] = address(feeFactory);
        fs[1] = address(spacingFactory);
        uint8[] memory modes = new uint8[](2);
        modes[0] = 1;
        modes[1] = 2;
        bytes4[] memory sels = new bytes4[](2);
        sels[0] = UNI_CALLBACK;
        sels[1] = ACH_CALLBACK;

        AchRouteExecutorV3 exec =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchV3PoolAdapterV3 v3 = new AchV3PoolAdapterV3(address(exec), fs, modes, sels);
        vm.startPrank(safe);
        exec.addInitialAdapter(3, address(v3));
        exec.activate();
        vm.stopPrank();

        tokenA.mint(user, 100_000);
        tokenB.mint(user, 100_000);
        vm.startPrank(user);
        tokenA.approve(address(exec), type(uint256).max);
        tokenB.approve(address(exec), type(uint256).max);
        vm.stopPrank();

        // Compact 23B payload on fee-keyed & spacing-keyed pools
        RouteBuilderV3.LinearBranch[] memory b = new RouteBuilderV3.LinearBranch[](2);
        b[0].amountIn = 1000;
        b[0].steps = new RouteBuilderV3.LinearStep[](1);
        b[0].steps[0] = RouteBuilderV3.LinearStep(3, address(tokenB), RouteBuilderV3.packV3Pool(address(feeFactory), 500));
        b[1].amountIn = 500;
        b[1].steps = new RouteBuilderV3.LinearStep[](1);
        b[1].steps[0] =
            RouteBuilderV3.LinearStep(3, address(tokenB), RouteBuilderV3.packV3Pool(address(spacingFactory), 50));

        vm.prank(user);
        assertEq(
            exec.execute(_req(address(tokenA), address(tokenB), 1500, 1, 1), _partner0(), RouteBuilderV3.encodeV3Linear(0x01, b)),
            3000
        );

        // Legacy 64B payload in opposite direction
        bytes memory legR =
            RouteBuilderV3.singleStepLinear(0x01, 700, 3, address(tokenA), abi.encode(address(spacingFactory), int24(50)));
        vm.prank(user);
        assertEq(exec.execute(_req(address(tokenB), address(tokenA), 700, 1, 1), _partner0(), legR), 1400);

        // Negative key rejected cleanly (tests int24 sign extension in 23B compact encoding!)
        bytes memory negR =
            RouteBuilderV3.singleStepLinear(0x01, 100, 3, address(tokenB), RouteBuilderV3.packV3Pool(address(spacingFactory), -1));
        vm.prank(user);
        vm.expectRevert(AchV3PoolAdapterV3.PoolNotFound.selector);
        exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), negR);

        // All callback attack modes (1=partial, 2=no callback, 3=double callback, 4=wrong selector, 5=zero out, 6=sign flip)
        bytes memory attackR =
            RouteBuilderV3.singleStepLinear(0x01, 100, 3, address(tokenB), RouteBuilderV3.packV3Pool(address(feeFactory), 500));
        for (uint8 m = 1; m <= 6; ++m) {
            uniPool.setMode(m);
            vm.prank(user);
            vm.expectRevert();
            exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), attackR);
        }
        uniPool.setMode(0);

        // Unsolicited callback from pool itself rejected
        vm.prank(address(uniPool));
        (bool ok,) = address(v3).call(abi.encodeWithSelector(UNI_CALLBACK, int256(100), int256(-200), ""));
        assertFalse(ok);
    }

    function test_V4HookAdapterV3_HooksDenialNativeUsdcAndCallbackSafety() public {
        MockPoolManager mgr = new MockPoolManager();
        AchRouteExecutorV3 exec =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchV4HookAdapterV3 v4 = new AchV4HookAdapterV3(address(exec), address(mgr), address(usdc), SCALE, safe, operator);
        vm.startPrank(safe);
        exec.addInitialAdapter(4, address(v4));
        exec.activate();
        vm.stopPrank();

        // Safe ownership + disabled renounce
        assertEq(v4.owner(), safe);
        vm.prank(safe);
        vm.expectRevert(AchV4HookAdapterV3.OwnershipRequired.selector);
        v4.renounceOwnership();

        address hook = makeAddr("hook");
        tokenB.mint(address(mgr), 10e18);
        tokenA.mint(user, 10e18);
        vm.prank(user);
        tokenA.approve(address(exec), type(uint256).max);

        bool sorted = address(tokenA) < address(tokenB);
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(sorted ? address(tokenA) : address(tokenB)),
            currency1: Currency.wrap(sorted ? address(tokenB) : address(tokenA)),
            fee: 10000,
            tickSpacing: 200,
            hooks: hook
        });
        bytes memory data = abi.encode(key, sorted, uint160(0), hex"1234");
        bytes memory r = RouteBuilderV3.singleStepLinear(0x01, 1000, 4, address(tokenB), data);

        vm.prank(user);
        assertEq(exec.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), _partner0(), r), 2000);

        // Deny hook immediately blocks
        vm.prank(safe);
        v4.setHookDenied(hook, true);
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterV3.HookDenied.selector);
        exec.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), _partner0(), r);
        vm.prank(safe);
        v4.setHookDenied(hook, false);

        // Native USDC input & output through V4 pool
        vm.deal(address(v4), 5000 * SCALE);
        vm.deal(address(mgr), 1000 ether);
        PoolKey memory natKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(tokenB)),
            fee: 500,
            tickSpacing: 10,
            hooks: address(0)
        });
        bytes memory buyR =
            RouteBuilderV3.singleStepLinear(0x01, 1000, 4, address(tokenB), abi.encode(natKey, true, uint160(0), ""));
        vm.prank(user);
        assertEq(
            exec.execute{value: 1000 * SCALE}(_req(address(0), address(tokenB), 1000 * SCALE, 1, 1), _partner0(), buyR),
            2000 * SCALE
        );

        vm.prank(user);
        tokenB.approve(address(exec), type(uint256).max);
        tokenB.mint(user, 5 * SCALE);
        bytes memory sellR = RouteBuilderV3.singleStepLinear(
            0x01, uint128(5 * SCALE), 4, address(usdc), abi.encode(natKey, false, uint160(0), "")
        );
        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 natOut = exec.execute(_req(address(tokenB), address(0), 5 * SCALE, 1, 1), _partner0(), sellR);
        assertEq(natOut, 10 * SCALE);
        assertEq(user.balance - ethBefore, 10 * SCALE);

        // Adversarial V4 callback modes
        ExecutionV4ManagerMock advMgr = new ExecutionV4ManagerMock();
        AchRouteExecutorV3 exec2 =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchV4HookAdapterV3 advV4 =
            new AchV4HookAdapterV3(address(exec2), address(advMgr), address(usdc), SCALE, safe, operator);
        vm.startPrank(safe);
        exec2.addInitialAdapter(4, address(advV4));
        exec2.activate();
        vm.stopPrank();
        tokenB.mint(address(advMgr), 100_000);
        vm.prank(user);
        tokenA.approve(address(exec2), type(uint256).max);

        PoolKey memory advKey = PoolKey({
            currency0: Currency.wrap(sorted ? address(tokenA) : address(tokenB)),
            currency1: Currency.wrap(sorted ? address(tokenB) : address(tokenA)),
            fee: 500,
            tickSpacing: 10,
            hooks: address(0)
        });
        bytes memory advR =
            RouteBuilderV3.singleStepLinear(0x01, 1000, 4, address(tokenB), abi.encode(advKey, sorted, uint160(0), ""));
        for (uint8 m = 1; m <= 4; ++m) {
            advMgr.setMode(m);
            vm.prank(user);
            vm.expectRevert();
            exec2.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), _partner0(), advR);
        }
    }

    function test_LunyaPoolAdapterV3_CompactAndLegacyAndSecurity() public {
        MockLunyaFactory factory = new MockLunyaFactory();
        MockDirectCLPool cl = new MockDirectCLPool(address(tokenA), address(tokenB), LUNYA_CALLBACK);
        MockDirectCLPool cp = new MockDirectCLPool(address(tokenA), address(tokenB), LUNYA_CALLBACK);
        factory.setPool(address(tokenA), address(tokenB), 0, address(cl));
        factory.setPool(address(tokenB), address(tokenA), 1, address(cp));
        tokenA.mint(address(cl), 100_000);
        tokenB.mint(address(cl), 100_000);
        tokenA.mint(address(cp), 100_000);
        tokenB.mint(address(cp), 100_000);

        AchRouteExecutorV3 exec =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchLunyaPoolAdapterV3 lunya = new AchLunyaPoolAdapterV3(address(exec), address(factory), LUNYA_CALLBACK);
        vm.startPrank(safe);
        exec.addInitialAdapter(5, address(lunya));
        exec.activate();
        vm.stopPrank();

        tokenA.mint(user, 100_000);
        tokenB.mint(user, 100_000);
        vm.startPrank(user);
        tokenA.approve(address(exec), type(uint256).max);
        tokenB.approve(address(exec), type(uint256).max);
        vm.stopPrank();

        // Compact 21B & Legacy 64B split
        RouteBuilderV3.LinearBranch[] memory b = new RouteBuilderV3.LinearBranch[](2);
        b[0].amountIn = 600;
        b[0].steps = new RouteBuilderV3.LinearStep[](1);
        b[0].steps[0] = RouteBuilderV3.LinearStep(5, address(tokenB), RouteBuilderV3.packLunya(address(factory), 0));
        b[1].amountIn = 400;
        b[1].steps = new RouteBuilderV3.LinearStep[](1);
        b[1].steps[0] = RouteBuilderV3.LinearStep(5, address(tokenB), abi.encode(address(factory), uint8(1)));

        vm.prank(user);
        assertEq(
            exec.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), _partner0(), RouteBuilderV3.encodeV3Linear(0x01, b)),
            2000
        );

        // Callback attacks
        bytes memory goR =
            RouteBuilderV3.singleStepLinear(0x01, 100, 5, address(tokenB), RouteBuilderV3.packLunya(address(factory), 0));
        for (uint8 m = 1; m <= 5; ++m) {
            cl.setMode(m);
            vm.prank(user);
            vm.expectRevert();
            exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), goR);
        }
        cl.setMode(0);

        // PoolType > 2 rejected
        bytes memory badType =
            RouteBuilderV3.singleStepLinear(0x01, 100, 5, address(tokenB), RouteBuilderV3.packLunya(address(factory), 3));
        vm.prank(user);
        vm.expectRevert(AchLunyaPoolAdapterV3.PoolNotFound.selector);
        exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), badType);
    }

    function test_VirtualsBondingAdapterV3_0B_20B_32B_AndPartialPull() public {
        MockERC20 asset = new MockERC20("VIRTUAL", "VIRTUAL", 18);
        MockERC20 launch = new MockERC20("Launch", "LAUNCH", 18);
        MockVirtualsFactory vf = new MockVirtualsFactory();
        MockVirtualsRouter vr = new MockVirtualsRouter(address(asset), sink);
        MockVirtualsBonding vb = new MockVirtualsBonding(address(vr));
        MockVirtualsPair vp = new MockVirtualsPair();
        vf.setPair(address(launch), address(asset), address(vp));
        vr.setCurve(address(launch), 1_000_000_000e18, 6_000e18);
        launch.mint(address(vr), 1_000_000_000e18);
        asset.mint(address(vr), 200e18);
        vb.setTrading(address(launch), true);

        AchRouteExecutorV3 exec =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchVirtualsBondingAdapterV3 va =
            new AchVirtualsBondingAdapterV3(address(exec), address(vb), address(vr), address(vf), address(asset));
        vm.startPrank(safe);
        exec.addInitialAdapter(6, address(va));
        exec.activate();
        vm.stopPrank();

        asset.mint(user, 100e18);
        vm.startPrank(user);
        asset.approve(address(exec), type(uint256).max);
        launch.approve(address(exec), type(uint256).max);
        vm.stopPrank();

        // 0-byte payload buy
        uint256 expBuy = vr.quoteBuy(address(launch), 10e18);
        bytes memory r0 = RouteBuilderV3.singleStepLinear(0x01, uint128(10e18), 6, address(launch), "");
        vm.prank(user);
        assertEq(exec.execute(_req(address(asset), address(launch), 10e18, 1, 1), _partner0(), r0), expBuy);
        assertEq(asset.allowance(address(va), address(vr)), 0);

        // 20-byte payload sell
        uint256 expSell = vr.quoteSell(address(launch), expBuy);
        bytes memory r20 =
            RouteBuilderV3.singleStepLinear(0x01, uint128(expBuy), 6, address(asset), abi.encodePacked(address(vb)));
        vm.prank(user);
        assertEq(exec.execute(_req(address(launch), address(asset), expBuy, 1, 1), _partner0(), r20), expSell);

        // 32-byte payload buy
        uint256 expBuy2 = vr.quoteBuy(address(launch), 5e18);
        bytes memory r32 =
            RouteBuilderV3.singleStepLinear(0x01, uint128(5e18), 6, address(launch), abi.encode(address(vb)));
        vm.prank(user);
        assertEq(exec.execute(_req(address(asset), address(launch), 5e18, 1, 1), _partner0(), r32), expBuy2);

        // Mode 1: partial pull -> PartialInput; Mode 2: zero output -> ZeroOutput; wrong bonding -> InvalidPayload
        vr.setMode(1);
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterV3.PartialInput.selector);
        exec.execute(_req(address(asset), address(launch), 10e18, 1, 1), _partner0(), r0);
        vr.setMode(2);
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterV3.ZeroOutput.selector);
        exec.execute(_req(address(asset), address(launch), 10e18, 1, 1), _partner0(), r0);
        vr.setMode(0);

        bytes memory badB =
            RouteBuilderV3.singleStepLinear(0x01, uint128(5e18), 6, address(launch), abi.encodePacked(attacker));
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterV3.InvalidPayload.selector);
        exec.execute(_req(address(asset), address(launch), 5e18, 1, 1), _partner0(), badB);
    }

    function test_InfinityCLAdapterV3_CompactAndLegacyAndVaultSafety() public {
        InfinityVaultMock vault = new InfinityVaultMock();
        InfinityCLManagerMock mgr = new InfinityCLManagerMock(address(vault));
        vault.setManager(address(mgr));

        AchRouteExecutorV3 exec =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchInfinityCLAdapterV3 icl = new AchInfinityCLAdapterV3(address(exec), address(mgr), address(vault));
        vm.startPrank(safe);
        exec.addInitialAdapter(8, address(icl));
        exec.activate();
        vm.stopPrank();

        tokenA.mint(address(vault), 1_000_000);
        tokenB.mint(address(vault), 1_000_000);
        tokenA.mint(user, 100_000);
        tokenB.mint(user, 100_000);
        vm.startPrank(user);
        tokenA.approve(address(exec), type(uint256).max);
        tokenB.approve(address(exec), type(uint256).max);
        vm.stopPrank();

        bytes32 params = bytes32(uint256(10) << 16);
        (address t0, address t1) =
            address(tokenA) < address(tokenB) ? (address(tokenA), address(tokenB)) : (address(tokenB), address(tokenA));
        InfinityCLPoolKey memory key = InfinityCLPoolKey({
            currency0: Currency.wrap(t0),
            currency1: Currency.wrap(t1),
            hooks: address(0),
            poolManager: address(mgr),
            fee: 500,
            parameters: params
        });

        // Compact 55B payload A -> B
        bytes memory r55 = RouteBuilderV3.singleStepLinear(
            0x01, 1000, 8, address(tokenB), RouteBuilderV3.packInfinityCL(500, params, 0)
        );
        vm.prank(user);
        assertEq(exec.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), _partner0(), r55), 2000);

        // Legacy 224B payload B -> A
        bytes memory r224 =
            RouteBuilderV3.singleStepLinear(0x01, 500, 8, address(tokenA), RouteBuilderV3.encodeInfinityCL(key, 0));
        vm.prank(user);
        assertEq(exec.execute(_req(address(tokenB), address(tokenA), 500, 1, 1), _partner0(), r224), 1000);

        // Two Infinity CL steps in one transaction (A -> C -> B, clearing transient context between steps)
        tokenC.mint(address(vault), 1_000_000);
        RouteBuilderV3.LinearBranch[] memory b2 = new RouteBuilderV3.LinearBranch[](1);
        b2[0].amountIn = 1000;
        b2[0].steps = new RouteBuilderV3.LinearStep[](2);
        b2[0].steps[0] = RouteBuilderV3.LinearStep(8, address(tokenC), RouteBuilderV3.packInfinityCL(500, params, 0));
        b2[0].steps[1] = RouteBuilderV3.LinearStep(8, address(tokenB), RouteBuilderV3.packInfinityCL(500, params, 0));
        vm.prank(user);
        assertEq(
            exec.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), _partner0(), RouteBuilderV3.encodeV3Linear(0x01, b2)),
            4000
        );

        // Rejects hooks, dynamic fee (>= 1e6), bad params, and vault/manager attack modes
        InfinityCLPoolKey memory hookKey = key;
        hookKey.hooks = attacker;
        bytes memory rHook =
            RouteBuilderV3.singleStepLinear(0x01, 100, 8, address(tokenB), RouteBuilderV3.encodeInfinityCL(hookKey, 0));
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterV3.UnsupportedHookOrFee.selector);
        exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), rHook);

        for (uint8 m = 1; m <= 7; ++m) {
            if (m <= 5) {
                mgr.setMode(m);
                vm.prank(user);
                vm.expectRevert();
                exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), r55);
                mgr.setMode(0);
            }
            vault.setMode(m);
            vm.prank(user);
            vm.expectRevert();
            exec.execute(_req(address(tokenA), address(tokenB), 100, 1, 1), _partner0(), r55);
            vault.setMode(0);
        }
    }

    /* ═══════════════════════════════════════════════════════════════════════
       7. FUZZ TESTS
       ═══════════════════════════════════════════════════════════════════════ */

    function testFuzz_DagConservationAndFees(
        uint64 rawAmount,
        uint16 rawSplitBps,
        uint16 rawInterShareBps,
        uint16 protoBps,
        uint16 partBps
    ) public {
        uint256 amountIn = bound(uint256(rawAmount), 10_000, 1e12);
        uint256 split1 = bound(uint256(rawSplitBps), 1, 9999);
        uint256 part1In = Math.mulDiv(amountIn, split1, 10000);
        if (part1In == 0) part1In = 1;
        uint256 part2In = amountIn - part1In;
        uint16 interShare = uint16(bound(uint256(rawInterShareBps), 1, 9999));
        uint16 pBps = uint16(bound(uint256(protoBps), 0, 100));
        uint16 prtBps = uint16(bound(uint256(partBps), 0, 100));

        AchRouteExecutorV3 fEx =
            new AchRouteExecutorV3(safe, operator, safe, pBps, address(usdc), SCALE, address(permit2));
        MockRouteAdapterV3 fAdapter = new MockRouteAdapterV3(address(fEx));
        vm.startPrank(safe);
        fEx.addInitialAdapter(1, address(fAdapter));
        fEx.activate();
        vm.stopPrank();

        tokenA.mint(user, amountIn);
        vm.prank(user);
        tokenA.approve(address(fEx), amountIn);

        address[] memory inter = new address[](1);
        inter[0] = address(tokenC);
        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](4);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, uint16(split1), _payload(10000, 0, ""));
        steps[1] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(12000, 0, ""));
        steps[2] = RouteBuilderV3.DagStep(1, 2, 1, interShare, _payload(10000, 0, ""));
        steps[3] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));

        bytes memory dag = RouteBuilderV3.encodeV3Dag(0x01, inter, steps);
        AchRouteExecutorV3.SwapRequest memory req = _req(address(tokenA), address(tokenB), amountIn, 1, 1);
        AchRouteExecutorV3.PartnerFeeConfig memory p =
            prtBps == 0 ? _partner0() : AchRouteExecutorV3.PartnerFeeConfig(partner, prtBps);

        uint256 safeBefore = tokenB.balanceOf(safe);
        uint256 partBefore = tokenB.balanceOf(partner);
        uint256 userBefore = tokenB.balanceOf(user);

        vm.prank(user);
        uint256 netOut = fEx.execute(req, p, dag);

        uint256 totalC = part1In + (part2In * 12000) / 10000;
        uint256 fSafe = (totalC * pBps) / 10000;
        uint256 fPart = (totalC * prtBps) / 10000;
        uint256 expectedNet = totalC - fSafe - fPart;

        assertEq(netOut, expectedNet);
        assertEq(tokenB.balanceOf(user) - userBefore, expectedNet);
        assertEq(tokenB.balanceOf(safe) - safeBefore, fSafe);
        assertEq(tokenB.balanceOf(partner) - partBefore, fPart);
        assertEq(tokenA.balanceOf(address(fEx)), 0);
        assertEq(tokenC.balanceOf(address(fEx)), 0);
        assertEq(tokenB.balanceOf(address(fEx)), 0);
    }

    /* ═══════════════════════════════════════════════════════════════════════
       8. GAS BENCHMARK: AchRouteExecutorV3 + V3 ADAPTERS vs V2
       ═══════════════════════════════════════════════════════════════════════ */

    function test_GasBenchmark_V3vsV2_SingleFourBranchAndDagMerge() public {
        // Deploy fresh V2 and V3 stacks side-by-side with real V2Pair & V3Pool adapters
        MockV2Factory v2f = new MockV2Factory();
        MockV3Factory v3f = new MockV3Factory();

        MockDirectV2Pair pairAC = new MockDirectV2Pair(address(tokenA), address(tokenC), 997, 1000);
        v2f.setPair(address(tokenA), address(tokenC), address(pairAC));
        tokenA.mint(address(pairAC), 10_000_000);
        tokenC.mint(address(pairAC), 10_000_000);
        pairAC.sync();

        MockDirectCLPool poolAC = new MockDirectCLPool(address(tokenA), address(tokenC), UNI_CALLBACK);
        v3f.setPool(address(tokenA), address(tokenC), 500, address(poolAC));
        MockDirectCLPool poolCB = new MockDirectCLPool(address(tokenC), address(tokenB), UNI_CALLBACK);
        v3f.setPool(address(tokenC), address(tokenB), 3000, address(poolCB));
        MockDirectCLPool poolAB = new MockDirectCLPool(address(tokenA), address(tokenB), UNI_CALLBACK);
        v3f.setPool(address(tokenA), address(tokenB), 500, address(poolAB));

        tokenA.mint(address(poolAC), 10_000_000);
        tokenC.mint(address(poolAC), 10_000_000);
        tokenC.mint(address(poolCB), 10_000_000);
        tokenB.mint(address(poolCB), 10_000_000);
        tokenA.mint(address(poolAB), 10_000_000);
        tokenB.mint(address(poolAB), 10_000_000);

        address[] memory v2fs = new address[](1);
        v2fs[0] = address(v2f);
        uint32[] memory mults = new uint32[](1);
        mults[0] = 997;
        uint32[] memory denoms = new uint32[](1);
        denoms[0] = 1000;

        address[] memory v3fs = new address[](1);
        v3fs[0] = address(v3f);
        uint8[] memory kms = new uint8[](1);
        kms[0] = 1;
        bytes4[] memory sels = new bytes4[](1);
        sels[0] = UNI_CALLBACK;

        AchRouteExecutorV2 exV2 = new AchRouteExecutorV2(safe, 25, address(usdc), SCALE);
        AchV2PairAdapterV2 v2a_v2 = new AchV2PairAdapterV2(address(exV2), v2fs, mults, denoms);
        AchV3PoolAdapterV2 v3a_v2 = new AchV3PoolAdapterV2(address(exV2), v3fs, kms, sels);
        exV2.addInitialAdapter(2, address(v2a_v2));
        exV2.addInitialAdapter(3, address(v3a_v2));
        exV2.activate();

        AchRouteExecutorV3 exV3 =
            new AchRouteExecutorV3(safe, operator, safe, 25, address(usdc), SCALE, address(permit2));
        AchV2PairAdapterV3 v2a_v3 = new AchV2PairAdapterV3(address(exV3), v2fs, mults, denoms);
        AchV3PoolAdapterV3 v3a_v3 = new AchV3PoolAdapterV3(address(exV3), v3fs, kms, sels);
        vm.startPrank(safe);
        exV3.addInitialAdapter(2, address(v2a_v3));
        exV3.addInitialAdapter(3, address(v3a_v3));
        exV3.activate();
        vm.stopPrank();

        tokenA.mint(user, 10_000_000);
        vm.startPrank(user);
        tokenA.approve(address(exV2), type(uint256).max);
        tokenA.approve(address(exV3), type(uint256).max);
        vm.stopPrank();

        // Warm user/safe tokenB slots so cold-storage SSTORE doesn't skew whichever runs first
        tokenB.mint(user, 1);
        tokenB.mint(safe, 1);

        // Benchmark 1: 1-leg CL swap (23B compact vs 64B ABI)
        bytes memory r1V2 = RouteBuilderV3.singleStepV2Linear(10000, 3, address(tokenB), abi.encode(address(v3f), int24(500)));
        bytes memory r1V3 = RouteBuilderV3.singleStepLinear(
            0x01, 10000, 3, address(tokenB), RouteBuilderV3.packV3Pool(address(v3f), 500)
        );

        AchRouteExecutorV2.SwapRequest memory reqV2 =
            AchRouteExecutorV2.SwapRequest(address(tokenA), address(tokenB), user, 10000, 1, block.timestamp + 10, 1);
        AchRouteExecutorV2.PartnerFeeConfig memory pV2 = AchRouteExecutorV2.PartnerFeeConfig(address(0), 0);
        AchRouteExecutorV3.SwapRequest memory reqV3 = _req(10000);
        AchRouteExecutorV3.PartnerFeeConfig memory pV3 = _partner0();

        vm.prank(user);
        uint256 g = gasleft();
        exV2.execute(reqV2, pV2, r1V2);
        uint256 gas1V2 = g - gasleft();

        vm.prank(user);
        g = gasleft();
        exV3.execute(reqV3, pV3, r1V3);
        uint256 gas1V3 = g - gasleft();

        // Benchmark 2: 4-branch split on A -> B (per-branch pull V2 vs single-pull V3 + compact calldata)
        RouteBuilderV3.LinearBranch[] memory b4V2 = new RouteBuilderV3.LinearBranch[](4);
        RouteBuilderV3.LinearBranch[] memory b4V3 = new RouteBuilderV3.LinearBranch[](4);
        for (uint256 i; i < 4; ++i) {
            b4V2[i].amountIn = 2500;
            b4V2[i].steps = new RouteBuilderV3.LinearStep[](1);
            b4V2[i].steps[0] = RouteBuilderV3.LinearStep(3, address(tokenB), abi.encode(address(v3f), int24(500)));

            b4V3[i].amountIn = 2500;
            b4V3[i].steps = new RouteBuilderV3.LinearStep[](1);
            b4V3[i].steps[0] = RouteBuilderV3.LinearStep(3, address(tokenB), RouteBuilderV3.packV3Pool(address(v3f), 500));
        }
        bytes memory r4V2 = RouteBuilderV3.encodeV2Linear(b4V2);
        bytes memory r4V3 = RouteBuilderV3.encodeV3Linear(0x01, b4V3);

        vm.prank(user);
        g = gasleft();
        exV2.execute(AchRouteExecutorV2.SwapRequest(address(tokenA), address(tokenB), user, 10000, 1, block.timestamp + 10, 1), AchRouteExecutorV2.PartnerFeeConfig(address(0), 0), r4V2);
        uint256 gas4V2 = g - gasleft();

        vm.prank(user);
        g = gasleft();
        exV3.execute(_req(10000), _partner0(), r4V3);
        uint256 gas4V3 = g - gasleft();

        // Benchmark 3: 3-split 2-hop diamond merge (A -> C across 3 paths -> B):
        // V2 linear must repeat C -> B 3 times (6 pool hits + 3 pulls); V3 DAG executes C -> B ONCE (4 pool hits + 1 pull)!
        RouteBuilderV3.LinearBranch[] memory dV2 = new RouteBuilderV3.LinearBranch[](3);
        for (uint256 i; i < 3; ++i) {
            dV2[i].amountIn = i == 2 ? uint128(3334) : uint128(3333);
            dV2[i].steps = new RouteBuilderV3.LinearStep[](2);
            dV2[i].steps[0] = i == 0
                ? RouteBuilderV3.LinearStep(2, address(tokenC), abi.encode(address(v2f)))
                : RouteBuilderV3.LinearStep(3, address(tokenC), abi.encode(address(v3f), int24(500)));
            dV2[i].steps[1] = RouteBuilderV3.LinearStep(3, address(tokenB), abi.encode(address(v3f), int24(3000)));
        }
        bytes memory rDagV2 = RouteBuilderV3.encodeV2Linear(dV2);

        address[] memory inter = new address[](1);
        inter[0] = address(tokenC);
        RouteBuilderV3.DagStep[] memory dSteps = new RouteBuilderV3.DagStep[](4);
        dSteps[0] = RouteBuilderV3.DagStep(0, 1, 2, 3333, RouteBuilderV3.packV2Pair(address(v2f)));
        dSteps[1] = RouteBuilderV3.DagStep(0, 1, 3, 5000, RouteBuilderV3.packV3Pool(address(v3f), 500));
        dSteps[2] = RouteBuilderV3.DagStep(0, 1, 3, 10000, RouteBuilderV3.packV3Pool(address(v3f), 500));
        dSteps[3] = RouteBuilderV3.DagStep(1, 2, 3, 10000, RouteBuilderV3.packV3Pool(address(v3f), 3000));
        bytes memory rDagV3 = RouteBuilderV3.encodeV3Dag(0x01, inter, dSteps);

        vm.prank(user);
        g = gasleft();
        exV2.execute(AchRouteExecutorV2.SwapRequest(address(tokenA), address(tokenB), user, 10000, 1, block.timestamp + 10, 1), AchRouteExecutorV2.PartnerFeeConfig(address(0), 0), rDagV2);
        uint256 gasDagV2 = g - gasleft();

        vm.prank(user);
        g = gasleft();
        exV3.execute(_req(10000), _partner0(), rDagV3);
        uint256 gasDagV3 = g - gasleft();

        emit log_named_uint("1-leg V2 gas", gas1V2);
        emit log_named_uint("1-leg V3 gas", gas1V3);
        emit log_named_uint("1-leg route bytes V2 vs V3", r1V2.length);
        emit log_named_uint("1-leg route bytes V3", r1V3.length);

        emit log_named_uint("4-branch V2 gas", gas4V2);
        emit log_named_uint("4-branch V3 (single-pull) gas", gas4V3);
        emit log_named_uint("4-branch route bytes V2", r4V2.length);
        emit log_named_uint("4-branch route bytes V3", r4V3.length);

        emit log_named_uint("3-split 2-hop V2 linear gas", gasDagV2);
        emit log_named_uint("3-split 2-hop V3 DAG merge gas", gasDagV3);
        emit log_named_uint("3-split 2-hop route bytes V2", rDagV2.length);
        emit log_named_uint("3-split 2-hop route bytes V3", rDagV3.length);

        assertLt(gas4V3, gas4V2);
        assertLt(gasDagV3, gasDagV2);
        assertLt(rDagV3.length, rDagV2.length);
    }

    /* ═══════════════════════════════════════════════════════════════════════
       9. OWNER (SAFE) + OPERATOR (EOA) ROLE SPLIT & UNIFIED V4 DAG > UINT128
       ═══════════════════════════════════════════════════════════════════════ */

    function test_RoleSplit_ExecutorOperatorAndSafeExclusivity() public {
        // Fresh paused executor with operator set
        vm.expectEmit(true, true, false, false);
        emit AchRouteExecutorV3.OperatorUpdated(address(0), operator);
        AchRouteExecutorV3 roleEx =
            new AchRouteExecutorV3(safe, operator, safe, 25, address(usdc), SCALE, address(permit2));
        assertEq(roleEx.operator(), operator);

        // Safe-only mode (initialOperator == address(0)) allowed
        AchRouteExecutorV3 safeOnly =
            new AchRouteExecutorV3(safe, address(0), safe, 25, address(usdc), SCALE, address(permit2));
        assertEq(safeOnly.operator(), address(0));

        // Constructor rejects invalid initialOperator
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        new AchRouteExecutorV3(safe, address(usdc), safe, 25, address(usdc), SCALE, address(permit2));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        new AchRouteExecutorV3(safe, address(permit2), safe, 25, address(usdc), SCALE, address(permit2));

        MockRouteAdapterV3 a1 = new MockRouteAdapterV3(address(roleEx));
        MockRouteAdapterV3 a2 = new MockRouteAdapterV3(address(roleEx));

        // Operator CAN addInitialAdapter while !initialized and activate initial launch with ZERO Safe tx!
        vm.prank(operator);
        roleEx.addInitialAdapter(1, address(a1));

        // Attacker CANNOT addInitialAdapter or activate
        vm.prank(attacker);
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.addInitialAdapter(2, address(a2));
        vm.prank(attacker);
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.activate();

        // Operator completes initial activation -> permanently seals addInitialAdapter & post-init activate()
        vm.prank(operator);
        roleEx.activate();
        assertTrue(roleEx.initialized());
        assertFalse(roleEx.paused());

        vm.prank(operator);
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        roleEx.addInitialAdapter(2, address(a2));

        // Operator CAN scheduleAdapter, cancelAdapter, pause
        vm.prank(operator);
        roleEx.scheduleAdapter(2, address(a2));
        vm.prank(operator);
        roleEx.cancelAdapter(2);

        vm.prank(operator);
        roleEx.scheduleAdapter(2, address(a2));
        vm.warp(block.timestamp + 2 days + 1);

        // Neither Operator nor Attacker can activateAdapter even after 48h timelock!
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.activateAdapter(2);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        roleEx.activateAdapter(2);

        // Safe finalizes activateAdapter(2)
        vm.prank(safe);
        roleEx.activateAdapter(2);

        // Operator CAN pause, CANNOT unpause via activate() once initialized (Safe ONLY!) or disableAdapter
        vm.prank(operator);
        roleEx.pause();
        assertTrue(roleEx.paused());

        vm.prank(operator);
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.activate();

        vm.prank(safe);
        roleEx.activate();
        assertFalse(roleEx.paused());

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.disableAdapter(2);

        // Operator CANNOT touch protocol fee, recipient, setOperator, or transferOwnership
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.decreaseProtocolFee(0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.scheduleProtocolFee(50);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.cancelProtocolFee();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.executeProtocolFee();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.scheduleProtocolFeeRecipient(safe2);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.cancelProtocolFeeRecipient();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.setOperator(operator2);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.transferOwnership(attacker);
        vm.stopPrank();

        // Schedule protocol fee as Safe, advance 48h -> Operator and Attacker CANNOT executeProtocolFee!
        vm.prank(safe);
        roleEx.scheduleProtocolFee(50);
        vm.warp(block.timestamp + 2 days + 1);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        roleEx.executeProtocolFee();
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        roleEx.executeProtocolFee();

        vm.prank(safe);
        roleEx.executeProtocolFee();
        (, uint16 bps,) = roleEx.feeConfig();
        assertEq(bps, 50);

        // Attacker CANNOT pause, scheduleAdapter, or cancelAdapter
        vm.startPrank(attacker);
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.pause();
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.scheduleAdapter(3, address(a1));
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.cancelAdapter(2);
        vm.stopPrank();

        // Safe setOperator guards & rotation/revocation
        vm.startPrank(safe);
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        roleEx.setOperator(address(roleEx));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        roleEx.setOperator(address(usdc));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        roleEx.setOperator(address(permit2));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        roleEx.setOperator(address(a1));

        // _checkAdapter rejects current operator as adapter
        vm.etch(operator2, hex"00");
        vm.expectEmit(true, true, false, false, address(roleEx));
        emit AchRouteExecutorV3.OperatorUpdated(operator, operator2);
        roleEx.setOperator(operator2);
        vm.expectRevert(AchRouteExecutorV3.InvalidAdapter.selector);
        roleEx.scheduleAdapter(3, operator2);
        vm.stopPrank();

        // Old operator loses pause permission; new operator works; revoking to address(0) removes it
        vm.prank(operator);
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.pause();

        vm.prank(operator2);
        roleEx.pause();
        vm.prank(safe);
        roleEx.activate();

        vm.prank(safe);
        roleEx.setOperator(address(0));
        assertEq(roleEx.operator(), address(0));
        vm.prank(operator2);
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        roleEx.pause();

        // Verify Slot 2 _feeConfig packing is preserved and separate from operator
        bytes32 slot2 = vm.load(address(roleEx), bytes32(uint256(2)));
        assertEq(address(uint160(uint256(slot2))), safe);
        assertEq(uint16(uint256(slot2) >> 160), 50);
    }

    function test_RoleSplit_V4HookAdapterDenyOnlyOperator() public {
        MockPoolManager mgr = new MockPoolManager();
        AchRouteExecutorV3 exec =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchV4HookAdapterV3 v4 = new AchV4HookAdapterV3(address(exec), address(mgr), address(usdc), SCALE, safe, operator);
        vm.startPrank(safe);
        exec.addInitialAdapter(4, address(v4));
        exec.activate();
        vm.stopPrank();

        address hook = makeAddr("hook");
        assertEq(v4.operator(), operator);

        // Operator CAN deny hook (denied == true)
        vm.prank(operator);
        vm.expectEmit(true, false, false, true, address(v4));
        emit AchV4HookAdapterV3.HookDeniedSet(hook, true);
        v4.setHookDenied(hook, true);
        assertTrue(v4.deniedHook(hook));

        // Operator CANNOT un-deny hook (denied == false)!
        vm.prank(operator);
        vm.expectRevert(AchV4HookAdapterV3.Unauthorized.selector);
        v4.setHookDenied(hook, false);

        // Attacker CANNOT deny or un-deny
        vm.prank(attacker);
        vm.expectRevert(AchV4HookAdapterV3.Unauthorized.selector);
        v4.setHookDenied(hook, true);

        // Operator CANNOT sweepNativeDust, setOperator, or transferOwnership
        vm.deal(address(v4), 100);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        v4.sweepNativeDust(safe);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        v4.setOperator(operator2);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        v4.transferOwnership(attacker);

        // Safe CAN un-deny hook and rotate/revoke operator
        vm.prank(safe);
        v4.setHookDenied(hook, false);
        assertFalse(v4.deniedHook(hook));

        vm.startPrank(safe);
        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        v4.setOperator(address(v4));
        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        v4.setOperator(address(exec));
        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        v4.setOperator(address(mgr));
        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        v4.setOperator(address(usdc));

        v4.setOperator(operator2);
        assertEq(v4.operator(), operator2);
        v4.setOperator(address(0));
        assertEq(v4.operator(), address(0));
        vm.stopPrank();

        vm.prank(operator2);
        vm.expectRevert(AchV4HookAdapterV3.Unauthorized.selector);
        v4.setHookDenied(hook, true);
    }

    function test_UnifiedDagV4_AboveUint128MaxAndZeroDustRootAndArgusPerStep() public {
        // 1. amountIn strictly > type(uint128).max (previously impossible in v4 DAG root branch!)
        uint256 hugeAmount = uint256(type(uint128).max) + 1e18 + 7; // odd > 2^128
        tokenA.mint(user, hugeAmount);
        vm.prank(user);
        tokenA.approve(address(ex), type(uint256).max);

        address[] memory inter = new address[](1);
        inter[0] = address(tokenC);
        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](3);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, 5000, _payload(10000, 0, ""));
        steps[1] = RouteBuilderV3.DagStep(0, 1, 1, 10000, _payload(10000, 0, ""));
        steps[2] = RouteBuilderV3.DagStep(1, 2, 1, 10000, _payload(10000, 0, ""));
        bytes memory dagHuge = RouteBuilderV3.encodeV3Dag(0x01, inter, steps);

        uint256 expectedFee = Math.mulDiv(hugeAmount, 25, 10000);
        uint256 expectedNet = hugeAmount - expectedFee;
        uint256 bBefore = tokenB.balanceOf(user);
        vm.prank(user);
        uint256 net = ex.execute(_req(address(tokenA), address(tokenB), hugeAmount, expectedNet, 1), _partner0(), dagHuge);
        assertEq(net, expectedNet);
        assertEq(tokenB.balanceOf(user) - bBefore, expectedNet);
        assertEq(tokenA.balanceOf(address(ex)), 0);
        assertEq(tokenC.balanceOf(address(ex)), 0);
        assertEq(tokenB.balanceOf(address(ex)), 0);

        // 2. Unified v4 DAG per-step pull (flags == 0) protects ARGUS-style surplus tax tokens on root splits
        MockSurplusTaxToken tax = new MockSurplusTaxToken();
        tax.setPair(sink, true);
        AchRouteExecutorV3 argusEx =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        MockPairPayingAdapterV3 pairAdapter = new MockPairPayingAdapterV3(address(argusEx), sink);
        vm.startPrank(safe);
        argusEx.addInitialAdapter(1, address(pairAdapter));
        argusEx.activate();
        vm.stopPrank();

        tax.mint(user, 30000);
        vm.prank(user);
        tax.approve(address(argusEx), 30000);

        address[] memory emptyInter = new address[](0);
        RouteBuilderV3.DagStep[] memory argusSteps = new RouteBuilderV3.DagStep[](2);
        argusSteps[0] = RouteBuilderV3.DagStep(0, 1, 1, 3333, "");
        argusSteps[1] = RouteBuilderV3.DagStep(0, 1, 1, 10000, "");
        bytes memory dagPerStep = RouteBuilderV3.encodeV3Dag(0x00, emptyInter, argusSteps);

        vm.prank(user);
        uint256 netArgus = argusEx.execute(_req(address(tax), address(tokenB), 30000, 1, 1), _partner0(), dagPerStep);
        assertEq(netArgus, 30000);
        assertEq(tax.balanceOf(tax.TAX()), 0);
        assertEq(tax.balanceOf(sink), 30000);
    }
}
