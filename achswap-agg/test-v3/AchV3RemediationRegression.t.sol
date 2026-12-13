// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AchRouteExecutorV3} from "../src/v3/AchRouteExecutorV3.sol";
import {AchRouteExecutorV2} from "../src/v2/AchRouteExecutorV2.sol";
import {AchV2PairAdapterV3} from "../src/v3/AchV2PairAdapterV3.sol";
import {AchV3PoolAdapterV3} from "../src/v3/AchV3PoolAdapterV3.sol";
import {AchV3PoolAdapterV2} from "../src/v2/AchV3PoolAdapterV2.sol";
import {AchV4HookAdapterV3} from "../src/v3/AchV4HookAdapterV3.sol";
import {AchLunyaPoolAdapterV3} from "../src/v3/AchLunyaPoolAdapterV3.sol";
import {AchVirtualsBondingAdapterV3} from "../src/v3/AchVirtualsBondingAdapterV3.sol";
import {AchInfinityCLAdapterV3} from "../src/v3/AchInfinityCLAdapterV3.sol";
import {AchSponsoredExecutorV4} from "../src/v3/AchSponsoredExecutorV4.sol";
import {DeployArcV3} from "../script/DeployArcV3.s.sol";
import {PoolKey, Currency} from "../src/interfaces/IShared.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockArcUsdc} from "../src/mocks/MockArcNative.sol";
import {MockPermit2Witness} from "../src/mocks/MockPermit2Witness.sol";
import {MockV2Factory, MockV3Factory} from "../src/mocks/MockDexRouters.sol";
import {MockVirtualsFactory, MockVirtualsRouter, MockVirtualsPair} from "../src/mocks/MockVirtuals.sol";
import {MockLunyaFactory, MockDirectCLPool} from "../src/execution/test/DirectPoolTestMocks.sol";
import {
    MockRouteAdapterV3,
    MockOverflowSafeV2Pair,
    MockBoolVirtualsBonding,
    MockPullTrackingERC20,
    MockV4ManagerReturnCheck,
    MockInfinityVaultReturnCheck,
    MockInfinityCLManagerCheck
} from "./MocksV3.sol";
import {RouteBuilderV3} from "./RouteBuilderV3.sol";

contract AchV3RemediationRegressionTest is Test {
    uint256 internal constant SCALE = 1e12;
    bytes4 internal constant UNI_CALLBACK = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant LUNYA_CALLBACK = bytes4(0xd9c40d3a);

    address internal user = makeAddr("user");
    address internal safe = makeAddr("safe");
    address internal safe2 = makeAddr("safe2");
    address internal operator = makeAddr("operator");
    address internal partner = makeAddr("partner");
    address internal attacker = makeAddr("attacker");

    MockArcUsdc internal usdc;
    MockPermit2Witness internal permit2;
    AchRouteExecutorV3 internal ex;
    MockRouteAdapterV3 internal mockAdapter;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;

    // Cold-slot instances deployed in setUp() for realistic cold-tx 1-leg gas benchmarks
    AchRouteExecutorV2 internal coldV2Zero;
    AchRouteExecutorV3 internal coldV3Zero;
    AchRouteExecutorV2 internal coldV2Fee;
    AchRouteExecutorV3 internal coldV3Fee;
    MockV3Factory internal benchFactoryV2Zero;
    MockV3Factory internal benchFactoryV3Zero;
    MockV3Factory internal benchFactoryV2Fee;
    MockV3Factory internal benchFactoryV3Fee;

    function setUp() public {
        vm.deal(user, 100 ether);
        usdc = new MockArcUsdc();
        permit2 = new MockPermit2Witness();
        ex = new AchRouteExecutorV3(safe, operator, safe, 25, address(usdc), SCALE, address(permit2));
        mockAdapter = new MockRouteAdapterV3(address(ex));
        vm.startPrank(safe);
        ex.addInitialAdapter(1, address(mockAdapter));
        ex.activate();
        vm.stopPrank();

        tokenA = new MockERC20("TokenA", "A", 18);
        tokenB = new MockERC20("TokenB", "B", 18);
        tokenA.mint(user, 1_000_000e18);
        tokenB.mint(user, 1_000_000e18);
        vm.startPrank(user);
        tokenA.approve(address(ex), type(uint256).max);
        tokenB.approve(address(ex), type(uint256).max);
        vm.stopPrank();

        // Setup symmetric cold-slot 1-leg benchmark stacks (0 bps & 25 bps), each with its own fresh factory & pool
        benchFactoryV2Zero = _makeV3PoolStack();
        benchFactoryV3Zero = _makeV3PoolStack();
        benchFactoryV2Fee = _makeV3PoolStack();
        benchFactoryV3Fee = _makeV3PoolStack();

        uint8[] memory kms = new uint8[](1);
        kms[0] = 1;
        bytes4[] memory sels = new bytes4[](1);
        sels[0] = UNI_CALLBACK;
        address[] memory fs = new address[](1);

        fs[0] = address(benchFactoryV2Zero);
        coldV2Zero = new AchRouteExecutorV2(safe, 0, address(usdc), SCALE);
        coldV2Zero.addInitialAdapter(3, address(new AchV3PoolAdapterV2(address(coldV2Zero), fs, kms, sels)));
        coldV2Zero.activate();

        fs[0] = address(benchFactoryV3Zero);
        coldV3Zero = new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        vm.startPrank(safe);
        coldV3Zero.addInitialAdapter(3, address(new AchV3PoolAdapterV3(address(coldV3Zero), fs, kms, sels)));
        coldV3Zero.activate();
        vm.stopPrank();

        fs[0] = address(benchFactoryV2Fee);
        coldV2Fee = new AchRouteExecutorV2(safe, 25, address(usdc), SCALE);
        coldV2Fee.addInitialAdapter(3, address(new AchV3PoolAdapterV2(address(coldV2Fee), fs, kms, sels)));
        coldV2Fee.activate();

        fs[0] = address(benchFactoryV3Fee);
        coldV3Fee = new AchRouteExecutorV3(safe, operator, safe, 25, address(usdc), SCALE, address(permit2));
        vm.startPrank(safe);
        coldV3Fee.addInitialAdapter(3, address(new AchV3PoolAdapterV3(address(coldV3Fee), fs, kms, sels)));
        coldV3Fee.activate();
        vm.stopPrank();

        vm.startPrank(user);
        tokenA.approve(address(coldV2Zero), type(uint256).max);
        tokenA.approve(address(coldV3Zero), type(uint256).max);
        tokenA.approve(address(coldV2Fee), type(uint256).max);
        tokenA.approve(address(coldV3Fee), type(uint256).max);
        vm.stopPrank();

        // Warm user & safe tokenB slots cleanly so only executor/adapter execution diffs are measured
        tokenB.mint(user, 1);
        tokenB.mint(safe, 1);
    }

    function _makeV3PoolStack() internal returns (MockV3Factory f) {
        f = new MockV3Factory();
        MockDirectCLPool pool = new MockDirectCLPool(address(tokenA), address(tokenB), UNI_CALLBACK);
        f.setPool(address(tokenA), address(tokenB), 500, address(pool));
        tokenA.mint(address(pool), 100_000_000);
        tokenB.mint(address(pool), 100_000_000);
    }

    function _req(address tIn, address tOut, uint256 amtIn, uint256 minOut, uint64 ver)
        internal
        view
        returns (AchRouteExecutorV3.SwapRequest memory)
    {
        return AchRouteExecutorV3.SwapRequest({
            tokenIn: tIn,
            tokenOut: tOut,
            recipient: user,
            amountIn: amtIn,
            minNetAmountOut: minOut,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
    }

    function _partner0() internal pure returns (AchRouteExecutorV3.PartnerFeeConfig memory) {
        return AchRouteExecutorV3.PartnerFeeConfig(address(0), 0);
    }

    /* ── ARC-01 & CROSS-03/BASE-07 & CROSS-03/BASE-10: V4 Native USDC Dust & Sweep ── */

    function test_ARC01_V4NativeUsdcDustZeroBleedAndSweep() public {
        MockV4ManagerReturnCheck mgr = new MockV4ManagerReturnCheck();
        vm.deal(address(mgr), 100 ether);
        AchRouteExecutorV3 exec0 =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchV4HookAdapterV3 v4 =
            new AchV4HookAdapterV3(address(exec0), address(mgr), address(usdc), SCALE, safe, operator);
        vm.startPrank(safe);
        exec0.addInitialAdapter(4, address(v4));
        exec0.activate();
        vm.stopPrank();

        vm.prank(user);
        tokenB.approve(address(exec0), type(uint256).max);

        PoolKey memory natKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(tokenB)),
            fee: 500,
            tickSpacing: 10,
            hooks: address(0)
        });
        bytes memory data = abi.encode(natKey, false, uint160(0), bytes(""));

        // Swap 1: 1e12 tokenB @ 1.5x = 1.5e12 native wei -> whole 1e12 to executor, 0.5e12 dust to adapter
        bytes memory r1 = RouteBuilderV3.singleStepLinear(0x01, uint128(1e12), 4, address(usdc), data);
        uint256 userBefore1 = user.balance;
        vm.prank(user);
        uint256 out1 = exec0.execute(_req(address(tokenB), address(0), 1e12, 1, 1), _partner0(), r1);
        assertEq(out1, 1e12);
        assertEq(user.balance - userBefore1, 1e12);
        assertEq(address(exec0).balance, 0, "executor must trap zero sub-scale dust");
        assertEq(address(v4).balance, 0.5e12, "adapter holds fractional dust");
        assertEq(mgr.lastCallbackReturnLen(), 0, "BASE-10: unlockCallback must return empty bytes");

        // Swap 2: identical swap MUST pay 1e12 (NO cross-swap bleed into 2e12!)
        uint256 userBefore2 = user.balance;
        vm.prank(user);
        uint256 out2 = exec0.execute(_req(address(tokenB), address(0), 1e12, 1, 1), _partner0(), r1);
        assertEq(out2, 1e12);
        assertEq(user.balance - userBefore2, 1e12);
        assertEq(address(exec0).balance, 0);
        assertEq(address(v4).balance, 1e12);

        // Swap 3: output < nativeScale (0.5e12 @ 1.0x) reverts ZeroOutput()
        mgr.setRateBps(10000);
        bytes memory rSmall = RouteBuilderV3.singleStepLinear(0x01, uint128(0.5e12), 4, address(usdc), data);
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterV3.ZeroOutput.selector);
        exec0.execute(_req(address(tokenB), address(0), 0.5e12, 1, 1), _partner0(), rSmall);

        // Direct ETH transfer to adapter from non-manager reverts NotManager()
        vm.prank(attacker);
        (bool directOk,) = address(v4).call{value: 1}("");
        assertFalse(directOk);

        // sweepNativeDust permissions & recipient guards
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        v4.sweepNativeDust(safe2);

        address[5] memory badRecipients =
            [address(0), address(v4), address(exec0), address(mgr), address(usdc)];
        for (uint256 i; i < badRecipients.length; ++i) {
            vm.prank(safe);
            vm.expectRevert(AchV4HookAdapterV3.InvalidRecipient.selector);
            v4.sweepNativeDust(badRecipients[i]);
        }

        uint256 safe2Before = safe2.balance;
        vm.prank(safe);
        vm.expectEmit(true, false, false, true, address(v4));
        emit AchV4HookAdapterV3.NativeDustSwept(safe2, 1e12);
        v4.sweepNativeDust(safe2);
        assertEq(safe2.balance - safe2Before, 1e12);
        assertEq(address(v4).balance, 0);

        // Sweeping with 0 balance reverts ZeroOutput()
        vm.prank(safe);
        vm.expectRevert(AchV4HookAdapterV3.ZeroOutput.selector);
        v4.sweepNativeDust(safe2);
    }

    function test_CROSS03_BASE07_V4ConstructorGuards() public {
        MockV4ManagerReturnCheck mgr = new MockV4ManagerReturnCheck();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new AchV4HookAdapterV3(address(ex), address(mgr), address(usdc), SCALE, address(0), operator);

        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        new AchV4HookAdapterV3(address(ex), address(mgr), address(usdc), SCALE, address(ex), operator);

        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        new AchV4HookAdapterV3(address(ex), address(mgr), address(usdc), SCALE, address(mgr), operator);

        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        new AchV4HookAdapterV3(address(ex), address(mgr), address(usdc), SCALE, address(usdc), operator);

        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        new AchV4HookAdapterV3(address(ex), address(mgr), address(usdc), SCALE, safe, address(ex));

        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        new AchV4HookAdapterV3(address(ex), address(mgr), address(usdc), SCALE, safe, address(mgr));

        vm.expectRevert(AchV4HookAdapterV3.InvalidConfig.selector);
        new AchV4HookAdapterV3(address(ex), address(mgr), address(usdc), SCALE, safe, address(usdc));
    }

    /* ── ARC-02: Route Versioning 3 & 4 and Legacy V2 Rejection ── */

    function test_ARC02_RouteVersionsAndLegacyV2Rejected() public {
        assertEq(ex.ROUTE_VERSION_LINEAR(), 3);
        assertEq(ex.ROUTE_VERSION_DAG(), 4);

        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));
        uint8[4] memory badVersions = [0, 1, 2, 5];
        for (uint256 i; i < badVersions.length; ++i) {
            bytes memory route = abi.encodePacked(
                badVersions[i],
                uint8(0),
                uint8(1),
                uint128(1000),
                uint8(1),
                uint16(1),
                address(tokenB),
                uint16(d0.length),
                d0
            );
            vm.prank(user);
            vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
            ex.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), _partner0(), route);
        }
    }

    /* ── ARC-03: V2 Pair Math.mulDiv Overflow Prevention ── */

    function test_ARC03_V2PairLargeInputAndReservesNoOverflow() public {
        MockV2Factory factory = new MockV2Factory();
        MockOverflowSafeV2Pair pair = new MockOverflowSafeV2Pair(address(tokenA), address(tokenB), 999_900, 1_000_000);
        factory.setPair(address(tokenA), address(tokenB), address(pair));

        uint112 rIn = type(uint112).max;
        uint112 rOut = uint112(1) << 111;
        if (address(tokenA) < address(tokenB)) {
            pair.setReserves(rIn, rOut);
        } else {
            pair.setReserves(rOut, rIn);
        }
        tokenA.mint(address(pair), rIn);
        tokenB.mint(address(pair), rOut);

        address[] memory fs = new address[](1);
        fs[0] = address(factory);
        uint32[] memory ms = new uint32[](1);
        ms[0] = 999_900;
        uint32[] memory ds = new uint32[](1);
        ds[0] = 1_000_000;

        AchRouteExecutorV3 exec0 =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchV2PairAdapterV3 v2 = new AchV2PairAdapterV3(address(exec0), fs, ms, ds);
        vm.startPrank(safe);
        exec0.addInitialAdapter(2, address(v2));
        exec0.activate();
        vm.stopPrank();

        uint128 amtIn = type(uint128).max;
        tokenA.mint(user, amtIn);
        vm.prank(user);
        tokenA.approve(address(exec0), type(uint256).max);

        // inWithFee * reserveOut ≈ 2^148 * 2^111 = 2^259 > 2^256 (would overflow without Math.mulDiv!)
        uint256 inWithFee = uint256(amtIn) * 999_900;
        uint256 expectedOut = Math.mulDiv(inWithFee, uint256(rOut), uint256(rIn) * 1_000_000 + inWithFee);

        bytes memory route =
            RouteBuilderV3.singleStepLinear(0x01, amtIn, 2, address(tokenB), RouteBuilderV3.packV2Pair(address(factory)));
        vm.prank(user);
        uint256 out = exec0.execute(_req(address(tokenA), address(tokenB), amtIn, 1, 1), _partner0(), route);
        assertEq(out, expectedOut);
        assertGt(out, 0);
    }

    /* ── ARC-04: Virtuals Bonding Bool Check ── */

    function test_ARC04_VirtualsBondingFalseReturnRevertsSwapFailed() public {
        MockERC20 asset = new MockERC20("VIRTUAL", "VIRTUAL", 18);
        MockERC20 launch = new MockERC20("Launch", "LAUNCH", 18);
        MockVirtualsFactory vf = new MockVirtualsFactory();
        MockVirtualsRouter vr = new MockVirtualsRouter(address(asset), safe2);
        MockBoolVirtualsBonding vb = new MockBoolVirtualsBonding(address(vr));
        MockVirtualsPair vp = new MockVirtualsPair();
        vf.setPair(address(launch), address(asset), address(vp));

        AchRouteExecutorV3 exec0 =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchVirtualsBondingAdapterV3 va =
            new AchVirtualsBondingAdapterV3(address(exec0), address(vb), address(vr), address(vf), address(asset));
        vm.startPrank(safe);
        exec0.addInitialAdapter(6, address(va));
        exec0.activate();
        vm.stopPrank();

        asset.mint(user, 100e18);
        launch.mint(user, 100e18);
        vm.startPrank(user);
        asset.approve(address(exec0), type(uint256).max);
        launch.approve(address(exec0), type(uint256).max);
        vm.stopPrank();

        vb.setReturnOk(false);

        bytes memory buyR = RouteBuilderV3.singleStepLinear(0x01, 10e18, 6, address(launch), "");
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterV3.SwapFailed.selector);
        exec0.execute(_req(address(asset), address(launch), 10e18, 1, 1), _partner0(), buyR);

        bytes memory sellR = RouteBuilderV3.singleStepLinear(0x01, 10e18, 6, address(asset), "");
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterV3.SwapFailed.selector);
        exec0.execute(_req(address(launch), address(asset), 10e18, 1, 1), _partner0(), sellR);
    }

    /* ── ARC-06 & CROSS-03/BASE-05/BASE-06: nativeAlias, Events, Overwrite Cancel, Permit2 Digest ── */

    function test_ARC06_CROSS03_NativeAliasEventsOverwriteAndPermit2Digest() public {
        // 1. Constructor rejects nativeAlias as initialOwner, initialOperator, safe, permit2
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        new AchRouteExecutorV3(address(usdc), operator, safe, 0, address(usdc), SCALE, address(permit2));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        new AchRouteExecutorV3(safe, address(usdc), safe, 0, address(usdc), SCALE, address(permit2));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        new AchRouteExecutorV3(safe, operator, address(usdc), 0, address(usdc), SCALE, address(permit2));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(usdc));
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        new AchRouteExecutorV3(safe, address(permit2), safe, 0, address(usdc), SCALE, address(permit2));

        // 2. _checkRecipient & _checkAdapter reject nativeAlias (and executor)
        bytes memory r = RouteBuilderV3.singleStepLinear(
            0x01, 1000, 1, address(tokenB), abi.encode(uint256(10000), uint8(0), bytes(""))
        );
        AchRouteExecutorV3.SwapRequest memory badRec = _req(address(tokenA), address(tokenB), 1000, 1, 1);
        badRec.recipient = address(usdc);
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        ex.execute(badRec, _partner0(), r);

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        ex.execute(_req(address(tokenA), address(tokenB), 1000, 1, 1), AchRouteExecutorV3.PartnerFeeConfig(address(usdc), 10), r);

        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.InvalidConfig.selector);
        ex.scheduleProtocolFeeRecipient(address(usdc));

        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.InvalidAdapter.selector);
        ex.scheduleAdapter(9, address(usdc));

        vm.prank(safe);
        vm.expectRevert(AchRouteExecutorV3.InvalidAdapter.selector);
        ex.scheduleAdapter(9, address(ex));

        // 3. permit2SigningDigest rejects tokenIn == address(0)
        vm.expectRevert(AchRouteExecutorV3.UnsupportedToken.selector);
        ex.permit2SigningDigest(_req(address(0), address(tokenB), 1000, 1, 1), _partner0(), keccak256(r), 1, block.timestamp + 100);

        // 4. Executed emits post-dust amountIn & address(0) partnerRecipient when bps == 0
        uint256 val = 1000 * SCALE + 777;
        bytes memory rNat = RouteBuilderV3.singleStepLinear(
            0x01, 1000, 1, address(tokenB), abi.encode(uint256(10000), uint8(0), bytes(""))
        );
        vm.prank(user);
        vm.expectEmit(true, true, true, true, address(ex));
        emit AchRouteExecutorV3.Executed(
            user,
            user,
            address(tokenB),
            address(0),
            1000 * SCALE, // post-dust spent amountIn (not 1000 * SCALE + 777)
            1000,
            998,
            2,
            address(0), // bps == 0 emits address(0) even though partner.recipient != 0
            0,
            keccak256(rNat)
        );
        ex.execute{value: val}(
            _req(address(0), address(tokenB), val, 1, 1),
            AchRouteExecutorV3.PartnerFeeConfig(partner, 0),
            rNat
        );

        // 5. Timelock overwrites emit *Cancelled for previous pending item
        MockRouteAdapterV3 a2 = new MockRouteAdapterV3(address(ex));
        MockRouteAdapterV3 a3 = new MockRouteAdapterV3(address(ex));
        vm.prank(safe);
        ex.scheduleAdapter(2, address(a2));
        vm.prank(safe);
        vm.expectEmit(true, true, false, false, address(ex));
        emit AchRouteExecutorV3.AdapterCancelled(2, address(a2));
        ex.scheduleAdapter(2, address(a3));

        vm.prank(safe);
        ex.scheduleProtocolFee(50);
        vm.prank(safe);
        vm.expectEmit(false, false, false, true, address(ex));
        emit AchRouteExecutorV3.ProtocolFeeCancelled(50);
        ex.scheduleProtocolFee(75);

        vm.prank(safe);
        ex.scheduleProtocolFeeRecipient(safe2);
        vm.prank(safe);
        vm.expectEmit(true, false, false, false, address(ex));
        emit AchRouteExecutorV3.FeeRecipientCancelled(safe2);
        ex.scheduleProtocolFeeRecipient(partner);
    }

    /* ── ARC-07 & ARC-08: Single-Slot FeeConfig Packing & ABI Compatibility ── */

    function test_ARC07_ARC08_FeeConfigPackingAndAbiCompat() public {
        // Slot 0 = _owner, Slot 1 = _pendingOwner, Slot 2 = packed FeeConfig
        bytes32 slot2 = vm.load(address(ex), bytes32(uint256(2)));
        address unpackedRec = address(uint160(uint256(slot2)));
        uint16 unpackedBps = uint16(uint256(slot2) >> 160);
        uint64 unpackedVer = uint64(uint256(slot2) >> 176);
        bool unpackedPaused = ((uint256(slot2) >> 240) & 1) == 1;
        bool unpackedInit = ((uint256(slot2) >> 248) & 1) == 1;

        (address rec, uint16 bps, uint64 ver) = ex.feeConfig();
        assertEq(unpackedRec, rec);
        assertEq(unpackedBps, bps);
        assertEq(unpackedVer, ver);
        assertEq(unpackedPaused, ex.paused());
        assertEq(unpackedInit, ex.initialized());
        assertEq(rec, safe);
        assertEq(bps, 25);
        assertEq(ver, 1);
        assertFalse(unpackedPaused);
        assertTrue(unpackedInit);

        // Zero-fee fast path (ARC-08)
        bytes memory r = RouteBuilderV3.singleStepLinear(
            0x01, 1000, 1, address(tokenB), abi.encode(uint256(10000), uint8(0), bytes(""))
        );
        vm.prank(user);
        uint256 out = coldV3Zero.execute(
            _req(address(tokenA), address(tokenB), 1000, 1, 1),
            _partner0(),
            RouteBuilderV3.singleStepLinear(
                0x01, 1000, 3, address(tokenB), RouteBuilderV3.packV3Pool(address(benchFactoryV3Zero), 500)
            )
        );
        assertEq(out, 2000);
        assertEq(r.length > 0, true);
    }

    /* ── ARC-11 & BASE-10: Ultra-Compact 5B/25B InfinityCL & 1B Lunya Payloads ── */

    function test_ARC11_BASE10_CompactInfinityCL5B25BAndLunya1B() public {
        // 1. Infinity CL 5B & 25B
        MockInfinityVaultReturnCheck vault = new MockInfinityVaultReturnCheck();
        MockInfinityCLManagerCheck mgr = new MockInfinityCLManagerCheck(address(vault));
        vault.setManager(address(mgr));

        AchRouteExecutorV3 exec0 =
            new AchRouteExecutorV3(safe, operator, safe, 0, address(usdc), SCALE, address(permit2));
        AchInfinityCLAdapterV3 icl = new AchInfinityCLAdapterV3(address(exec0), address(mgr), address(vault));
        vm.startPrank(safe);
        exec0.addInitialAdapter(8, address(icl));
        exec0.activate();
        vm.stopPrank();

        tokenA.mint(address(vault), 1_000_000);
        tokenB.mint(address(vault), 1_000_000);
        vm.startPrank(user);
        tokenA.approve(address(exec0), type(uint256).max);
        tokenB.approve(address(exec0), type(uint256).max);
        vm.stopPrank();

        bytes memory p5 = RouteBuilderV3.packInfinityCL5B(500, 10);
        assertEq(p5.length, 5);
        vm.prank(user);
        assertEq(
            exec0.execute(
                _req(address(tokenA), address(tokenB), 1000, 1, 1),
                _partner0(),
                RouteBuilderV3.singleStepLinear(0x01, 1000, 8, address(tokenB), p5)
            ),
            2000
        );
        assertEq(vault.lastCallbackReturnLen(), 0, "BASE-10: lockAcquired must return empty bytes");
        assertEq(mgr.lastFee(), 500);
        assertEq(mgr.lastParams(), bytes32(uint256(10) << 16));

        uint160 customLimit = 4295128749;
        bytes memory p25 = RouteBuilderV3.packInfinityCL25B(3000, 60, customLimit);
        assertEq(p25.length, 25);
        vm.prank(user);
        assertEq(
            exec0.execute(
                _req(address(tokenB), address(tokenA), 500, 1, 1),
                _partner0(),
                RouteBuilderV3.singleStepLinear(0x01, 500, 8, address(tokenA), p25)
            ),
            1000
        );
        assertEq(mgr.lastFee(), 3000);
        assertEq(mgr.lastParams(), bytes32(uint256(60) << 16));
        assertEq(mgr.lastLimit(), customLimit);

        // Negative checks on 5B/25B InfinityCL
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterV3.UnsupportedHookOrFee.selector);
        exec0.execute(
            _req(address(tokenA), address(tokenB), 100, 1, 1),
            _partner0(),
            RouteBuilderV3.singleStepLinear(0x01, 100, 8, address(tokenB), RouteBuilderV3.packInfinityCL5B(1_000_000, 10))
        );

        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterV3.InvalidParameters.selector);
        exec0.execute(
            _req(address(tokenA), address(tokenB), 100, 1, 1),
            _partner0(),
            RouteBuilderV3.singleStepLinear(0x01, 100, 8, address(tokenB), RouteBuilderV3.packInfinityCL5B(500, 0))
        );

        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterV3.InvalidPriceLimit.selector);
        exec0.execute(
            _req(address(tokenA), address(tokenB), 100, 1, 1),
            _partner0(),
            RouteBuilderV3.singleStepLinear(0x01, 100, 8, address(tokenB), RouteBuilderV3.packInfinityCL25B(500, 10, 1))
        );

        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterV3.InvalidPayload.selector);
        exec0.execute(
            _req(address(tokenA), address(tokenB), 100, 1, 1),
            _partner0(),
            RouteBuilderV3.singleStepLinear(0x01, 100, 8, address(tokenB), hex"00010203")
        );

        // 2. Lunya 1B payload
        MockLunyaFactory lunyaFactory = new MockLunyaFactory();
        MockDirectCLPool cl = new MockDirectCLPool(address(tokenA), address(tokenB), LUNYA_CALLBACK);
        lunyaFactory.setPool(address(tokenA), address(tokenB), 0, address(cl));
        tokenA.mint(address(cl), 100_000);
        tokenB.mint(address(cl), 100_000);

        AchLunyaPoolAdapterV3 lunya = new AchLunyaPoolAdapterV3(address(exec0), address(lunyaFactory), LUNYA_CALLBACK);
        vm.prank(safe);
        exec0.scheduleAdapter(5, address(lunya));
        vm.warp(block.timestamp + 2 days + 1);
        vm.prank(safe);
        exec0.activateAdapter(5);

        bytes memory p1 = RouteBuilderV3.packLunya1B(0);
        assertEq(p1.length, 1);
        vm.prank(user);
        assertEq(
            exec0.execute(
                _req(address(tokenA), address(tokenB), 400, 1, 1),
                _partner0(),
                RouteBuilderV3.singleStepLinear(0x01, 400, 5, address(tokenB), p1)
            ),
            800
        );

        vm.prank(user);
        vm.expectRevert(AchLunyaPoolAdapterV3.PoolNotFound.selector);
        exec0.execute(
            _req(address(tokenA), address(tokenB), 100, 1, 1),
            _partner0(),
            RouteBuilderV3.singleStepLinear(0x01, 100, 5, address(tokenB), RouteBuilderV3.packLunya1B(3))
        );
    }

    /* ── ARC-12: Malformed Route Fails BEFORE Pulling Tokens ── */

    function test_ARC12_MalformedRouteRevertsBeforeTransferFrom() public {
        MockPullTrackingERC20 pullTrack = new MockPullTrackingERC20();
        pullTrack.mint(user, 100_000);
        vm.prank(user);
        pullTrack.approve(address(ex), type(uint256).max);

        bytes memory d0 = abi.encode(uint256(10000), uint8(0), bytes(""));

        // 1. Legacy version == 2 with FLAG_SINGLE_PULL (0x01)
        bytes memory badVer2 = abi.encodePacked(
            uint8(2), uint8(0x01), uint8(1), uint128(1000), uint8(1), uint16(1), address(tokenB), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(address(pullTrack), address(tokenB), 1000, 1, 1), _partner0(), badVer2);

        // 2. Invalid version == 99 with FLAG_SINGLE_PULL
        bytes memory badVer99 = abi.encodePacked(
            uint8(99), uint8(0x01), uint8(1), uint128(1000), uint8(1), uint16(1), address(tokenB), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(address(pullTrack), address(tokenB), 1000, 1, 1), _partner0(), badVer99);

        // 3. Invalid flags == 0x02
        bytes memory badFlags = abi.encodePacked(
            uint8(3), uint8(0x02), uint8(1), uint128(1000), uint8(1), uint16(1), address(tokenB), uint16(d0.length), d0
        );
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(address(pullTrack), address(tokenB), 1000, 1, 1), _partner0(), badFlags);

        // 4. Truncated DAG header (length == 3 < 4) with FLAG_SINGLE_PULL
        bytes memory shortDag = abi.encodePacked(uint8(4), uint8(0x01), uint8(2));
        vm.prank(user);
        vm.expectRevert(AchRouteExecutorV3.InvalidRoute.selector);
        ex.execute(_req(address(pullTrack), address(tokenB), 1000, 1, 1), _partner0(), shortDag);

        assertEq(pullTrack.transferFromCalls(), 0, "ARC-12: transferFrom must never run on invalid route header");
    }

    /* ── ARC-07 & ARC-08: Cold-Tx 1-Leg Gas Benchmark Proving V3 Beats V2 ── */

    function test_GasBenchmark_1LegColdAndZeroFee_V3BeatsV2() public {
        bytes memory r1V2Zero = RouteBuilderV3.singleStepV2Linear(
            10000, 3, address(tokenB), abi.encode(address(benchFactoryV2Zero), int24(500))
        );
        bytes memory r1V3Zero = RouteBuilderV3.singleStepLinear(
            0x01, 10000, 3, address(tokenB), RouteBuilderV3.packV3Pool(address(benchFactoryV3Zero), 500)
        );
        bytes memory r1V2Fee = RouteBuilderV3.singleStepV2Linear(
            10000, 3, address(tokenB), abi.encode(address(benchFactoryV2Fee), int24(500))
        );
        bytes memory r1V3Fee = RouteBuilderV3.singleStepLinear(
            0x01, 10000, 3, address(tokenB), RouteBuilderV3.packV3Pool(address(benchFactoryV3Fee), 500)
        );

        AchRouteExecutorV2.SwapRequest memory reqV2 =
            AchRouteExecutorV2.SwapRequest(address(tokenA), address(tokenB), user, 10000, 1, block.timestamp + 10, 1);
        AchRouteExecutorV2.PartnerFeeConfig memory pV2 = AchRouteExecutorV2.PartnerFeeConfig(address(0), 0);
        AchRouteExecutorV3.SwapRequest memory reqV3 = _req(address(tokenA), address(tokenB), 10000, 1, 1);
        AchRouteExecutorV3.PartnerFeeConfig memory pV3 = _partner0();

        // 1. Live Arc 0 bps protocol fee (symmetric cold executor + adapter + factory + pool)
        vm.prank(user);
        uint256 g0 = gasleft();
        coldV2Zero.execute(reqV2, pV2, r1V2Zero);
        uint256 gas1V2Zero = g0 - gasleft();

        vm.prank(user);
        uint256 g1 = gasleft();
        coldV3Zero.execute(reqV3, pV3, r1V3Zero);
        uint256 gas1V3Zero = g1 - gasleft();

        // 2. 25 bps protocol fee (symmetric cold executor + adapter + factory + pool)
        vm.prank(user);
        uint256 g2 = gasleft();
        coldV2Fee.execute(reqV2, pV2, r1V2Fee);
        uint256 gas1V2Fee = g2 - gasleft();

        vm.prank(user);
        uint256 g3 = gasleft();
        coldV3Fee.execute(reqV3, pV3, r1V3Fee);
        uint256 gas1V3Fee = g3 - gasleft();

        emit log_named_uint("Cold 1-leg 0bps V2 gas", gas1V2Zero);
        emit log_named_uint("Cold 1-leg 0bps V3 gas", gas1V3Zero);
        emit log_named_uint("Cold 1-leg 25bps V2 gas", gas1V2Fee);
        emit log_named_uint("Cold 1-leg 25bps V3 gas", gas1V3Fee);

        assertLt(gas1V3Zero, gas1V2Zero, "V3 0bps 1-leg must beat V2");
        assertLt(gas1V3Fee, gas1V2Fee, "V3 25bps cold 1-leg must beat V2");
    }

    function test_DeployArcV3ScriptWiresAll6AdaptersAndExcludesActfun() public {
        DeployArcV3Harness deployer = new DeployArcV3Harness();
        vm.chainId(5042);
        address arcSafe = makeAddr("arcSafe");
        vm.etch(arcSafe, hex"00");
        deployer.etchDependencies();
        deployer.preflight(arcSafe, operator);

        DeployArcV3.Deployment memory d = deployer.deployDryRun(arcSafe, operator);

        assertEq(d.routeExecutor.owner(), arcSafe);
        assertEq(d.routeExecutor.operator(), operator);
        assertFalse(d.routeExecutor.paused());
        assertTrue(d.routeExecutor.initialized());
        assertEq(d.sponsoredExecutor.owner(), arcSafe);
        assertEq(d.sponsoredExecutor.operator(), operator);
        assertTrue(d.sponsoredExecutor.initialized());
        assertFalse(d.sponsoredExecutor.paused());
        assertEq(d.v4Adapter.owner(), arcSafe);
        assertEq(d.v4Adapter.operator(), operator);

        uint16[6] memory ids = [uint16(2), 3, 4, 5, 6, 8];
        for (uint256 i; i < ids.length; ++i) {
            (address impl, bool active) = d.routeExecutor.adapters(ids[i]);
            assertTrue(impl != address(0) && active);
        }
        (address impl7,) = d.routeExecutor.adapters(7);
        assertEq(impl7, address(0));

        assertEq(d.v2Adapter.factories().length, 4);
        (, uint32 actfunDenom) = d.v2Adapter.feeConfig(0x96E4955fDE3f1aDDDC2C8202b23A319bb9CF5034);
        assertEq(actfunDenom, 0, "ACTFUN must not be registered in Arc V3 Adapter 2");
        assertEq(d.v3Adapter.factories().length, 13);

        // Verify sponsored allowlists wired completely with zero Safe tx
        assertTrue(d.sponsoredExecutor.isInputToken(deployer.USDC_NATIVE()));
        assertTrue(d.sponsoredExecutor.isInputToken(deployer.EURC()));
        assertTrue(d.sponsoredExecutor.isInputToken(deployer.CIRBTC()));
        assertTrue(d.sponsoredExecutor.isExecutionTarget(address(d.routeExecutor)));
        assertTrue(d.sponsoredExecutor.isExecutionTarget(deployer.KYBER_ROUTER()));
        assertTrue(d.sponsoredExecutor.isExecutionTarget(deployer.LIFI_DIAMOND()));
        assertTrue(d.sponsoredExecutor.isApprovalTarget(address(d.routeExecutor)));
        assertTrue(d.sponsoredExecutor.isApprovalTarget(deployer.KYBER_ROUTER()));
        assertTrue(d.sponsoredExecutor.isApprovalTarget(deployer.LIFI_DIAMOND()));
        assertTrue(d.sponsoredExecutor.isRelayer(deployer.RELAYER_1()));
        assertTrue(d.sponsoredExecutor.isRelayer(deployer.RELAYER_2()));

        // Both bootstraps are permanently sealed: Operator cannot addInitialAdapter, unpause, or add* on sponsoredExecutor
        vm.prank(operator);
        d.routeExecutor.pause();
        vm.prank(operator);
        vm.expectRevert(AchRouteExecutorV3.Unauthorized.selector);
        d.routeExecutor.activate();

        vm.prank(operator);
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        d.sponsoredExecutor.addRelayer(makeAddr("rogueRelayer"));

        // Safe retains full unpause & additive powers
        vm.prank(arcSafe);
        d.routeExecutor.activate();
        assertFalse(d.routeExecutor.paused());

        vm.prank(arcSafe);
        d.sponsoredExecutor.addRelayer(makeAddr("newRelayer"));
        assertTrue(d.sponsoredExecutor.isRelayer(makeAddr("newRelayer")));
    }
}

contract DeployArcV3Harness is DeployArcV3 {
    function etchDependencies() external {
        vm.etch(PERMIT2, hex"00");
        vm.etch(EURC, hex"00");
        vm.etch(CIRBTC, hex"00");
        vm.etch(KYBER_ROUTER, hex"00");
        vm.etch(LIFI_DIAMOND, hex"00");
        vm.etch(UNISWAP_V4_POOL_MANAGER, hex"00");
        vm.etch(INFINITY_VAULT, hex"00");
        vm.etch(INFINITY_CL_POOL_MANAGER, type(MockFixedVaultMgr).runtimeCode);
        vm.etch(LUNYA_FACTORY, hex"00");
        vm.etch(VIRTUALS_BONDING, hex"00");
        vm.etch(VIRTUALS_F_ROUTER, hex"00");
        vm.etch(VIRTUALS_F_FACTORY, hex"00");
        vm.etch(VIRTUALS_ASSET, hex"00");

        (address[] memory v2fs,,) = _v2Config();
        for (uint256 i; i < v2fs.length; ++i) vm.etch(v2fs[i], hex"00");
        (address[] memory v3fs,,) = _v3Config();
        for (uint256 i; i < v3fs.length; ++i) vm.etch(v3fs[i], hex"00");
    }

    function deployDryRun(address arcSafe, address arcOperator) external returns (Deployment memory d) {
        vm.startPrank(arcOperator);
        d = _deploy(arcSafe, arcOperator, _defaultRelayers());
        vm.stopPrank();
    }
}

contract MockFixedVaultMgr {
    function vault() external pure returns (address) {
        return 0x238a358808379702088667322f80aC48bAd5e6c4;
    }
}
