// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchV2PairAdapterBase} from "../src/adapters/AchV2PairAdapterBase.sol";
import {AchV3PoolAdapterBase} from "../src/adapters/AchV3PoolAdapterBase.sol";
import {AchSolidlyV2AdapterBase} from "../src/adapters/AchSolidlyV2AdapterBase.sol";
import {
    MockERC20,
    MockWETH9,
    MockFeeOnTransferToken,
    MockSurplusTaxToken,
    MockEthRejectingContract,
    MockReenteringTarget,
    MockPermit2Witness,
    MockStrangerPayer,
    MockStepAdapter
} from "./mocks/BaseTestMocks.sol";
import {MockV2Factory, MockV2Pair} from "./mocks/DexMocks.sol";

contract AchRouteExecutorBaseTest is Test {
    address internal safe;
    address internal op = address(0x0F01);
    address internal newOp = address(0x0F02);
    address internal partnerAddr = address(0xBEEF);
    address internal user;
    uint256 internal userPk = 0xA11CE;
    address internal stranger = address(0xBAD);

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    AchRouteExecutorBase internal executor;
    MockStepAdapter internal stepAdapter;
    AchV2PairAdapterBase internal v2Adapter;
    MockV2Factory internal v2Factory;

    MockERC20 internal usdc;
    MockERC20 internal dai;
    MockERC20 internal midToken;

    uint16 internal constant ADAPTER_MOCK = 1;
    uint16 internal constant ADAPTER_V2 = 2;

    event AdapterScheduled(uint16 indexed id, address indexed implementation, uint48 validAt);
    event AdapterCancelled(uint16 indexed id, address indexed implementation);
    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event PauseSet(bool paused);
    event ProtocolFeeCancelled(uint16 bps);
    event FeeRecipientCancelled(address indexed recipient);
    event Executed(
        address indexed payer,
        address indexed recipient,
        address indexed tokenOut,
        address tokenIn,
        uint256 amountIn,
        uint256 grossOut,
        uint256 netOut,
        uint256 protocolFee,
        address partnerRecipient,
        uint256 partnerFee,
        bytes32 routeHash
    );

    function setUp() public {
        user = vm.addr(userPk);
        safe = address(new MockEthRejectingContract()); // proves Base Safe never fails WETH fees on ETH outputs

        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        executor = new AchRouteExecutorBase(safe, op, safe, 25, address(weth), address(permit2)); // 25 bps protocol fee

        stepAdapter = new MockStepAdapter(address(executor));
        v2Factory = new MockV2Factory();
        address[] memory v2Factories = new address[](1);
        v2Factories[0] = address(v2Factory);
        uint32[] memory mults = new uint32[](1);
        mults[0] = 997;
        uint32[] memory denoms = new uint32[](1);
        denoms[0] = 1000;
        v2Adapter = new AchV2PairAdapterBase(address(executor), v2Factories, mults, denoms);

        usdc = new MockERC20("USD Coin", "USDC", 6);
        dai = new MockERC20("Dai Stablecoin", "DAI", 18);
        midToken = new MockERC20("Mid Token", "MID", 18);

        vm.startPrank(safe);
        executor.addInitialAdapter(ADAPTER_MOCK, address(stepAdapter));
        executor.addInitialAdapter(ADAPTER_V2, address(v2Adapter));
        executor.activate();
        vm.stopPrank();

        vm.deal(user, 100 ether);
        usdc.mint(user, 1_000_000e6);
        dai.mint(user, 1_000_000e18);
        vm.prank(user);
        weth.deposit{value: 20 ether}();

        vm.startPrank(user);
        usdc.approve(address(executor), type(uint256).max);
        dai.approve(address(executor), type(uint256).max);
        weth.approve(address(executor), type(uint256).max);
        usdc.approve(address(permit2), type(uint256).max);
        dai.approve(address(permit2), type(uint256).max);
        weth.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    // ── Route Builders ──────────────────────────────────────────────────────────────────────

    function _linearSingleStep(uint8 flags, uint128 amountIn, uint16 adapterId, address tokenOut, bytes memory stepData)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            uint8(3),
            flags,
            uint8(1),
            amountIn,
            uint8(1),
            adapterId,
            tokenOut,
            uint16(stepData.length),
            stepData
        );
    }

    function _linearTwoBranches(
        uint8 flags,
        uint128 amt1,
        uint16 id1,
        address out1,
        bytes memory data1,
        uint128 amt2,
        uint16 id2,
        address out2,
        bytes memory data2
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(
            uint8(3),
            flags,
            uint8(2),
            amt1,
            uint8(1),
            id1,
            out1,
            uint16(data1.length),
            data1,
            amt2,
            uint8(1),
            id2,
            out2,
            uint16(data2.length),
            data2
        );
    }

    function _req(address tokenIn, address tokenOut, address recipient, uint256 amountIn, uint256 minOut)
        internal
        view
        returns (AchRouteExecutorBase.SwapRequest memory)
    {
        return AchRouteExecutorBase.SwapRequest({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            recipient: recipient,
            amountIn: amountIn,
            minNetAmountOut: minOut,
            deadline: block.timestamp + 1 hours,
            feeConfigVersion: 1
        });
    }

    function _noPartner() internal pure returns (AchRouteExecutorBase.PartnerFeeConfig memory) {
        return AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0});
    }

    // ── Constructor & Admin / Timelock / Ownable2Step ───────────────────────────────────────

    function test_constructorValidation() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new AchRouteExecutorBase(address(0), op, safe, 0, address(weth), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(address(weth), op, safe, 0, address(weth), address(permit2));

        address predictedSelf = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, predictedSelf, safe, 0, address(weth), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, address(weth), safe, 0, address(weth), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, address(permit2), safe, 0, address(weth), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, op, address(0), 0, address(weth), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, op, address(weth), 0, address(weth), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, op, safe, 101, address(weth), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, op, safe, 0, address(0x1234), address(permit2));

        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        new AchRouteExecutorBase(safe, op, safe, 0, address(weth), address(0x1234));

        // Safe-only mode (initialOperator == address(0)) allowed, no OperatorUpdated emitted
        vm.recordLogs();
        AchRouteExecutorBase safeOnly = new AchRouteExecutorBase(safe, address(0), safe, 0, address(weth), address(permit2));
        assertEq(safeOnly.operator(), address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 opSig = keccak256("OperatorUpdated(address,address)");
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != opSig);
        }

        // Non-zero initialOperator emits OperatorUpdated(address(0), op)
        vm.expectEmit(true, true, false, false);
        emit OperatorUpdated(address(0), op);
        AchRouteExecutorBase withOp = new AchRouteExecutorBase(safe, op, safe, 0, address(weth), address(permit2));
        assertEq(withOp.operator(), op);
    }

    function test_adminOwnershipTimelocksAndCancellations() public {
        assertEq(executor.owner(), safe);
        assertTrue(executor.initialized());
        assertFalse(executor.paused());

        // renounceOwnership permanently reverted
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        executor.renounceOwnership();

        // Non-owner cannot addInitialAdapter or pause
        vm.prank(stranger);
        vm.expectRevert();
        executor.pause();

        // addInitialAdapter permanently closed after activate
        MockStepAdapter extraAdapter = new MockStepAdapter(address(executor));
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        executor.addInitialAdapter(9, address(extraAdapter));

        // Ownable2Step transfer
        address newSafe = address(0x5AF3);
        vm.prank(safe);
        executor.transferOwnership(newSafe);
        assertEq(executor.owner(), safe);
        vm.prank(newSafe);
        executor.acceptOwnership();
        assertEq(executor.owner(), newSafe);

        // Transfer back to safe
        vm.prank(newSafe);
        executor.transferOwnership(safe);
        vm.prank(safe);
        executor.acceptOwnership();

        // Schedule & cancel adapter
        vm.prank(safe);
        executor.scheduleAdapter(9, address(extraAdapter));
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorBase.Timelocked.selector);
        executor.activateAdapter(9);

        vm.prank(safe);
        vm.expectEmit(true, true, false, false);
        emit AdapterCancelled(9, address(extraAdapter));
        executor.cancelAdapter(9);

        vm.warp(block.timestamp + 2 days);
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorBase.Timelocked.selector);
        executor.activateAdapter(9);

        // Re-schedule and activate after 2 days (Safe ONLY!)
        vm.prank(safe);
        executor.scheduleAdapter(9, address(extraAdapter));
        vm.warp(block.timestamp + 2 days);
        vm.prank(safe);
        executor.activateAdapter(9);
        (address impl, bool active) = executor.adapters(9);
        assertEq(impl, address(extraAdapter));
        assertTrue(active);

        // Disable adapter cannot be re-added on same id
        vm.prank(safe);
        executor.disableAdapter(9);
        (, active) = executor.adapters(9);
        assertFalse(active);

        // Protocol fee schedule/cancel/decrease/execute (executeProtocolFee is Safe ONLY!)
        vm.prank(safe);
        executor.scheduleProtocolFee(50);
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorBase.Timelocked.selector);
        executor.executeProtocolFee();

        vm.prank(safe);
        vm.expectEmit(false, false, false, true);
        emit ProtocolFeeCancelled(50);
        executor.cancelProtocolFee();

        vm.prank(safe);
        executor.scheduleProtocolFee(60);
        vm.warp(block.timestamp + 2 days);
        vm.prank(safe);
        executor.executeProtocolFee();
        (,, uint64 ver2) = executor.feeConfig();
        (, uint16 bps2,) = executor.feeConfig();
        assertEq(bps2, 60);
        assertEq(ver2, 2);

        // Immediate decrease cancels pending increase
        vm.prank(safe);
        executor.scheduleProtocolFee(80);
        vm.prank(safe);
        vm.expectEmit(false, false, false, true);
        emit ProtocolFeeCancelled(80);
        executor.decreaseProtocolFee(10);
        (, uint16 bps3, uint64 ver3) = executor.feeConfig();
        assertEq(bps3, 10);
        assertEq(ver3, 3);

        // Fee recipient schedule + cancel + accept
        address newFeeRec = address(0xF331);
        vm.prank(safe);
        executor.scheduleProtocolFeeRecipient(newFeeRec);
        vm.prank(safe);
        vm.expectEmit(true, false, false, false);
        emit FeeRecipientCancelled(newFeeRec);
        executor.cancelProtocolFeeRecipient();

        vm.prank(safe);
        executor.scheduleProtocolFeeRecipient(newFeeRec);
        vm.prank(newFeeRec);
        vm.expectRevert(AchRouteExecutorBase.Timelocked.selector);
        executor.acceptProtocolFeeRecipient();

        vm.warp(block.timestamp + 2 days);
        vm.prank(stranger);
        vm.expectRevert(AchRouteExecutorBase.Timelocked.selector);
        executor.acceptProtocolFeeRecipient();

        vm.prank(newFeeRec);
        executor.acceptProtocolFeeRecipient();
        (address feeRec4,, uint64 ver4) = executor.feeConfig();
        assertEq(feeRec4, newFeeRec);
        assertEq(ver4, 4);
    }

    // ── Native ETH & WETH9 Handling ─────────────────────────────────────────────────────────

    function test_ethToErc20_wrapsAndExecutes() public {
        uint256 amtIn = 1 ether;
        bytes memory stepData = abi.encode(uint256(20000), uint8(0), bytes("")); // 2x
        bytes memory route = _linearSingleStep(0, uint128(amtIn), ADAPTER_MOCK, address(dai), stepData);

        uint256 daiBefore = dai.balanceOf(user);
        vm.prank(user);
        uint256 netOut = executor.execute{value: amtIn}(
            _req(address(0), address(dai), user, amtIn, 1.9 ether), _noPartner(), route
        );

        // grossOut = 2 ether, 25 bps protocol fee = 0.005 ether -> net = 1.995 ether
        assertEq(netOut, 1.995 ether);
        assertEq(dai.balanceOf(user) - daiBefore, 1.995 ether);
        assertEq(dai.balanceOf(safe), 0.005 ether);
        assertEq(address(executor).balance, 0);
        assertEq(weth.balanceOf(address(executor)), 0);
    }

    function test_erc20ToEth_paysFeesInWethAndUnwrapsNetEth() public {
        uint256 amtIn = 1000e18;

        // Both Safe and Partner reject raw ETH, proving WETH fee payments succeed!
        address ethRejectingPartner = address(new MockEthRejectingContract());
        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: ethRejectingPartner, bps: 50}); // 50 bps

        // Use a real MockV2Pair funded with WETH & DAI
        address pair = v2Factory.createPair(address(dai), address(weth), 997, 1000);
        dai.mint(pair, 100_000e18);
        vm.deal(address(this), 100 ether);
        weth.deposit{value: 100 ether}();
        weth.transfer(pair, 100 ether);
        MockV2Pair(pair).syncReserves();

        bytes memory v2Route =
            _linearSingleStep(0, uint128(amtIn), ADAPTER_V2, address(weth), abi.encodePacked(address(v2Factory)));

        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 netOut = executor.execute(_req(address(dai), address(0), user, amtIn, 0.9 ether), partner, v2Route);

        assertGt(netOut, 0.9 ether);
        assertEq(user.balance - ethBefore, netOut);
        assertGt(weth.balanceOf(safe), 0);
        assertGt(weth.balanceOf(ethRejectingPartner), 0);
        assertEq(address(executor).balance, 0);
        assertEq(weth.balanceOf(address(executor)), 0);
    }

    function test_ethToEthRejectingRecipientReverts() public {
        address pair = v2Factory.createPair(address(dai), address(weth), 997, 1000);
        dai.mint(pair, 100_000e18);
        weth.deposit{value: 100 ether}();
        weth.transfer(pair, 100 ether);
        MockV2Pair(pair).syncReserves();

        address badRecipient = address(new MockEthRejectingContract());
        bytes memory route = _linearSingleStep(0, 1000e18, ADAPTER_V2, address(weth), abi.encodePacked(address(v2Factory)));

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.NativeTransferFailed.selector);
        executor.execute(_req(address(dai), address(0), badRecipient, 1000e18, 0.9 ether), _noPartner(), route);
    }

    function test_ethWethNoopAndStrayEthRejected() public {
        bytes memory route = _linearSingleStep(0, 1 ether, ADAPTER_MOCK, address(weth), abi.encode(uint256(10000), uint8(0), bytes("")));

        // ETH -> WETH
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute{value: 1 ether}(_req(address(0), address(weth), user, 1 ether, 1), _noPartner(), route);

        // WETH -> ETH
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(weth), address(0), user, 1 ether, 1), _noPartner(), route);

        // ETH -> ETH
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute{value: 1 ether}(_req(address(0), address(0), user, 1 ether, 1), _noPartner(), route);

        // WETH -> WETH
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(weth), address(weth), user, 1 ether, 1), _noPartner(), route);

        // Stray ETH sent directly to executor reverts
        vm.prank(user);
        (bool ok,) = address(executor).call{value: 1 ether}("");
        assertFalse(ok);

        // msg.value mismatch
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidValue.selector);
        executor.execute{value: 0.5 ether}(_req(address(0), address(dai), user, 1 ether, 1), _noPartner(), route);

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidValue.selector);
        executor.execute{value: 1}(_req(address(dai), address(usdc), user, 1 ether, 1), _noPartner(), route);
    }

    // ── Linear Single-Pull vs Per-Branch Pull + ARGUS Surplus-Tax Token ────────────────────

    function test_argusSurplusTax_perBranchPullSucceeds_singlePullFails() public {
        MockSurplusTaxToken stax = new MockSurplusTaxToken();
        address markedPair = address(0x9999);
        stax.setPair(markedPair, true);
        stax.mint(user, 10_000e18);
        vm.prank(user);
        stax.approve(address(executor), type(uint256).max);

        bytes memory stepData = abi.encode(uint256(10000), uint8(9), abi.encode(markedPair));
        bytes memory perBranchRoute =
            _linearTwoBranches(0x00, 1000e18, ADAPTER_MOCK, address(dai), stepData, 1000e18, ADAPTER_MOCK, address(dai), stepData);
        bytes memory singlePullRoute = _linearTwoBranches(
            executor.FLAG_SINGLE_PULL(),
            1000e18,
            ADAPTER_MOCK,
            address(dai),
            stepData,
            1000e18,
            ADAPTER_MOCK,
            address(dai),
            stepData
        );

        // Single-pull holds 2000e18 in executor, so branch 1 pay(1000e18) triggers 10e18 surplus tax, starving branch 2!
        vm.prank(user);
        vm.expectRevert("balance");
        executor.execute(_req(address(stax), address(dai), user, 2000e18, 1900e18), _noPartner(), singlePullRoute);

        // Per-branch pull (flags == 0) holds exact 1000e18 per branch, so 0 surplus tax is debited!
        vm.prank(user);
        uint256 netOut = executor.execute(_req(address(stax), address(dai), user, 2000e18, 1900e18), _noPartner(), perBranchRoute);
        assertEq(netOut, 1995e18);
        assertEq(stax.balanceOf(address(executor)), 0);
    }

    // ── DAG (ROUTE_VERSION_DAG = 4) Split-and-Merge & Conservation ────────────────────────

    function test_dagDiamondSplitAndMerge_singlePullAndPerStepPull() public {
        // Token 0 = dai, Token 1 = midToken, Token 2 = usdc
        // Step 0: 0 -> 1 (5000 bps = 50% of 1000e18 = 500e18, rate 10000 -> 500e18 mid)
        // Step 1: 0 -> 1 (10000 bps = 100% of remaining 500e18 = 500e18, rate 12000 -> 600e18 mid)
        // Step 2: 1 -> 2 (10000 bps = 100% of merged 1100e18 mid, rate 10000 -> 1100e18 usdc)
        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));
        bytes memory d1 = abi.encode(uint256(12000), uint8(0), bytes(""));

        bytes memory dagPerStep = abi.encodePacked(
            uint8(4),
            uint8(0), // flags = 0
            uint8(3), // tokenCount
            address(midToken),
            uint8(3), // stepCount
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(5000), uint16(d0.length), d0,
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d1.length), d1,
            uint8(1), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );

        bytes memory dagSinglePull = abi.encodePacked(
            uint8(4),
            executor.FLAG_SINGLE_PULL(),
            uint8(3),
            address(midToken),
            uint8(3),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(5000), uint16(d0.length), d0,
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d1.length), d1,
            uint8(1), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );

        vm.prank(user);
        uint256 out1 = executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1000e18), _noPartner(), dagPerStep);
        // gross = 1100e18, protocolFee (25 bps) = 2.75e18 -> net = 1097.25e18
        assertEq(out1, 1097.25e18);

        vm.prank(user);
        uint256 out2 =
            executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1000e18), _noPartner(), dagSinglePull);
        assertEq(out2, 1097.25e18);
    }

    function test_dagNegativeConservationAndValidation() public {
        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));

        // 1. Unspent input (only 5000 bps spent from bal[0])
        bytes memory unspentIn = abi.encodePacked(
            uint8(4), uint8(0), uint8(2), uint8(1),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(5000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), unspentIn);

        // 2. Unspent intermediate (step 1 only spends 5000 bps of midToken)
        bytes memory unspentMid = abi.encodePacked(
            uint8(4), uint8(0), uint8(3), address(midToken), uint8(2),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(2), ADAPTER_MOCK, uint16(5000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), unspentMid);

        // 3. Duplicate intermediate token
        bytes memory dupMid = abi.encodePacked(
            uint8(4), uint8(0), uint8(4), address(midToken), address(midToken), uint8(1),
            uint8(0), uint8(3), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), dupMid);

        // 4. Intermediate equal to tokenIn
        bytes memory midIsIn = abi.encodePacked(
            uint8(4), uint8(0), uint8(3), address(dai), uint8(1),
            uint8(0), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), midIsIn);

        // 5. OutIdx == 0 (cycle back to tokenIn)
        bytes memory cycleToIn = abi.encodePacked(
            uint8(4), uint8(0), uint8(3), address(midToken), uint8(2),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(0), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), cycleToIn);

        // 6. Invalid shareBps (0 or 10001)
        bytes memory badShare = abi.encodePacked(
            uint8(4), uint8(0), uint8(2), uint8(1),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10001), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), badShare);

        // 7. Unknown route flag
        bytes memory badFlag = abi.encodePacked(
            uint8(4), uint8(0x02), uint8(2), uint8(1),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), badFlag);
    }

    // ── Permit2 executeWithPermit2 + Witness Tampering & Replay Suite ───────────────────────

    function _signExecutorPermit2(
        uint256 pk,
        AchRouteExecutorBase.SwapRequest memory req,
        AchRouteExecutorBase.PartnerFeeConfig memory partner,
        bytes memory route,
        uint256 nonce,
        uint256 permitDeadline
    ) internal view returns (bytes memory) {
        bytes32 digest = executor.permit2SigningDigest(req, partner, route, nonce, permitDeadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_executeWithPermit2_andNegativeTamperReplaySuite() public {
        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));
        bytes memory route = _linearSingleStep(0, 500e18, ADAPTER_MOCK, address(usdc), d0);
        AchRouteExecutorBase.SwapRequest memory req = _req(address(dai), address(usdc), user, 500e18, 490e18);
        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: partnerAddr, bps: 25});
        uint256 nonce = 7;
        uint256 permitDeadline = block.timestamp + 1 hours;

        bytes memory sig = _signExecutorPermit2(userPk, req, partner, route, nonce, permitDeadline);

        // 1. Tamper route (1 byte flag flip) -> Permit2 rejects!
        bytes memory badRoute = _linearSingleStep(executor.FLAG_SINGLE_PULL(), 500e18, ADAPTER_MOCK, address(usdc), d0);
        vm.prank(user);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        executor.executeWithPermit2(req, partner, badRoute, nonce, permitDeadline, sig);

        // 2. Tamper recipient -> rejects!
        AchRouteExecutorBase.SwapRequest memory badReq = _req(address(dai), address(usdc), stranger, 500e18, 490e18);
        vm.prank(user);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        executor.executeWithPermit2(badReq, partner, route, nonce, permitDeadline, sig);

        // 3. Tamper partner fee -> rejects!
        AchRouteExecutorBase.PartnerFeeConfig memory badPartner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: partnerAddr, bps: 100});
        vm.prank(user);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        executor.executeWithPermit2(req, badPartner, route, nonce, permitDeadline, sig);

        // 4. Stranger cannot submit user's signature (owner = msg.sender)
        vm.prank(stranger);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        executor.executeWithPermit2(req, partner, route, nonce, permitDeadline, sig);

        // 5. Native ETH tokenIn rejected
        AchRouteExecutorBase.SwapRequest memory ethReq = _req(address(0), address(usdc), user, 1 ether, 1);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.executeWithPermit2(ethReq, partner, route, nonce, permitDeadline, sig);

        // 6. Nonzero msg.value rejected (executeWithPermit2 is non-payable)
        vm.prank(user);
        (bool payOk,) = address(executor).call{value: 1}(
            abi.encodeWithSelector(executor.executeWithPermit2.selector, req, partner, route, nonce, permitDeadline, sig)
        );
        assertFalse(payOk);

        // 7. Valid execution succeeds
        vm.prank(user);
        uint256 out = executor.executeWithPermit2(req, partner, route, nonce, permitDeadline, sig);
        assertEq(out, 497.5e18); // 500 - 0.25% proto - 0.25% partner = 497.5

        // 8. Replay same nonce fails
        vm.prank(user);
        vm.expectRevert(MockPermit2Witness.InvalidNonce.selector);
        executor.executeWithPermit2(req, partner, route, nonce, permitDeadline, sig);

        // 9. Cancelled nonce fails
        uint256 nonce2 = 8;
        bytes memory sig2 = _signExecutorPermit2(userPk, req, partner, route, nonce2, permitDeadline);
        vm.prank(user);
        permit2.invalidateUnorderedNonces(0, 1 << nonce2);
        vm.prank(user);
        vm.expectRevert(MockPermit2Witness.InvalidNonce.selector);
        executor.executeWithPermit2(req, partner, route, nonce2, permitDeadline, sig2);

        // 10. Taxed input token with Permit2 fails
        MockFeeOnTransferToken feeTok = new MockFeeOnTransferToken(100); // 1%
        feeTok.mint(user, 1000e18);
        vm.prank(user);
        feeTok.approve(address(permit2), type(uint256).max);
        AchRouteExecutorBase.SwapRequest memory feeReq = _req(address(feeTok), address(usdc), user, 500e18, 1);
        bytes memory sigFee = _signExecutorPermit2(userPk, feeReq, partner, route, 9, permitDeadline);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.UnsupportedToken.selector);
        executor.executeWithPermit2(feeReq, partner, route, 9, permitDeadline, sigFee);
    }

    // ── L-02 Fee Credit Measurement & Security Invariants ───────────────────────────────────

    function test_L02_taxedOutputMeasuresExactFeeAndUserReceipts() public {
        MockFeeOnTransferToken feeOut = new MockFeeOnTransferToken(200); // 2% transfer tax
        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));
        bytes memory route = _linearSingleStep(0, 1000e18, ADAPTER_MOCK, address(feeOut), d0);

        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: partnerAddr, bps: 50}); // 50 bps

        // gross = 1000e18; proto = 2.5e18 (98% delivered = 2.45e18); partner = 5e18 (98% = 4.9e18); nominalNet = 992.5e18 (98% = 972.65e18)
        // If minNetAmountOut is 980e18 (> 972.65e18), must revert Slippage()!
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.Slippage.selector);
        executor.execute(_req(address(dai), address(feeOut), user, 1000e18, 980e18), partner, route);

        // Even if recipient == partnerAddr, fee credit NEVER inflates user's minNetAmountOut!
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.Slippage.selector);
        executor.execute(_req(address(dai), address(feeOut), partnerAddr, 1000e18, 975e18), partner, route);

        // With achievable minNetAmountOut (972e18), succeeds AND Executed emits exact credited fees!
        vm.prank(user);
        vm.expectEmit(true, true, true, true);
        emit Executed(
            user,
            user,
            address(feeOut),
            address(dai),
            1000e18,
            1000e18,
            972.65e18,
            2.45e18,
            partnerAddr,
            4.9e18,
            keccak256(route)
        );
        uint256 netOut = executor.execute(_req(address(dai), address(feeOut), user, 1000e18, 972e18), partner, route);
        assertEq(netOut, 972.65e18);
        assertEq(feeOut.balanceOf(safe), 2.45e18);
        assertEq(feeOut.balanceOf(partnerAddr), 4.9e18);
        assertEq(feeOut.balanceOf(user), 972.65e18);
    }

    function test_payGuardsAndReentrancyBlocked() public {
        // Stranger calling pay outside step
        MockStrangerPayer thief = new MockStrangerPayer();
        vm.expectRevert(AchRouteExecutorBase.NotPayer.selector);
        thief.steal(address(executor), address(dai), 1);

        // Adapter mode 2: pays half -> InvalidRoute
        bytes memory halfRoute = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(2), bytes("")));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), halfRoute);

        // Adapter mode 3: pays amount + 1 -> InvalidRoute
        bytes memory overRoute = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(3), bytes("")));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), overRoute);

        // Adapter mode 4: pays wrong token -> NotPayer
        bytes memory wrongTokRoute = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(4), bytes("")));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.NotPayer.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), wrongTokRoute);

        // Adapter mode 7: pays 0 -> InvalidRoute
        bytes memory zeroPayRoute = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(7), bytes("")));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), zeroPayRoute);

        // Adapter mode 5: no output -> Slippage
        bytes memory noOutRoute = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(5), bytes("")));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.Slippage.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), noOutRoute);

        // Adapter mode 6: split pay in 2 halves -> succeeds!
        bytes memory twoHalves = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(6), bytes("")));
        vm.prank(user);
        uint256 out = executor.execute(_req(address(dai), address(usdc), user, 100e18, 99e18), _noPartner(), twoHalves);
        assertEq(out, 99.75e18);

        // Adapter mode 8: reentrancy attempt into executor.execute fails
        bytes memory innerRoute = _linearSingleStep(0, 10e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(0), bytes("")));
        bytes memory reentryCall = abi.encodeWithSelector(
            executor.execute.selector,
            _req(address(dai), address(usdc), user, 10e18, 1),
            _noPartner(),
            innerRoute
        );
        bytes memory outerRoute = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), abi.encode(uint256(10000), uint8(8), reentryCall));
        vm.prank(user);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), outerRoute);

        // Native ETH recipient reentrancy attempt blocked by ReentrancyGuardTransient
        address pair = v2Factory.createPair(address(dai), address(weth), 997, 1000);
        dai.mint(pair, 100_000e18);
        weth.deposit{value: 100 ether}();
        weth.transfer(pair, 100 ether);
        MockV2Pair(pair).syncReserves();

        MockReenteringTarget attacker = new MockReenteringTarget();
        bytes memory ethOutRoute = _linearSingleStep(0, 1000e18, ADAPTER_V2, address(weth), abi.encodePacked(address(v2Factory)));
        attacker.configure(
            address(executor),
            abi.encodeWithSelector(
                executor.execute.selector,
                _req(address(dai), address(0), address(attacker), 1000e18, 1),
                _noPartner(),
                ethOutRoute
            )
        );
        vm.prank(user);
        executor.execute(_req(address(dai), address(0), address(attacker), 1000e18, 1), _noPartner(), ethOutRoute);
        assertTrue(attacker.attempted());
        assertFalse(attacker.reentrySucceeded());
    }

    // ── Fuzz Tests ──────────────────────────────────────────────────────────────────────────

    function testFuzz_dagSplitAndFees(uint96 amountInRaw, uint16 share1Raw, uint16 partnerBpsRaw) public {
        uint256 amountIn = bound(uint256(amountInRaw), 1e12, 100_000e18);
        uint16 share1 = uint16(bound(uint256(share1Raw), 1, 9999));
        uint16 partnerBps = uint16(bound(uint256(partnerBpsRaw), 0, 100));

        dai.mint(user, amountIn);
        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));
        bytes memory dagRoute = abi.encodePacked(
            uint8(4),
            executor.FLAG_SINGLE_PULL(),
            uint8(3),
            address(midToken),
            uint8(3),
            uint8(0), uint8(1), ADAPTER_MOCK, share1, uint16(d0.length), d0,
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );

        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: partnerAddr, bps: partnerBps});

        uint256 usdcBefore = usdc.balanceOf(user);
        vm.prank(user);
        uint256 netOut = executor.execute(_req(address(dai), address(usdc), user, amountIn, 1), partner, dagRoute);

        // Exact sum conservation check
        uint256 step1Amt = (amountIn * share1) / 10000;
        uint256 step2Amt = amountIn - step1Amt;
        uint256 gross = step1Amt + step2Amt; // == amountIn
        uint256 pFee = (gross * 25) / 10000;
        uint256 partFee = (gross * partnerBps) / 10000;
        assertEq(gross, amountIn);
        assertEq(netOut, gross - pFee - partFee);
        assertEq(usdc.balanceOf(user) - usdcBefore, netOut);
        assertEq(dai.balanceOf(address(executor)), 0);
        assertEq(midToken.balanceOf(address(executor)), 0);
        assertEq(usdc.balanceOf(address(executor)), 0);
    }

    // ── Base Gas & Calldata Benchmarks ──────────────────────────────────────────────────────

    function test_gasAndCalldataBenchmarks_linearVsSinglePullVsDag() public {
        address pair1 = v2Factory.createPair(address(dai), address(midToken), 997, 1000);
        address pair2 = v2Factory.createPair(address(midToken), address(usdc), 997, 1000);
        dai.mint(pair1, 1_000_000e18);
        midToken.mint(pair1, 1_000_000e18);
        MockV2Pair(pair1).syncReserves();

        midToken.mint(pair2, 1_000_000e18);
        usdc.mint(pair2, 1_000_000e18);
        MockV2Pair(pair2).syncReserves();

        bytes memory v2Compact = abi.encodePacked(address(v2Factory)); // 20 B
        bytes memory v2Legacy = abi.encode(address(v2Factory)); // 32 B

        // 2-branch 2-hop linear route (per-branch pull, legacy 32B payload)
        bytes memory linearPerBranch = abi.encodePacked(
            uint8(3), uint8(0), uint8(2),
            uint128(500e18), uint8(2),
            ADAPTER_V2, address(midToken), uint16(v2Legacy.length), v2Legacy,
            ADAPTER_V2, address(usdc), uint16(v2Legacy.length), v2Legacy,
            uint128(500e18), uint8(2),
            ADAPTER_V2, address(midToken), uint16(v2Legacy.length), v2Legacy,
            ADAPTER_V2, address(usdc), uint16(v2Legacy.length), v2Legacy
        );

        // 2-branch 2-hop linear route (FLAG_SINGLE_PULL, compact 20B payload)
        bytes memory linearSinglePull = abi.encodePacked(
            uint8(3), executor.FLAG_SINGLE_PULL(), uint8(2),
            uint128(500e18), uint8(2),
            ADAPTER_V2, address(midToken), uint16(v2Compact.length), v2Compact,
            ADAPTER_V2, address(usdc), uint16(v2Compact.length), v2Compact,
            uint128(500e18), uint8(2),
            ADAPTER_V2, address(midToken), uint16(v2Compact.length), v2Compact,
            ADAPTER_V2, address(usdc), uint16(v2Compact.length), v2Compact
        );

        // Equivalent 3-step DAG merge route (FLAG_SINGLE_PULL, compact 20B payload):
        // splits dai -> midToken via 2 branches, merges into 1 midToken -> usdc swap!
        bytes memory dagMerge = abi.encodePacked(
            uint8(4), executor.FLAG_SINGLE_PULL(), uint8(3), address(midToken), uint8(3),
            uint8(0), uint8(1), ADAPTER_V2, uint16(5000), uint16(v2Compact.length), v2Compact,
            uint8(0), uint8(1), ADAPTER_V2, uint16(10000), uint16(v2Compact.length), v2Compact,
            uint8(1), uint8(2), ADAPTER_V2, uint16(10000), uint16(v2Compact.length), v2Compact
        );

        uint256 g0 = gasleft();
        vm.prank(user);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), linearPerBranch);
        uint256 gasLinearPerBranch = g0 - gasleft();

        uint256 g1 = gasleft();
        vm.prank(user);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), linearSinglePull);
        uint256 gasLinearSinglePull = g1 - gasleft();

        uint256 g2 = gasleft();
        vm.prank(user);
        executor.execute(_req(address(dai), address(usdc), user, 1000e18, 1), _noPartner(), dagMerge);
        uint256 gasDagMerge = g2 - gasleft();

        console2.log("Linear per-branch (32B payload) bytes:", linearPerBranch.length, "gas:", gasLinearPerBranch);
        console2.log("Linear single-pull (20B payload) bytes:", linearSinglePull.length, "gas:", gasLinearSinglePull);
        console2.log("DAG merge (20B payload) bytes:", dagMerge.length, "gas:", gasDagMerge);

        assertLt(linearSinglePull.length, linearPerBranch.length);
        assertLt(dagMerge.length, linearSinglePull.length);
        assertLt(gasLinearSinglePull, gasLinearPerBranch);
        assertLt(gasDagMerge, gasLinearSinglePull);
    }

    // ── Audit Remediation Regression Tests (ARC-02, CROSS-01, ARC-07/08, BASE-05, BASE-06) ──

    function test_ARC02_routeVersions3And4_andRejectsLegacyVersion2() public {
        assertEq(executor.ROUTE_VERSION_LINEAR(), 3);
        assertEq(executor.ROUTE_VERSION_DAG(), 4);

        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));
        uint8[4] memory badVersions = [0, 1, 2, 5];
        for (uint256 i; i < badVersions.length; ++i) {
            bytes memory legacyV2 = abi.encodePacked(
                badVersions[i],
                uint8(0),
                uint8(1),
                uint128(10e18),
                uint8(1),
                ADAPTER_MOCK,
                address(usdc),
                uint16(d0.length),
                d0
            );
            vm.prank(user);
            vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
            executor.execute(_req(address(dai), address(usdc), user, 10e18, 1), _noPartner(), legacyV2);
        }
    }

    function test_CROSS01_dagCycleBackwardEdgeSelfLoopAndUnusedIntermediateRejected() public {
        MockERC20 midB = new MockERC20("Mid B", "MIDB", 18);
        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));

        // 1. Cycle (0 -> 1 -> 2 -> 1 -> 3) must revert InvalidRoute()
        bytes memory cycleRoute = abi.encodePacked(
            uint8(4), uint8(0), uint8(4), address(midToken), address(midB), uint8(4),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(2), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(3), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), cycleRoute);

        // 2. Backward edge (0 -> 2, 2 -> 1, 1 -> 3) must revert InvalidRoute()
        bytes memory backEdgeRoute = abi.encodePacked(
            uint8(4), uint8(0), uint8(4), address(midToken), address(midB), uint8(3),
            uint8(0), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(2), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(3), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), backEdgeRoute);

        // 3. Self-loop (1 -> 1) must revert InvalidRoute()
        bytes memory selfLoopRoute = abi.encodePacked(
            uint8(4), uint8(0), uint8(3), address(midToken), uint8(3),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), selfLoopRoute);

        // 4. Unused intermediate token (midB declared at idx 2, never produced/consumed) must revert InvalidRoute()
        bytes memory unusedMidRoute = abi.encodePacked(
            uint8(4), uint8(0), uint8(4), address(midToken), address(midB), uint8(2),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(3), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), unusedMidRoute);

        // 5. Valid strict topological 4-token DAG (0 -> 1 -> 2 -> 3) succeeds!
        bytes memory validTopo = abi.encodePacked(
            uint8(4), executor.FLAG_SINGLE_PULL(), uint8(4), address(midToken), address(midB), uint8(3),
            uint8(0), uint8(1), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(1), uint8(2), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0,
            uint8(2), uint8(3), ADAPTER_MOCK, uint16(10000), uint16(d0.length), d0
        );
        vm.prank(user);
        uint256 out = executor.execute(_req(address(dai), address(usdc), user, 100e18, 99e18), _noPartner(), validTopo);
        assertEq(out, 99.75e18);
    }

    function test_BASE05_timelockOverwriteEmitsCancelled_andNoopCancelSilent() public {
        MockStepAdapter a1 = new MockStepAdapter(address(executor));
        MockStepAdapter a2 = new MockStepAdapter(address(executor));

        // 1. Cancel with nothing pending emits zero logs
        vm.recordLogs();
        vm.startPrank(safe);
        executor.cancelAdapter(20);
        executor.cancelProtocolFee();
        executor.cancelProtocolFeeRecipient();
        vm.stopPrank();
        assertEq(vm.getRecordedLogs().length, 0);

        // 2. Overwriting pending adapter emits AdapterCancelled(id, oldImpl)
        vm.prank(safe);
        executor.scheduleAdapter(20, address(a1));
        vm.prank(safe);
        vm.expectEmit(true, true, false, false);
        emit AdapterCancelled(20, address(a1));
        executor.scheduleAdapter(20, address(a2));

        // 3. Overwriting pending protocol fee emits ProtocolFeeCancelled(oldBps)
        vm.prank(safe);
        executor.scheduleProtocolFee(50);
        vm.prank(safe);
        vm.expectEmit(false, false, false, true);
        emit ProtocolFeeCancelled(50);
        executor.scheduleProtocolFee(75);

        // 4. Overwriting pending fee recipient emits FeeRecipientCancelled(oldRecipient)
        address rec1 = address(0xF331);
        address rec2 = address(0xF332);
        vm.prank(safe);
        executor.scheduleProtocolFeeRecipient(rec1);
        vm.prank(safe);
        vm.expectEmit(true, false, false, false);
        emit FeeRecipientCancelled(rec1);
        executor.scheduleProtocolFeeRecipient(rec2);
    }

    function test_BASE06_partnerZeroBpsEmitsZeroRecipient_andPermit2DigestRejectsEth() public {
        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));
        bytes memory route = _linearSingleStep(0, 100e18, ADAPTER_MOCK, address(usdc), d0);

        // 1. Non-zero partner.recipient with partner.bps == 0 MUST emit address(0) as partnerRecipient!
        AchRouteExecutorBase.PartnerFeeConfig memory zeroBpsPartner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: partnerAddr, bps: 0});
        vm.prank(user);
        vm.expectEmit(true, true, true, true);
        emit Executed(
            user,
            user,
            address(usdc),
            address(dai),
            100e18,
            100e18,
            99.75e18,
            0.25e18,
            address(0),
            0,
            keccak256(route)
        );
        executor.execute(_req(address(dai), address(usdc), user, 100e18, 99e18), zeroBpsPartner, route);

        // 2. permit2SigningDigest rejects tokenIn == address(0)
        AchRouteExecutorBase.SwapRequest memory ethReq = _req(address(0), address(usdc), user, 1 ether, 1);
        vm.expectRevert(AchRouteExecutorBase.InvalidRoute.selector);
        executor.permit2SigningDigest(ethReq, _noPartner(), route, 1, block.timestamp + 1 hours);
    }

    function test_roleSplit_ownerSafeVsOperatorAndStranger() public {
        AchRouteExecutorBase ex = new AchRouteExecutorBase(safe, op, safe, 25, address(weth), address(permit2));
        MockStepAdapter a1 = new MockStepAdapter(address(ex));
        MockStepAdapter a2 = new MockStepAdapter(address(ex));
        MockStepAdapter a3 = new MockStepAdapter(address(ex));

        bytes memory stepData = abi.encode(uint256(10000), uint8(0), bytes(""));
        bytes memory route1 = _linearSingleStep(0, 100e18, 1, address(usdc), stepData);
        vm.prank(user);
        dai.approve(address(ex), type(uint256).max);

        // ── Pre-activate (!initialized) ──
        // Stranger cannot call operator/owner methods (including initial activate())
        vm.startPrank(stranger);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.addInitialAdapter(1, address(a1));
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.scheduleAdapter(2, address(a2));
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.cancelAdapter(2);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.pause();
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.activate();
        vm.stopPrank();

        // Operator CANNOT call Safe-only admin methods even before activate()
        vm.startPrank(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.setOperator(newOp);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.decreaseProtocolFee(10);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.scheduleProtocolFee(50);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.cancelProtocolFee();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.executeProtocolFee();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.scheduleProtocolFeeRecipient(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.cancelProtocolFeeRecipient();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.transferOwnership(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.renounceOwnership();

        // Operator CAN wire initial adapters while paused AND call initial activate() once!
        ex.addInitialAdapter(1, address(a1));
        (address impl1, bool active1) = ex.adapters(1);
        assertEq(impl1, address(a1));
        assertTrue(active1);
        vm.stopPrank();

        // Swaps revert Paused() until initial activate()
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.Paused.selector);
        ex.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), route1);

        // Operator calls initial activate() -> live & permanently initialized!
        vm.prank(op);
        vm.expectEmit(false, false, false, true);
        emit PauseSet(false);
        ex.activate();
        assertTrue(ex.initialized());
        assertFalse(ex.paused());

        // addInitialAdapter is permanently closed after activate() (even for operator & Safe)
        vm.prank(op);
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        ex.addInitialAdapter(2, address(a2));

        vm.prank(user);
        assertEq(ex.execute(_req(address(dai), address(usdc), user, 100e18, 99e18), _noPartner(), route1), 99.75e18);

        // ── Operator CAN pause(), but post-initialization unpause via activate() is Safe ONLY! ──
        vm.prank(op);
        vm.expectEmit(false, false, false, true);
        emit PauseSet(true);
        ex.pause();
        assertTrue(ex.paused());

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.Paused.selector);
        ex.execute(_req(address(dai), address(usdc), user, 100e18, 1), _noPartner(), route1);

        vm.prank(op);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.activate();
        vm.prank(stranger);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.activate();

        vm.prank(safe);
        ex.activate();
        assertFalse(ex.paused());
        vm.prank(user);
        assertEq(ex.execute(_req(address(dai), address(usdc), user, 100e18, 99e18), _noPartner(), route1), 99.75e18);

        // ── Operator CAN scheduleAdapter & cancelAdapter, CANNOT activateAdapter or disableAdapter ──
        vm.prank(op);
        ex.scheduleAdapter(2, address(a2));
        vm.prank(op);
        ex.cancelAdapter(2);

        vm.prank(op);
        ex.scheduleAdapter(2, address(a2));
        vm.warp(block.timestamp + 2 days);

        // Even after 48h timelock, Operator and Stranger CANNOT call activateAdapter!
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.activateAdapter(2);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        ex.activateAdapter(2);

        // Safe CAN activateAdapter after 48h!
        vm.prank(safe);
        ex.activateAdapter(2);
        (address impl2, bool active2) = ex.adapters(2);
        assertEq(impl2, address(a2));
        assertTrue(active2);

        // Operator CANNOT disableAdapter (prevents 48h forced downtime), Safe CAN!
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.disableAdapter(2);
        vm.prank(safe);
        ex.disableAdapter(2);
        (, active2) = ex.adapters(2);
        assertFalse(active2);

        // ── executeProtocolFee() is Safe ONLY even after 48h ──
        vm.prank(safe);
        ex.scheduleProtocolFee(50);
        vm.warp(block.timestamp + 2 days);
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        ex.executeProtocolFee();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        ex.executeProtocolFee();
        vm.prank(safe);
        ex.executeProtocolFee();
        (, uint16 newBps,) = ex.feeConfig();
        assertEq(newBps, 50);

        // ── setOperator guards, _checkAdapter operator guard, rotation, and revocation ──
        vm.startPrank(safe);
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        ex.setOperator(address(ex));
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        ex.setOperator(address(weth));
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        ex.setOperator(address(permit2));
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        ex.setOperator(address(a1)); // already registered adapter

        // If pending adapter becomes operator before activateAdapter, _checkAdapter rejects it
        ex.scheduleAdapter(3, address(a3));
        ex.setOperator(address(a3));
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days);
        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorBase.InvalidAdapter.selector);
        ex.activateAdapter(3);
        vm.prank(safe);
        ex.cancelAdapter(3);

        // Rotate operator from a3 -> newOp: old op fails, newOp works
        vm.prank(safe);
        vm.expectEmit(true, true, false, false);
        emit OperatorUpdated(address(a3), newOp);
        ex.setOperator(newOp);
        assertEq(ex.operator(), newOp);

        vm.prank(op);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.pause();

        vm.prank(newOp);
        ex.pause();
        assertTrue(ex.paused());
        vm.prank(safe);
        ex.activate();

        // Revoke operator via setOperator(address(0)): newOp loses all access immediately; Safe retains full control
        vm.prank(safe);
        vm.expectEmit(true, true, false, false);
        emit OperatorUpdated(newOp, address(0));
        ex.setOperator(address(0));
        assertEq(ex.operator(), address(0));

        vm.startPrank(newOp);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.pause();
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.scheduleAdapter(4, address(a3));
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        ex.cancelAdapter(4);
        vm.stopPrank();

        // Safe can still operate in Safe-only mode (operator == address(0))
        vm.startPrank(safe);
        ex.scheduleAdapter(4, address(a3));
        ex.cancelAdapter(4);
        ex.pause();
        ex.activate();
        vm.stopPrank();
        assertFalse(ex.paused());
    }

    function test_ARC07_feeConfigSingleSlotPacking() public {
        // Slot 0 = _owner, Slot 1 = _pendingOwner, Slot 2 = packed FeeConfig(recipient[20], bps[2], version[8], paused[1], initialized[1])
        bytes32 slot2 = vm.load(address(executor), bytes32(uint256(2)));
        address unpackedRec = address(uint160(uint256(slot2)));
        uint16 unpackedBps = uint16(uint256(slot2) >> 160);
        uint64 unpackedVer = uint64(uint256(slot2) >> 176);
        bool unpackedPaused = ((uint256(slot2) >> 240) & 1) == 1;
        bool unpackedInit = ((uint256(slot2) >> 248) & 1) == 1;

        (address rec, uint16 bps, uint64 ver) = executor.feeConfig();
        assertEq(unpackedRec, rec);
        assertEq(unpackedBps, bps);
        assertEq(unpackedVer, ver);
        assertEq(unpackedPaused, executor.paused());
        assertEq(unpackedInit, executor.initialized());

        // Operator sits in admin Slot 7 (pendingRecipientValidAt[6B] | operator[20B]); rotating operator never touches Slot 2 (_feeConfig)
        bytes32 slot7 = vm.load(address(executor), bytes32(uint256(7)));
        assertEq(address(uint160(uint256(slot7) >> 48)), op);

        vm.prank(safe);
        executor.setOperator(newOp);
        assertEq(vm.load(address(executor), bytes32(uint256(2))), slot2);
        assertEq(address(uint160(uint256(vm.load(address(executor), bytes32(uint256(7)))) >> 48)), newOp);
    }
}
