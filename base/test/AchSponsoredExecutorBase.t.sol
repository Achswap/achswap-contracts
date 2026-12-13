// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchSponsoredExecutorBase} from "../src/AchSponsoredExecutorBase.sol";
import {AchV2PairAdapterBase} from "../src/adapters/AchV2PairAdapterBase.sol";
import {
    MockERC20,
    MockWETH9,
    MockFeeOnTransferToken,
    MockReenteringTarget,
    MockPermit2Witness,
    MockStepAdapter,
    MockRevertBombTarget,
    MockStrayEthTarget,
    MockReentrantRescueOwner,
    MockReentrantRescueToken
} from "./mocks/BaseTestMocks.sol";
import {MockV2Factory, MockV2Pair} from "./mocks/DexMocks.sol";

contract AchSponsoredExecutorBaseTest is Test {
    address internal safe = address(0x5AFE);
    address internal relayer = address(0x9E1A);
    address internal stranger = address(0xBAD);
    address internal user;
    uint256 internal userPk = 0xB0B;

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    AchRouteExecutorBase internal routeExecutor;
    AchSponsoredExecutorBase internal sponsored;
    MockStepAdapter internal stepAdapter;
    AchV2PairAdapterBase internal v2Adapter;
    MockV2Factory internal v2Factory;

    MockERC20 internal usdc;
    MockERC20 internal dai;

    event Paused(address account);
    event Unpaused(address account);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event NativeRescued(address indexed to, uint256 amount);
    event SponsoredExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 netOut,
        address recipient,
        address target,
        uint256 nonce
    );

    function setUp() public {
        user = vm.addr(userPk);
        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        routeExecutor = new AchRouteExecutorBase(safe, address(0), safe, 0, address(weth), address(permit2));
        sponsored = new AchSponsoredExecutorBase(safe, address(permit2));

        stepAdapter = new MockStepAdapter(address(routeExecutor));
        v2Factory = new MockV2Factory();
        address[] memory v2F = new address[](1);
        v2F[0] = address(v2Factory);
        uint32[] memory v2M = new uint32[](1);
        v2M[0] = 997;
        uint32[] memory v2D = new uint32[](1);
        v2D[0] = 1000;
        v2Adapter = new AchV2PairAdapterBase(address(routeExecutor), v2F, v2M, v2D);

        usdc = new MockERC20("USD Coin", "USDC", 6);
        dai = new MockERC20("Dai", "DAI", 18);

        vm.startPrank(safe);
        routeExecutor.addInitialAdapter(1, address(stepAdapter));
        routeExecutor.addInitialAdapter(2, address(v2Adapter));
        routeExecutor.activate();

        sponsored.addInputToken(address(usdc));
        sponsored.addInputToken(address(dai));
        sponsored.addInputToken(address(weth));
        sponsored.addTarget(address(routeExecutor));
        sponsored.addApprovalTarget(address(routeExecutor));
        sponsored.addRelayer(relayer);
        vm.stopPrank();

        vm.deal(user, 50 ether);
        usdc.mint(user, 1_000_000e6);
        dai.mint(user, 1_000_000e18);

        vm.startPrank(user);
        usdc.approve(address(permit2), type(uint256).max);
        dai.approve(address(permit2), type(uint256).max);
        weth.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function _sign(uint256 pk, AchSponsoredExecutorBase.Order memory order) internal view returns (bytes memory) {
        bytes32 digest = sponsored.signingDigest(order);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _buildRouteSwapCalldata(address tokenIn, address tokenOut, address recipient, uint256 amtIn, uint256 minOut, bytes memory route)
        internal
        view
        returns (bytes memory)
    {
        (,, uint64 ver) = routeExecutor.feeConfig();
        AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            recipient: recipient,
            amountIn: amtIn,
            minNetAmountOut: minOut,
            deadline: block.timestamp + 1 hours,
            feeConfigVersion: ver
        });
        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0});
        return abi.encodeWithSelector(routeExecutor.execute.selector, req, partner, route);
    }

    function _defaultOrder(uint256 amtIn, uint256 minOut, address tokenOut, bytes memory callData, uint256 nonce)
        internal
        view
        returns (AchSponsoredExecutorBase.Order memory)
    {
        return AchSponsoredExecutorBase.Order({
            user: user,
            tokenIn: address(dai),
            amountIn: amtIn,
            nonce: nonce,
            deadline: block.timestamp + 1 hours,
            target: address(routeExecutor),
            spender: address(routeExecutor),
            tokenOut: tokenOut,
            minAmountOut: minOut,
            recipient: user,
            value: 0,
            callData: callData
        });
    }

    // ── Admin & Constructor Tests ───────────────────────────────────────────────────────────

    function test_adminControlsAndConstructor() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new AchSponsoredExecutorBase(address(0), address(permit2));

        vm.expectRevert(AchSponsoredExecutorBase.InvalidDependency.selector);
        new AchSponsoredExecutorBase(safe, address(0x1234));

        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorBase.OwnershipRequired.selector);
        sponsored.renounceOwnership();

        // Ownable2Step
        address newSafe = address(0x5AF4);
        vm.prank(safe);
        sponsored.transferOwnership(newSafe);
        vm.prank(newSafe);
        sponsored.acceptOwnership();
        assertEq(sponsored.owner(), newSafe);
        vm.prank(newSafe);
        sponsored.transferOwnership(safe);
        vm.prank(safe);
        sponsored.acceptOwnership();

        // List getters
        assertTrue(sponsored.isInputToken(address(dai)));
        assertTrue(sponsored.isExecutionTarget(address(routeExecutor)));
        assertTrue(sponsored.isApprovalTarget(address(routeExecutor)));
        assertTrue(sponsored.isRelayer(relayer));
        assertEq(sponsored.getInputTokens().length, 3);
        assertEq(sponsored.getExecutionTargets().length, 1);
        assertEq(sponsored.getApprovalTargets().length, 1);
        assertEq(sponsored.getRelayers().length, 1);

        // Pause / unpause
        vm.prank(safe);
        vm.expectEmit(false, false, false, true);
        emit Paused(safe);
        sponsored.pause();
        assertTrue(sponsored.paused());
        vm.prank(safe);
        vm.expectEmit(false, false, false, true);
        emit Unpaused(safe);
        sponsored.unpause();
        assertFalse(sponsored.paused());

        // Rescue stray tokens / ETH (with events)
        dai.mint(address(sponsored), 5e18);
        vm.prank(safe);
        vm.expectEmit(true, true, false, true);
        emit TokensRescued(address(dai), safe, 5e18);
        sponsored.rescueTokens(address(dai), 5e18);
        assertEq(dai.balanceOf(safe), 5e18);

        vm.deal(address(sponsored), 1 ether);
        uint256 safeBefore = safe.balance;
        vm.prank(safe);
        vm.expectEmit(true, false, false, true);
        emit NativeRescued(safe, 1 ether);
        sponsored.rescueETH();
        assertEq(safe.balance - safeBefore, 1 ether);
    }

    // ── Execution: ERC20 -> ERC20 & ERC20 -> Native ETH ─────────────────────────────────────

    function test_sponsored_erc20ToErc20_and_erc20ToNativeEth() public {
        // 1. ERC20 -> ERC20 via MockStepAdapter
        bytes memory stepData = abi.encode(uint256(20000), uint8(0), bytes("")); // 2x
        bytes memory route = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(100e18), uint8(1), uint16(1), address(usdc), uint16(stepData.length), stepData
        );
        bytes memory callData = _buildRouteSwapCalldata(address(dai), address(usdc), user, 100e18, 190e18, route);
        AchSponsoredExecutorBase.Order memory order = _defaultOrder(100e18, 190e18, address(usdc), callData, 1);
        bytes memory sig = _sign(userPk, order);

        uint256 usdcBefore = usdc.balanceOf(user);
        vm.prank(relayer);
        vm.expectEmit(true, true, true, true);
        emit SponsoredExecuted(user, address(dai), address(usdc), 100e18, 200e18, user, address(routeExecutor), 1);
        uint256 netOut = sponsored.execute(order, sig);
        assertEq(netOut, 200e18);
        assertEq(usdc.balanceOf(user) - usdcBefore, 200e18);
        assertEq(dai.allowance(address(sponsored), address(routeExecutor)), 0);

        // 2. ERC20 -> Native ETH via real V2 pair
        address pair = v2Factory.createPair(address(dai), address(weth), 997, 1000);
        dai.mint(pair, 100_000e18);
        weth.deposit{value: 100 ether}();
        weth.transfer(pair, 100 ether);
        MockV2Pair(pair).syncReserves();

        bytes memory v2Compact = abi.encodePacked(address(v2Factory));
        bytes memory ethRoute = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(1000e18), uint8(1), uint16(2), address(weth), uint16(v2Compact.length), v2Compact
        );
        // Send ETH to sponsored executor so step 6 forwarding path is exercised too!
        bytes memory ethCallData =
            _buildRouteSwapCalldata(address(dai), address(0), address(sponsored), 1000e18, 0.9 ether, ethRoute);
        AchSponsoredExecutorBase.Order memory ethOrder =
            _defaultOrder(1000e18, 0.9 ether, address(0), ethCallData, 2);
        bytes memory ethSig = _sign(userPk, ethOrder);

        uint256 userEthBefore = user.balance;
        vm.prank(relayer);
        uint256 ethNet = sponsored.execute(ethOrder, ethSig);
        assertGt(ethNet, 0.9 ether);
        assertEq(user.balance - userEthBefore, ethNet);
        assertEq(address(sponsored).balance, 0);
        assertEq(dai.allowance(address(sponsored), address(routeExecutor)), 0);
    }

    function test_unusedInputRefundedToUser() public {
        // Order pulls 150 DAI via Permit2, but route only swaps 100 DAI -> 50 DAI refunded to user!
        bytes memory stepData = abi.encode(uint256(20000), uint8(0), bytes(""));
        bytes memory route = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(100e18), uint8(1), uint16(1), address(usdc), uint16(stepData.length), stepData
        );
        bytes memory callData = _buildRouteSwapCalldata(address(dai), address(usdc), user, 100e18, 190e18, route);
        AchSponsoredExecutorBase.Order memory order = _defaultOrder(150e18, 190e18, address(usdc), callData, 3);
        bytes memory sig = _sign(userPk, order);

        uint256 daiBefore = dai.balanceOf(user);
        vm.prank(relayer);
        sponsored.execute(order, sig);
        assertEq(daiBefore - dai.balanceOf(user), 100e18);
        assertEq(dai.balanceOf(address(sponsored)), 0);
        assertEq(dai.allowance(address(sponsored), address(routeExecutor)), 0);
    }

    // ── Negative Security Suite: Tampering, Replay, Relayer, Value, Reentrancy ──────────────

    function test_tamperingReplayNonceCancelAndValidationRejects() public {
        bytes memory stepData = abi.encode(uint256(10000), uint8(0), bytes(""));
        bytes memory route = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(50e18), uint8(1), uint16(1), address(usdc), uint16(stepData.length), stepData
        );
        bytes memory callData = _buildRouteSwapCalldata(address(dai), address(usdc), user, 50e18, 45e18, route);
        AchSponsoredExecutorBase.Order memory order = _defaultOrder(50e18, 45e18, address(usdc), callData, 10);
        bytes memory sig = _sign(userPk, order);

        // 1. Unauthorized relayer rejected
        vm.prank(stranger);
        vm.expectRevert(AchSponsoredExecutorBase.RelayerNotAllowed.selector);
        sponsored.execute(order, sig);

        // 2. Non-payable check: sending ETH with execute fails
        (bool payOk,) =
            address(sponsored).call{value: 1}(abi.encodeWithSelector(sponsored.execute.selector, order, sig));
        assertFalse(payOk);

        // 3. Nonzero order.value rejected
        AchSponsoredExecutorBase.Order memory badVal = _defaultOrder(50e18, 45e18, address(usdc), callData, 10);
        badVal.value = 1;
        bytes memory badValSig = _sign(userPk, badVal);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBase.BadValue.selector);
        sponsored.execute(badVal, badValSig);

        // 4. Tampering any signed field fails Permit2 signature check
        AchSponsoredExecutorBase.Order memory tampered = _defaultOrder(50e18, 45e18, address(usdc), callData, 10);
        tampered.recipient = stranger;
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        sponsored.execute(tampered, sig);

        tampered = _defaultOrder(50e18, 45e18, address(usdc), callData, 10);
        tampered.minAmountOut = 1;
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        sponsored.execute(tampered, sig);

        tampered = _defaultOrder(50e18, 45e18, address(usdc), callData, 10);
        tampered.callData = bytes.concat(callData, hex"00");
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        sponsored.execute(tampered, sig);

        // 5. Expired deadline rejected
        tampered = _defaultOrder(50e18, 45e18, address(usdc), callData, 10);
        tampered.deadline = block.timestamp - 1;
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBase.DeadlineExpired.selector);
        sponsored.execute(tampered, sig);

        // 6. Paused rejects
        vm.prank(safe);
        sponsored.pause();
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBase.EnforcedPause.selector);
        sponsored.execute(order, sig);
        vm.prank(safe);
        sponsored.unpause();

        // 7. Execute succeeds, then replay fails
        vm.prank(relayer);
        sponsored.execute(order, sig);

        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidNonce.selector);
        sponsored.execute(order, sig);

        // 8. Cancelled nonce fails
        AchSponsoredExecutorBase.Order memory order2 = _defaultOrder(50e18, 45e18, address(usdc), callData, 11);
        bytes memory sig2 = _sign(userPk, order2);
        vm.prank(user);
        permit2.invalidateUnorderedNonces(0, 1 << 11);
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidNonce.selector);
        sponsored.execute(order2, sig2);

        // 9. Taxed input token rejected
        MockFeeOnTransferToken feeIn = new MockFeeOnTransferToken(100);
        feeIn.mint(user, 1000e18);
        vm.prank(user);
        feeIn.approve(address(permit2), type(uint256).max);
        vm.prank(safe);
        sponsored.addInputToken(address(feeIn));

        AchSponsoredExecutorBase.Order memory feeOrder = _defaultOrder(50e18, 45e18, address(usdc), callData, 12);
        feeOrder.tokenIn = address(feeIn);
        bytes memory feeSig = _sign(userPk, feeOrder);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBase.TaxedInputUnsupported.selector);
        sponsored.execute(feeOrder, feeSig);
    }

    function test_reentrancyViaNativeRecipientBlocked() public {
        address pair = v2Factory.createPair(address(dai), address(weth), 997, 1000);
        dai.mint(pair, 100_000e18);
        weth.deposit{value: 100 ether}();
        weth.transfer(pair, 100 ether);
        MockV2Pair(pair).syncReserves();

        MockReenteringTarget attacker = new MockReenteringTarget();
        bytes memory v2Compact = abi.encodePacked(address(v2Factory));
        bytes memory ethRoute = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(1000e18), uint8(1), uint16(2), address(weth), uint16(v2Compact.length), v2Compact
        );
        bytes memory ethCallData =
            _buildRouteSwapCalldata(address(dai), address(0), address(attacker), 1000e18, 0.9 ether, ethRoute);
        AchSponsoredExecutorBase.Order memory order =
            _defaultOrder(1000e18, 0.9 ether, address(0), ethCallData, 20);
        order.recipient = address(attacker);
        bytes memory sig = _sign(userPk, order);

        attacker.configure(
            address(sponsored),
            abi.encodeWithSelector(sponsored.execute.selector, order, sig)
        );
        vm.prank(relayer);
        sponsored.execute(order, sig);
        assertTrue(attacker.attempted());
        assertFalse(attacker.reentrySucceeded());
    }

    // ── Fuzz Test ───────────────────────────────────────────────────────────────────────────

    function testFuzz_sponsoredSwap(uint96 amtRaw, uint256 nonce) public {
        uint256 amt = bound(uint256(amtRaw), 1e12, 50_000e18);
        dai.mint(user, amt);

        bytes memory stepData = abi.encode(uint256(15000), uint8(0), bytes("")); // 1.5x
        bytes memory route = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(amt), uint8(1), uint16(1), address(usdc), uint16(stepData.length), stepData
        );
        uint256 expectedOut = (amt * 15000) / 10000;
        bytes memory callData = _buildRouteSwapCalldata(address(dai), address(usdc), user, amt, expectedOut, route);
        AchSponsoredExecutorBase.Order memory order = _defaultOrder(amt, expectedOut, address(usdc), callData, nonce);
        bytes memory sig = _sign(userPk, order);

        vm.prank(safe);
        sponsored.setRelayerEnforcement(false);

        uint256 usdcBefore = usdc.balanceOf(user);
        vm.prank(stranger);
        uint256 netOut = sponsored.execute(order, sig);
        assertEq(netOut, expectedOut);
        assertEq(usdc.balanceOf(user) - usdcBefore, expectedOut);
    }

    // ── Audit Remediation Regression Tests (BASE-04, CROSS-02/ARC-05, CROSS-02/ARC-10) ──────

    function test_CROSS02_slot1Packing_pausedAndRelayerEnforcement() public {
        vm.prank(safe);
        sponsored.transferOwnership(address(0x123456));
        vm.prank(safe);
        sponsored.pause();
        vm.prank(safe);
        sponsored.setRelayerEnforcement(false);

        // Slot 0 = _owner; Slot 1 = _pendingOwner[20B] | paused[1B] | relayerEnforcement[1B]
        bytes32 slot1 = vm.load(address(sponsored), bytes32(uint256(1)));
        assertEq(address(uint160(uint256(slot1))), address(0x123456));
        assertEq((uint256(slot1) >> 160) & 1, 1); // paused == true
        assertEq((uint256(slot1) >> 168) & 1, 0); // relayerEnforcement == false

        vm.prank(safe);
        sponsored.unpause();
        vm.prank(safe);
        sponsored.setRelayerEnforcement(true);

        slot1 = vm.load(address(sponsored), bytes32(uint256(1)));
        assertEq((uint256(slot1) >> 160) & 1, 0); // paused == false
        assertEq((uint256(slot1) >> 168) & 1, 1); // relayerEnforcement == true
    }

    function test_CROSS02_revertBombTruncatedTo512Bytes() public {
        MockRevertBombTarget bomb = new MockRevertBombTarget();
        vm.prank(safe);
        sponsored.addTarget(address(bomb));

        AchSponsoredExecutorBase.Order memory order = AchSponsoredExecutorBase.Order({
            user: user,
            tokenIn: address(dai),
            amountIn: 10e18,
            nonce: 777,
            deadline: block.timestamp + 1 hours,
            target: address(bomb),
            spender: address(0),
            tokenOut: address(usdc),
            minAmountOut: 1,
            recipient: user,
            value: 0,
            callData: hex"12345678"
        });
        bytes memory sig = _sign(userPk, order);

        vm.prank(relayer);
        (bool ok, bytes memory rawRevert) =
            address(sponsored).call(abi.encodeWithSelector(sponsored.execute.selector, order, sig));
        assertFalse(ok);
        assertEq(bytes4(rawRevert), AchSponsoredExecutorBase.ExternalCallFailed.selector);

        // Strip 4-byte error selector and decode the bounded bytes returnData
        bytes memory stripped = new bytes(rawRevert.length - 4);
        for (uint256 i; i < stripped.length; ++i) {
            stripped[i] = rawRevert[i + 4];
        }
        bytes memory bounded = abi.decode(stripped, (bytes));
        assertEq(bounded.length, sponsored.MAX_REVERT_BYTES());
        assertEq(bounded.length, 512);
    }

    function test_BASE04_strayEthGainedOnErc20OutputRefundedToUser() public {
        MockStrayEthTarget target = new MockStrayEthTarget();
        vm.deal(address(target), 1 ether);
        vm.startPrank(safe);
        sponsored.addTarget(address(target));
        sponsored.addApprovalTarget(address(target));
        vm.stopPrank();

        bytes memory callData = abi.encodeWithSelector(
            target.deliverWithStrayEth.selector,
            address(dai),
            address(usdc),
            stranger,
            100e18,
            250e6,
            0.25 ether
        );
        AchSponsoredExecutorBase.Order memory order = AchSponsoredExecutorBase.Order({
            user: user,
            tokenIn: address(dai),
            amountIn: 100e18,
            nonce: 888,
            deadline: block.timestamp + 1 hours,
            target: address(target),
            spender: address(target),
            tokenOut: address(usdc),
            minAmountOut: 250e6,
            recipient: stranger, // different from order.user to prove ETH goes to order.user!
            value: 0,
            callData: callData
        });
        bytes memory sig = _sign(userPk, order);

        uint256 userEthBefore = user.balance;
        uint256 strangerUsdcBefore = usdc.balanceOf(stranger);

        vm.prank(relayer);
        uint256 netOut = sponsored.execute(order, sig);

        assertEq(netOut, 250e6);
        assertEq(usdc.balanceOf(stranger) - strangerUsdcBefore, 250e6);
        assertEq(user.balance - userEthBefore, 0.25 ether);
        assertEq(address(sponsored).balance, 0);
    }

    function test_BASE04_rescueGuardsNonReentrantZeroAmountAndEoaApprovalRejected() public {
        // 1. EOA approval target rejected
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorBase.SpenderNotAllowed.selector);
        sponsored.addApprovalTarget(address(0xE0A1));

        // 2. Zero amount / zero balance rejected on rescueTokens & rescueETH
        vm.startPrank(safe);
        vm.expectRevert(AchSponsoredExecutorBase.ZeroAmount.selector);
        sponsored.rescueTokens(address(dai), 0);

        vm.expectRevert(AchSponsoredExecutorBase.ZeroAmount.selector);
        sponsored.rescueTokens(address(dai), 1);

        vm.expectRevert(AchSponsoredExecutorBase.ZeroAmount.selector);
        sponsored.rescueETH();
        vm.stopPrank();

        // 3. rescueETH nonReentrant blocks owner receive() reentrancy
        MockReentrantRescueOwner reOwner = new MockReentrantRescueOwner();
        AchSponsoredExecutorBase guarded = new AchSponsoredExecutorBase(address(reOwner), address(permit2));
        reOwner.setSponsored(address(guarded));
        vm.deal(address(guarded), 1 ether);
        reOwner.callRescueETH();
        assertTrue(reOwner.reentryAttempted());
        assertFalse(reOwner.reentrySucceeded());

        // 4. rescueTokens nonReentrant blocks malicious token transfer() reentrancy
        MockReentrantRescueToken reTok = new MockReentrantRescueToken();
        reTok.mint(address(guarded), 10e18);
        reTok.setTarget(address(guarded));
        reOwner.callRescueTokens(address(reTok), 5e18);
        assertTrue(reTok.reentryAttempted());
        assertFalse(reTok.reentrySucceeded());
    }
}
