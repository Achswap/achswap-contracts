// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {DeployBase} from "../script/DeployBase.s.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {RouteAdapterBase} from "../src/adapters/RouteAdapterBase.sol";
import {AchV2PairAdapterBase} from "../src/adapters/AchV2PairAdapterBase.sol";
import {AchV3PoolAdapterBase} from "../src/adapters/AchV3PoolAdapterBase.sol";
import {AchV4HookAdapterBase} from "../src/adapters/AchV4HookAdapterBase.sol";
import {AchVirtualsBondingAdapterBase} from "../src/adapters/AchVirtualsBondingAdapterBase.sol";
import {AchInfinityCLAdapterBase} from "../src/adapters/AchInfinityCLAdapterBase.sol";
import {AchSolidlyV2AdapterBase} from "../src/adapters/AchSolidlyV2AdapterBase.sol";
import {AchAlgebraAdapterBase} from "../src/adapters/AchAlgebraAdapterBase.sol";
import {AchCurveAdapterBase} from "../src/adapters/AchCurveAdapterBase.sol";
import {AchERC4626AdapterBase} from "../src/adapters/AchERC4626AdapterBase.sol";
import {Currency, PoolKey} from "../src/interfaces/ISharedBase.sol";
import {InfinityCLPoolKey} from "../src/interfaces/IInfinityCLBase.sol";
import {MockERC20, MockWETH9, MockPermit2Witness, MockEthRejectingContract} from "./mocks/BaseTestMocks.sol";
import {
    MockV2Factory,
    MockV2Pair,
    MockV3Pool,
    MockV3FeeFactory,
    MockV3SpacingFactory,
    MockV4Hook,
    MockV4PoolManager,
    MockInfinityVault,
    MockInfinityCLManager,
    MockSolidlyFactory,
    MockSolidly2ArgFactory,
    MockSolidlyPool,
    MockAlgebraFactory,
    MockAlgebraPool
} from "./mocks/DexMocks.sol";

contract MockStaticAddressView {
    address internal immutable a;
    address internal immutable b;
    address internal immutable c;

    constructor(address a_, address b_, address c_) {
        a = a_;
        b = b_;
        c = c_;
    }

    function vault() external view returns (address) {
        return a;
    }

    function asset() external view returns (address) {
        return a;
    }

    function usdc() external view returns (address) {
        return a;
    }

    function usds() external view returns (address) {
        return b;
    }

    function susds() external view returns (address) {
        return c;
    }
}

contract DeployBaseHarness is DeployBase {
    function v2Config() external pure returns (address[] memory, uint32[] memory, uint32[] memory) {
        return _v2Config();
    }

    function v3Config() external pure returns (address[] memory, uint8[] memory, bytes4[] memory) {
        return _v3Config();
    }

    function solidlyConfig() external pure returns (address[] memory, uint8[] memory) {
        return _solidlyConfig();
    }

    function algebraConfig() external pure returns (address[] memory, bytes4[] memory) {
        return _algebraConfig();
    }

    function virtualsConfig() external pure returns (AchVirtualsBondingAdapterBase.BondingSpec[] memory) {
        return _virtualsConfig();
    }

    function curveConfig() external pure returns (AchCurveAdapterBase.FactorySpec[] memory) {
        return _curveConfig();
    }

    function dodoConfig() external pure returns (address[] memory) {
        return _dodoConfig();
    }

    function balancerV3Config() external pure returns (address[] memory) {
        return _balancerV3Config();
    }

    function erc4626Config() external pure returns (AchERC4626AdapterBase.VaultSpec[] memory) {
        return _erc4626Config();
    }

    function liquidityBookConfig() external pure returns (address[] memory, uint8[] memory) {
        return _liquidityBookConfig();
    }
}

contract BaseAdaptersTest is Test {
    address internal safe = address(0x5AFE);
    address internal op = address(0x0F01);
    address internal newOp = address(0x0F02);
    address internal user = address(0x1111);
    address internal stranger = address(0xBAD);

    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event HookDenied(address indexed hook, bool denied);

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    AchRouteExecutorBase internal executor;

    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    MockERC20 internal tok0;
    MockERC20 internal tok1;

    // Adapters
    AchV2PairAdapterBase internal v2Adapter;
    AchV3PoolAdapterBase internal v3Adapter;
    AchV4HookAdapterBase internal v4Adapter;
    AchInfinityCLAdapterBase internal infAdapter;
    AchSolidlyV2AdapterBase internal solidlyAdapter;
    AchAlgebraAdapterBase internal algebraAdapter;

    // Factories & Singletons
    MockV2Factory internal v2Factory997;
    MockV2Factory internal v2Factory9975;
    MockV2Factory internal v2Factory9984;

    MockV3FeeFactory internal v3UniFactory;
    MockV3FeeFactory internal v3PancakeFactory;
    MockV3SpacingFactory internal v3SlipstreamFactory;

    MockV4PoolManager internal v4Manager;
    MockV4Hook internal v4Hook;

    MockInfinityVault internal infVault;
    MockInfinityCLManager internal infManager;

    MockSolidlyFactory internal solidlyFactory;
    MockSolidly2ArgFactory internal solidly2ArgVolFactory;
    MockSolidly2ArgFactory internal solidly2ArgStableFactory;
    MockAlgebraFactory internal algebraFactory;

    bytes4 internal constant UNI_V3_CB = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant PANCAKE_V3_CB = bytes4(keccak256("pancakeV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant ALGEBRA_CB = bytes4(keccak256("algebraSwapCallback(int256,int256,bytes)"));

    function setUp() public {
        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        executor = new AchRouteExecutorBase(safe, op, safe, 0, address(weth), address(permit2));

        tokenA = new MockERC20("Token A", "TOKA", 18);
        tokenB = new MockERC20("Token B", "TOKB", 18);
        if (address(tokenA) < address(tokenB)) {
            tok0 = tokenA;
            tok1 = tokenB;
        } else {
            tok0 = tokenB;
            tok1 = tokenA;
        }

        // 1. Adapter 2: V2
        v2Factory997 = new MockV2Factory();
        v2Factory9975 = new MockV2Factory();
        v2Factory9984 = new MockV2Factory();
        address[] memory v2F = new address[](3);
        v2F[0] = address(v2Factory997);
        v2F[1] = address(v2Factory9975);
        v2F[2] = address(v2Factory9984);
        uint32[] memory v2M = new uint32[](3);
        v2M[0] = 997;
        v2M[1] = 9975;
        v2M[2] = 9984;
        uint32[] memory v2D = new uint32[](3);
        v2D[0] = 1000;
        v2D[1] = 10000;
        v2D[2] = 10000;
        v2Adapter = new AchV2PairAdapterBase(address(executor), v2F, v2M, v2D);

        // 2. Adapter 3: V3 + Slipstream + Pancake
        v3UniFactory = new MockV3FeeFactory();
        v3PancakeFactory = new MockV3FeeFactory();
        v3SlipstreamFactory = new MockV3SpacingFactory();
        address[] memory v3F = new address[](3);
        v3F[0] = address(v3UniFactory);
        v3F[1] = address(v3PancakeFactory);
        v3F[2] = address(v3SlipstreamFactory);
        uint8[] memory v3Modes = new uint8[](3);
        v3Modes[0] = 1; // KEY_FEE
        v3Modes[1] = 1;
        v3Modes[2] = 2; // KEY_TICK_SPACING
        bytes4[] memory v3Cbs = new bytes4[](3);
        v3Cbs[0] = UNI_V3_CB;
        v3Cbs[1] = PANCAKE_V3_CB;
        v3Cbs[2] = UNI_V3_CB;
        v3Adapter = new AchV3PoolAdapterBase(address(executor), v3F, v3Modes, v3Cbs);

        // 3. Adapter 4: Uniswap V4
        v4Manager = new MockV4PoolManager();
        v4Hook = new MockV4Hook();
        v4Adapter = new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), safe, op);

        // 4. Adapter 8: Infinity CL
        infVault = new MockInfinityVault();
        infManager = new MockInfinityCLManager(address(infVault));
        infVault.setManager(address(infManager));
        infAdapter = new AchInfinityCLAdapterBase(
            address(executor), address(infVault), address(infManager), address(weth), safe, op
        );

        // 5. Adapter 9: Solidly V2 (3-arg Aerodrome + 2-arg Aero Basic Volatile + 2-arg Aero Basic Stable)
        solidlyFactory = new MockSolidlyFactory();
        solidly2ArgVolFactory = new MockSolidly2ArgFactory();
        solidly2ArgStableFactory = new MockSolidly2ArgFactory();
        address[] memory solF = new address[](3);
        solF[0] = address(solidlyFactory);
        solF[1] = address(solidly2ArgVolFactory);
        solF[2] = address(solidly2ArgStableFactory);
        uint8[] memory solM = new uint8[](3);
        solM[0] = 1; // MODE_3ARG_STABLE_FLAG
        solM[1] = 2; // MODE_2ARG_VOLATILE
        solM[2] = 3; // MODE_2ARG_STABLE
        solidlyAdapter = new AchSolidlyV2AdapterBase(address(executor), solF, solM);

        // 6. Adapter 10: Algebra Integral
        algebraFactory = new MockAlgebraFactory();
        address[] memory algF = new address[](1);
        algF[0] = address(algebraFactory);
        bytes4[] memory algCbs = new bytes4[](1);
        algCbs[0] = ALGEBRA_CB;
        algebraAdapter = new AchAlgebraAdapterBase(address(executor), algF, algCbs);

        vm.startPrank(safe);
        executor.addInitialAdapter(2, address(v2Adapter));
        executor.addInitialAdapter(3, address(v3Adapter));
        executor.addInitialAdapter(4, address(v4Adapter));
        executor.addInitialAdapter(8, address(infAdapter));
        executor.addInitialAdapter(9, address(solidlyAdapter));
        executor.addInitialAdapter(10, address(algebraAdapter));
        executor.activate();
        vm.stopPrank();

        vm.deal(user, 100 ether);
        tok0.mint(user, 1_000_000e18);
        tok1.mint(user, 1_000_000e18);
        vm.startPrank(user);
        tok0.approve(address(executor), type(uint256).max);
        tok1.approve(address(executor), type(uint256).max);
        vm.stopPrank();
    }

    function _route1(uint16 adapterId, address tokenOut, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodePacked(uint8(3), uint8(0), uint8(1), uint128(10e18), uint8(1), adapterId, tokenOut, uint16(data.length), data);
    }

    function _route1Amt(uint16 adapterId, uint128 amt, address tokenOut, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(3), uint8(0), uint8(1), amt, uint8(1), adapterId, tokenOut, uint16(data.length), data);
    }

    function _req(address tokenIn, address tokenOut, uint256 amt)
        internal
        view
        returns (AchRouteExecutorBase.SwapRequest memory)
    {
        return AchRouteExecutorBase.SwapRequest({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            recipient: user,
            amountIn: amt,
            minNetAmountOut: 1,
            deadline: block.timestamp + 1 hours,
            feeConfigVersion: 1
        });
    }

    function _noPartner() internal pure returns (AchRouteExecutorBase.PartnerFeeConfig memory) {
        return AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0});
    }

    // ── Adapter 2: V2 Pair Tests ────────────────────────────────────────────────────────────

    function test_adapter2_v2AllFeeConfigsBothDirectionsAndErrors() public {
        address p1 = v2Factory997.createPair(address(tok0), address(tok1), 997, 1000);
        address p2 = v2Factory9975.createPair(address(tok0), address(tok1), 9975, 10000);
        address p3 = v2Factory9984.createPair(address(tok0), address(tok1), 9984, 10000);

        address[3] memory pairs = [p1, p2, p3];
        address[3] memory facs = [address(v2Factory997), address(v2Factory9975), address(v2Factory9984)];
        for (uint256 i; i < 3; ++i) {
            tok0.mint(pairs[i], 10_000e18);
            tok1.mint(pairs[i], 10_000e18);
            MockV2Pair(pairs[i]).syncReserves();

            // Compact 20B payload tok0 -> tok1
            vm.prank(user);
            uint256 out0 = executor.execute(
                _req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(2, address(tok1), abi.encodePacked(facs[i]))
            );
            assertGt(out0, 9e18);

            // Legacy 32B payload tok1 -> tok0
            vm.prank(user);
            uint256 out1 = executor.execute(
                _req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(2, address(tok0), abi.encode(facs[i]))
            );
            assertGt(out1, 9e18);
        }

        // Only executor allowed
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        v2Adapter.swap(address(tok0), address(tok1), 10e18, abi.encodePacked(address(v2Factory997)));

        // Unknown factory reverts
        vm.prank(user);
        vm.expectRevert(AchV2PairAdapterBase.UnknownFactory.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(2, address(tok1), abi.encodePacked(address(0x9999)))
        );

        // Bad payload length reverts
        vm.prank(user);
        vm.expectRevert(AchV2PairAdapterBase.InvalidPayload.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(2, address(tok1), hex"1234"));
    }

    // ── Adapter 3: V3 / Slipstream Tests ────────────────────────────────────────────────────

    function test_adapter3_v3SlipstreamAndAdversarialCallbacks() public {
        MockV3Pool uniPool = new MockV3Pool(address(tok0), address(tok1), UNI_V3_CB);
        MockV3Pool panPool = new MockV3Pool(address(tok0), address(tok1), PANCAKE_V3_CB);
        MockV3Pool slipPool = new MockV3Pool(address(tok0), address(tok1), UNI_V3_CB);

        tok0.mint(address(uniPool), 10_000e18);
        tok1.mint(address(uniPool), 10_000e18);
        tok0.mint(address(panPool), 10_000e18);
        tok1.mint(address(panPool), 10_000e18);
        tok0.mint(address(slipPool), 10_000e18);
        tok1.mint(address(slipPool), 10_000e18);

        v3UniFactory.setPool(address(tok0), address(tok1), 3000, address(uniPool));
        v3PancakeFactory.setPool(address(tok0), address(tok1), 2500, address(panPool));
        v3SlipstreamFactory.setPool(address(tok0), address(tok1), 100, address(slipPool));

        // 23-byte packed payloads (20B factory | 3B int24 key)
        bytes memory uniPacked = abi.encodePacked(address(v3UniFactory), uint24(3000));
        bytes memory panPacked = abi.encodePacked(address(v3PancakeFactory), uint24(2500));
        bytes memory slipPacked = abi.encodePacked(address(v3SlipstreamFactory), uint24(uint24(int24(100))));

        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(3, address(tok1), uniPacked)),
            20e18
        );
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(3, address(tok0), panPacked)),
            20e18
        );
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(3, address(tok1), slipPacked)),
            20e18
        );
        // Legacy 64-byte ABI fallback
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(tok0), address(tok1), 10e18),
                _noPartner(),
                _route1(3, address(tok1), abi.encode(address(v3SlipstreamFactory), int24(100)))
            ),
            20e18
        );

        // Stranger spoofing callback outside swap fails
        vm.prank(address(uniPool));
        (bool ok,) = address(v3Adapter).call(abi.encodeWithSelector(UNI_V3_CB, int256(10e18), int256(-20e18), ""));
        assertFalse(ok);

        // Adversarial pool modes: 1=wrong selector, 2=replay, 3=partial fill, 4=sign flip, 5=missing cb, 6=reentry
        for (uint8 m = 1; m <= 6; ++m) {
            uniPool.setMode(m);
            if (m == 6) {
                uniPool.setReentryPayload(abi.encodeWithSelector(v3Adapter.swap.selector, address(tok0), address(tok1), 1e18, uniPacked));
            }
            vm.prank(user);
            vm.expectRevert();
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(3, address(tok1), uniPacked));
        }
    }

    // ── Adapter 4: Uniswap V4 (Native ETH + ERC-20 + Hooks) ─────────────────────────────────

    function test_adapter4_v4NativeEthAndErc20AndHookGuards() public {
        // Fund V4 PoolManager with tokens + ETH
        tok0.mint(address(v4Manager), 10_000e18);
        tok1.mint(address(v4Manager), 10_000e18);
        vm.deal(address(v4Manager), 100 ether);

        // 1. Native ETH pool: currency0 = address(0), currency1 = tok1
        PoolKey memory ethKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(tok1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });

        // 1a. Native ETH -> tok1 (zeroForOne = true)
        bytes memory dataEthIn = abi.encode(ethKey, true, uint160(0), bytes(""));
        uint256 tok1Before = tok1.balanceOf(user);
        vm.prank(user);
        uint256 outTok = executor.execute{value: 1 ether}(
            _req(address(0), address(tok1), 1 ether), _noPartner(), _route1Amt(4, 1 ether, address(tok1), dataEthIn)
        );
        assertEq(outTok, 2 ether);
        assertEq(tok1.balanceOf(user) - tok1Before, 2 ether);

        // 1b. tok1 -> Native ETH (zeroForOne = false)
        bytes memory dataEthOut = abi.encode(ethKey, false, uint160(0), bytes(""));
        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 outEth = executor.execute(
            _req(address(tok1), address(0), 1 ether), _noPartner(), _route1Amt(4, 1 ether, address(weth), dataEthOut)
        );
        assertEq(outEth, 2 ether);
        assertEq(user.balance - ethBefore, 2 ether);

        // 2. ERC20 pool with active hook
        PoolKey memory hookKey = PoolKey({
            currency0: Currency.wrap(address(tok0)),
            currency1: Currency.wrap(address(tok1)),
            fee: 0x800000, // dynamic fee flag
            tickSpacing: 10,
            hooks: address(v4Hook)
        });
        bytes memory hookSwapData = abi.encode(hookKey, true, uint160(0), hex"aabbcc");
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), hookSwapData)),
            20e18
        );
        assertEq(v4Hook.calls(), 1);

        // Deny hook from Safe -> swap reverts immediately
        vm.prank(safe);
        v4Adapter.setHookDenied(address(v4Hook), true);
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.HookIsDenied.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), hookSwapData));

        // Re-allow hook, then test malicious hook reentering unlockCallback
        vm.prank(safe);
        v4Adapter.setHookDenied(address(v4Hook), false);
        v4Hook.setReenter(address(v4Adapter), abi.encodeWithSelector(v4Adapter.unlockCallback.selector, hex"00"));
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.NotPoolManager.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), hookSwapData));
        v4Hook.setReenter(address(0), "");

        // Stray ETH to V4 adapter reverts InvalidNativeSender
        vm.prank(stranger);
        (bool okEth,) = address(v4Adapter).call{value: 1 ether}("");
        assertFalse(okEth);

        // Adversarial PoolManager modes: 1=tampered data, 2=skip cb, 3=replay cb, 4=partial fill, 5=sign flip, 6=bad settle
        bytes memory ercData = abi.encode(
            PoolKey(Currency.wrap(address(tok0)), Currency.wrap(address(tok1)), 3000, 60, address(0)), true, uint160(0), bytes("")
        );
        for (uint8 m = 1; m <= 6; ++m) {
            v4Manager.setMode(m);
            vm.prank(user);
            vm.expectRevert();
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), ercData));
        }

        // V4 renounceOwnership permanently reverted
        vm.prank(safe);
        vm.expectRevert(AchV4HookAdapterBase.OwnershipRequired.selector);
        v4Adapter.renounceOwnership();
    }

    // ── Adapter 8: PancakeSwap Infinity CL (Native ETH + ERC-20 + Vault Guards) ─────────────

    function test_adapter8_infinityCLNativeEthAndErc20AndGuards() public {
        tok0.mint(address(infVault), 10_000e18);
        tok1.mint(address(infVault), 10_000e18);
        vm.deal(address(infVault), 100 ether);

        bytes32 params = bytes32(uint256(60) << 16); // tickSpacing = 60, low 16 hook bits = 0

        // 1. Native ETH pool (currency0 == address(0))
        InfinityCLPoolKey memory ethKey = InfinityCLPoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(tok1)),
            hooks: address(0),
            poolManager: address(infManager),
            fee: 500,
            parameters: params
        });
        bytes memory infEthData = abi.encode(ethKey, uint160(0)); // 224 bytes

        // ETH -> tok1
        uint256 tok1Before = tok1.balanceOf(user);
        vm.prank(user);
        uint256 outTok = executor.execute{value: 1 ether}(
            _req(address(0), address(tok1), 1 ether), _noPartner(), _route1Amt(8, 1 ether, address(tok1), infEthData)
        );
        assertEq(outTok, 2 ether);
        assertEq(tok1.balanceOf(user) - tok1Before, 2 ether);

        // tok1 -> ETH
        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 outEth = executor.execute(
            _req(address(tok1), address(0), 1 ether), _noPartner(), _route1Amt(8, 1 ether, address(weth), infEthData)
        );
        assertEq(outEth, 2 ether);
        assertEq(user.balance - ethBefore, 2 ether);

        // 2. ERC-20 pool & parameter/fee rejection (V2 supports hooked pools; unsupported fee >= 1_000_000 without DYNAMIC_FEE_FLAG still reverts)
        InfinityCLPoolKey memory badFeeKey = InfinityCLPoolKey({
            currency0: Currency.wrap(address(tok0)),
            currency1: Currency.wrap(address(tok1)),
            hooks: address(0x1234),
            poolManager: address(infManager),
            fee: 1_000_000,
            parameters: params
        });
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.HookOrFeeUnsupported.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(8, address(tok1), abi.encode(badFeeKey, uint160(0)))
        );

        InfinityCLPoolKey memory badParamKey = InfinityCLPoolKey({
            currency0: Currency.wrap(address(tok0)),
            currency1: Currency.wrap(address(tok1)),
            hooks: address(0),
            poolManager: address(infManager),
            fee: 500,
            parameters: bytes32((uint256(60) << 16) | 1) // nonzero hook registration bit
        });
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidParameters.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(8, address(tok1), abi.encode(badParamKey, uint160(0)))
        );

        // Stray ETH to Infinity adapter reverts InvalidNativeSender
        vm.prank(stranger);
        (bool okEth,) = address(infAdapter).call{value: 1 ether}("");
        assertFalse(okEth);

        // Adversarial Vault & Manager modes
        InfinityCLPoolKey memory ercKey = InfinityCLPoolKey({
            currency0: Currency.wrap(address(tok0)),
            currency1: Currency.wrap(address(tok1)),
            hooks: address(0),
            poolManager: address(infManager),
            fee: 500,
            parameters: params
        });
        bytes memory ercData = abi.encode(ercKey, uint160(0));

        // Stranger calling lockAcquired outside lock fails
        vm.prank(stranger);
        vm.expectRevert(AchInfinityCLAdapterBase.NotVault.selector);
        infAdapter.lockAcquired(ercData);

        uint8[6] memory vmModes = [1, 2, 3, 5, 6, 7];
        for (uint256 i; i < vmModes.length; ++i) {
            infVault.setMode(vmModes[i]);
            vm.prank(user);
            vm.expectRevert();
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), ercData));
        }
        infVault.setMode(0);

        for (uint8 mmMode = 1; mmMode <= 5; ++mmMode) {
            infManager.setMode(mmMode);
            vm.prank(user);
            vm.expectRevert();
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), ercData));
        }
    }

    // ── Adapter 9: Solidly V2 (Aerodrome Volatile & Stable) ─────────────────────────────────

    function test_adapter9_solidlyV2VolatileAndStableAndReversedToken0() public {
        address volatilePool = solidlyFactory.createPool(address(tok0), address(tok1), false, 30, false);
        address stablePool = solidlyFactory.createPool(address(tok0), address(tok1), true, 5, true); // reversed token0!

        tok0.mint(volatilePool, 100_000e18);
        tok1.mint(volatilePool, 100_000e18);
        MockSolidlyPool(volatilePool).syncReserves();

        tok0.mint(stablePool, 100_000e18);
        tok1.mint(stablePool, 100_000e18);
        MockSolidlyPool(stablePool).syncReserves();

        // Compact 21B payloads: 20B factory | 1B stable
        bytes memory volPacked = abi.encodePacked(address(solidlyFactory), uint8(0));
        bytes memory stablePacked = abi.encodePacked(address(solidlyFactory), uint8(1));
        bytes memory stableLegacy = abi.encode(address(solidlyFactory), true);

        // Volatile both directions
        vm.prank(user);
        uint256 outV0 =
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), volPacked));
        assertGt(outV0, 9.9e18);

        vm.prank(user);
        uint256 outV1 =
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(9, address(tok0), volPacked));
        assertGt(outV1, 9.9e18);

        // Stable (with reversed token0!) both directions + legacy 64B payload
        vm.prank(user);
        uint256 outS0 =
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), stablePacked));
        assertGt(outS0, 9.99e18);

        vm.prank(user);
        uint256 outS1 =
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(9, address(tok0), stableLegacy));
        assertGt(outS1, 9.99e18);

        // Invalid stableFlag (0x02) rejected
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encodePacked(address(solidlyFactory), uint8(2)))
        );

        // Unknown factory rejected
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.UnknownFactory.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encodePacked(address(0x9999), uint8(0)))
        );
    }

    // ── Adapter 10: Algebra Integral ────────────────────────────────────────────────────────

    function test_adapter10_algebraIntegralAndAdversarialCallbacks() public {
        MockAlgebraPool algPool = new MockAlgebraPool(address(tok0), address(tok1), ALGEBRA_CB);
        tok0.mint(address(algPool), 10_000e18);
        tok1.mint(address(algPool), 10_000e18);
        algebraFactory.setPool(address(tok0), address(tok1), address(algPool));

        bytes memory packed = abi.encodePacked(address(algebraFactory)); // 20B
        bytes memory legacy = abi.encode(address(algebraFactory)); // 32B

        // Both directions (20B compact + 32B legacy)
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(10, address(tok1), packed)),
            20e18
        );
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(10, address(tok0), legacy)),
            20e18
        );

        // Stranger spoofing algebraSwapCallback outside swap fails
        vm.prank(address(algPool));
        (bool ok,) = address(algebraAdapter).call(abi.encodeWithSelector(ALGEBRA_CB, int256(10e18), int256(-20e18), ""));
        assertFalse(ok);

        // Adversarial Algebra modes: 1=wrong selector, 2=replay, 3=partial fill, 4=sign flip, 5=missing cb
        for (uint8 m = 1; m <= 5; ++m) {
            algPool.setMode(m);
            vm.prank(user);
            vm.expectRevert();
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(10, address(tok1), packed));
        }
    }

    // ── Audit Remediation Regression Tests (BASE-01,02,03,07,08,09,10,12,14) ─────────────────

    function test_BASE01_BASE02_deployBaseConfigAndOmniFee() public {
        DeployBaseHarness deploy = new DeployBaseHarness();
        assertEq(deploy.AERO_BASIC_STABLE_FACTORY(), 0x78589E876edcEbdce72ee3436ab3c9AD3a7cEF2D);

        (address[] memory v2F, uint32[] memory v2M, uint32[] memory v2D) = deploy.v2Config();
        assertEq(v2F.length, 18);
        assertEq(v2F[8], deploy.OMNI_V2_FACTORY());
        assertEq(v2M[8], 9975);
        assertEq(v2D[8], 10000);
        assertEq(v2F[11], deploy.X7_XCHANGE_FACTORY());
        assertEq(v2M[11], 998);
        assertEq(v2D[11], 1000);
        assertEq(v2F[12], deploy.ALIENBASE_DEGEN_FACTORY());
        assertEq(v2M[12], 9900);
        assertEq(v2D[12], 10000);

        (address[] memory v3F, uint8[] memory v3K, bytes4[] memory v3Cb) = deploy.v3Config();
        assertEq(v3F.length, 21);
        assertEq(v3K[0], 2);
        assertEq(v3K[4], 1);
        assertEq(v3F[11], deploy.SOLIDLY_V3_FACTORY());
        assertEq(v3K[11], 2);
        assertEq(v3F[18], deploy.OMNI_V3_FACTORY());
        assertEq(v3Cb[18], deploy.OMNI_V3_CALLBACK());

        (address[] memory solF, uint8[] memory solM) = deploy.solidlyConfig();
        assertEq(solF.length, 7);
        assertEq(solF[0], deploy.AERODROME_V2_FACTORY());
        assertEq(solM[0], 1);
        assertEq(solF[1], deploy.AERO_BASIC_VOLATILE_FACTORY());
        assertEq(solM[1], 2);
        assertEq(solF[2], deploy.AERO_BASIC_STABLE_FACTORY());
        assertEq(solM[2], 3);
        assertEq(solM[3], 4);
        assertEq(solF[6], deploy.VELOCIMETER_V2_FACTORY());
        assertEq(solM[6], 4);

        (address[] memory algF,) = deploy.algebraConfig();
        assertEq(algF.length, 9);

        (address[] memory lbF, uint8[] memory lbM) = deploy.liquidityBookConfig();
        assertEq(lbF.length, 3);
        assertEq(lbM[0], 1);
        assertEq(lbM[1], 2);
        assertEq(lbM[2], 3);
    }

    function test_BASE01_solidlyAllThreeModesCompactAndRejections() public {
        address vol2Pool = solidly2ArgVolFactory.createPool(address(tok0), address(tok1), false, 30, false);
        address st2Pool = solidly2ArgStableFactory.createPool(address(tok0), address(tok1), true, 5, true);
        tok0.mint(vol2Pool, 100_000e18);
        tok1.mint(vol2Pool, 100_000e18);
        MockSolidlyPool(vol2Pool).syncReserves();
        tok0.mint(st2Pool, 100_000e18);
        tok1.mint(st2Pool, 100_000e18);
        MockSolidlyPool(st2Pool).syncReserves();

        assertEq(solidlyAdapter.factoryMode(address(solidlyFactory)), 1);
        assertEq(solidlyAdapter.factoryMode(address(solidly2ArgVolFactory)), 2);
        assertEq(solidlyAdapter.factoryMode(address(solidly2ArgStableFactory)), 3);

        // poolFor respects modes
        assertEq(solidlyAdapter.poolFor(address(tok0), address(tok1), address(solidly2ArgVolFactory), false), vol2Pool);
        assertEq(solidlyAdapter.poolFor(address(tok0), address(tok1), address(solidly2ArgVolFactory), true), address(0));
        assertEq(solidlyAdapter.poolFor(address(tok0), address(tok1), address(solidly2ArgStableFactory), true), st2Pool);
        assertEq(solidlyAdapter.poolFor(address(tok0), address(tok1), address(solidly2ArgStableFactory), false), address(0));

        // 1. 2-arg volatile: 20B compact, 21B (0), 64B (false) all succeed; stable=true/1 reverts InvalidPayload
        bytes memory vol20 = abi.encodePacked(address(solidly2ArgVolFactory));
        bytes memory vol21 = abi.encodePacked(address(solidly2ArgVolFactory), uint8(0));
        bytes memory vol64 = abi.encode(address(solidly2ArgVolFactory), false);
        vm.prank(user);
        assertGt(executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), vol20)), 9.9e18);
        vm.prank(user);
        assertGt(executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(9, address(tok0), vol21)), 9.9e18);
        vm.prank(user);
        assertGt(executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), vol64)), 9.9e18);

        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encodePacked(address(solidly2ArgVolFactory), uint8(1)))
        );
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encode(address(solidly2ArgVolFactory), true))
        );

        // 2. 2-arg stable: 20B compact, 21B (1), 64B (true) all succeed; stable=false/0 reverts InvalidPayload
        bytes memory st20 = abi.encodePacked(address(solidly2ArgStableFactory));
        bytes memory st21 = abi.encodePacked(address(solidly2ArgStableFactory), uint8(1));
        bytes memory st64 = abi.encode(address(solidly2ArgStableFactory), true);
        vm.prank(user);
        assertGt(executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), st20)), 9.99e18);
        vm.prank(user);
        assertGt(executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(9, address(tok0), st21)), 9.99e18);
        vm.prank(user);
        assertGt(executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), st64)), 9.99e18);

        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encodePacked(address(solidly2ArgStableFactory), uint8(0)))
        );
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encode(address(solidly2ArgStableFactory), false))
        );

        // 3. 3-arg factory rejects 20B payload (requires explicit stable flag)
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encodePacked(address(solidlyFactory)))
        );

        // 4. Constructor validation
        address[] memory f1 = new address[](1);
        f1[0] = address(solidlyFactory);
        uint8[] memory badModes = new uint8[](1);
        badModes[0] = 5;
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidMode.selector);
        new AchSolidlyV2AdapterBase(address(executor), f1, badModes);

        badModes[0] = 0;
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidMode.selector);
        new AchSolidlyV2AdapterBase(address(executor), f1, badModes);

        uint8[] memory badLenModes = new uint8[](2);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidConfigLength.selector);
        new AchSolidlyV2AdapterBase(address(executor), f1, badLenModes);
    }

    function test_BASE03_v2AdapterLargeInputAndReservesNoOverflow() public {
        address largePair = v2Factory997.createPair(address(tok0), address(tok1), 997, 1000);
        uint256 r = uint256(1) << 111;
        tok0.mint(largePair, r);
        tok1.mint(largePair, r);
        MockV2Pair(largePair).syncReserves();

        // 1. amountIn = type(uint128).max with reserveOut = 2^111
        uint128 amt128 = type(uint128).max;
        tok0.mint(user, amt128);
        bytes memory p20 = abi.encodePacked(address(v2Factory997));
        vm.prank(user);
        uint256 out1 = executor.execute(
            _req(address(tok0), address(tok1), amt128), _noPartner(), _route1Amt(2, amt128, address(tok1), p20)
        );
        assertGt(out1, 0);

        // 2. Even larger amountIn = 2^160 via DAG (where naive inWithFee * reserveOut > 2^256 overflows without Math.mulDiv!)
        address largePair2 = v2Factory9984.createPair(address(tok0), address(tok1), 9984, 10000);
        tok0.mint(largePair2, r);
        tok1.mint(largePair2, r);
        MockV2Pair(largePair2).syncReserves();

        uint256 amt160 = uint256(1) << 160;
        tok0.mint(user, amt160);
        bytes memory p20_9984 = abi.encodePacked(address(v2Factory9984));
        bytes memory dagRoute = abi.encodePacked(
            uint8(4), uint8(0), uint8(2), uint8(1),
            uint8(0), uint8(1), uint16(2), uint16(10000), uint16(p20_9984.length), p20_9984
        );
        vm.prank(user);
        uint256 out2 = executor.execute(_req(address(tok0), address(tok1), amt160), _noPartner(), dagRoute);
        assertGt(out2, 0);
    }

    function test_BASE07_v4ConstructorRejectsPrivilegedAddressesAsOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), address(0), op);

        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), address(executor), op);

        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), address(v4Manager), op);

        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), address(weth), op);

        address predictedSelf = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), safe, predictedSelf);

        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), safe, address(executor));

        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), safe, address(v4Manager));

        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), safe, address(weth));

        // Safe-only mode (initialOperator == address(0)) allowed, no OperatorUpdated emitted
        vm.recordLogs();
        AchV4HookAdapterBase safeOnly =
            new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), safe, address(0));
        assertEq(safeOnly.operator(), address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 opSig = keccak256("OperatorUpdated(address,address)");
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != opSig);
        }

        // Non-zero initialOperator emits OperatorUpdated(address(0), op)
        vm.expectEmit(true, true, false, false);
        emit OperatorUpdated(address(0), op);
        AchV4HookAdapterBase withOp =
            new AchV4HookAdapterBase(address(executor), address(v4Manager), address(weth), safe, op);
        assertEq(withOp.operator(), op);
    }

    function test_v4Adapter_operatorDenyOnlyEmergencyDefense() public {
        tok0.mint(address(v4Manager), 10_000e18);
        tok1.mint(address(v4Manager), 10_000e18);
        bytes memory c27Hook = abi.encodePacked(
            uint8(v4Adapter.FLAG_COMPACT() | v4Adapter.FLAG_HAS_HOOKS()), uint24(0x800000), int24(10), address(v4Hook)
        );

        // Baseline swap with hook works
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), c27Hook)),
            20e18
        );

        // Stranger CANNOT deny or allow hooks
        vm.startPrank(stranger);
        vm.expectRevert(AchV4HookAdapterBase.Unauthorized.selector);
        v4Adapter.setHookDenied(address(v4Hook), true);
        vm.expectRevert(AchV4HookAdapterBase.Unauthorized.selector);
        v4Adapter.setHookDenied(address(v4Hook), false);
        vm.stopPrank();

        // Operator CANNOT un-deny hooks (even when currently not denied) or manage operator/ownership
        vm.startPrank(op);
        vm.expectRevert(AchV4HookAdapterBase.Unauthorized.selector);
        v4Adapter.setHookDenied(address(v4Hook), false);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        v4Adapter.setOperator(newOp);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        v4Adapter.transferOwnership(op);

        // Operator CAN instant-block a dangerous hook (denied == true)
        vm.expectEmit(true, false, false, true);
        emit HookDenied(address(v4Hook), true);
        v4Adapter.setHookDenied(address(v4Hook), true);
        vm.stopPrank();
        assertTrue(v4Adapter.deniedHook(address(v4Hook)));

        // Swaps using blocked hook revert immediately
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.HookIsDenied.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), c27Hook));

        // Operator STILL cannot un-deny the hook
        vm.prank(op);
        vm.expectRevert(AchV4HookAdapterBase.Unauthorized.selector);
        v4Adapter.setHookDenied(address(v4Hook), false);

        // Safe (owner) CAN un-deny -> swaps succeed again
        vm.prank(safe);
        v4Adapter.setHookDenied(address(v4Hook), false);
        assertFalse(v4Adapter.deniedHook(address(v4Hook)));
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), c27Hook)),
            20e18
        );

        // setOperator rejects privileged addresses
        vm.startPrank(safe);
        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        v4Adapter.setOperator(address(v4Adapter));
        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        v4Adapter.setOperator(address(executor));
        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        v4Adapter.setOperator(address(v4Manager));
        vm.expectRevert(AchV4HookAdapterBase.InvalidDependency.selector);
        v4Adapter.setOperator(address(weth));

        // Rotate operator op -> newOp: old op loses access immediately
        vm.expectEmit(true, true, false, false);
        emit OperatorUpdated(op, newOp);
        v4Adapter.setOperator(newOp);
        vm.stopPrank();

        vm.prank(op);
        vm.expectRevert(AchV4HookAdapterBase.Unauthorized.selector);
        v4Adapter.setHookDenied(address(v4Hook), true);

        vm.prank(newOp);
        v4Adapter.setHookDenied(address(v4Hook), true);
        assertTrue(v4Adapter.deniedHook(address(v4Hook)));
        vm.prank(newOp);
        vm.expectRevert(AchV4HookAdapterBase.Unauthorized.selector);
        v4Adapter.setHookDenied(address(v4Hook), false);

        // Revoke operator via setOperator(address(0)): newOp loses access immediately; Safe retains control
        vm.prank(safe);
        vm.expectEmit(true, true, false, false);
        emit OperatorUpdated(newOp, address(0));
        v4Adapter.setOperator(address(0));

        vm.prank(newOp);
        vm.expectRevert(AchV4HookAdapterBase.Unauthorized.selector);
        v4Adapter.setHookDenied(address(v4Hook), true);

        vm.startPrank(safe);
        v4Adapter.setHookDenied(address(v4Hook), false);
        v4Adapter.setHookDenied(address(v4Hook), true);
        v4Adapter.setHookDenied(address(v4Hook), false);
        vm.stopPrank();
    }

    function test_BASE09_BASE10_BASE12_v4Compact7BAnd27BAndNegativeTests() public {
        tok0.mint(address(v4Manager), 100_000e18);
        tok1.mint(address(v4Manager), 100_000e18);
        vm.deal(address(v4Manager), 100 ether);

        // 1. Compact 7B hookless ERC-20 <-> ERC-20 (both directions)
        bytes memory c7 = abi.encodePacked(v4Adapter.FLAG_COMPACT(), uint24(3000), int24(60));
        assertEq(c7.length, 7);

        vm.prank(user);
        assertEq(executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), c7)), 20e18);
        assertEq(v4Manager.lastCallbackReturnLen(), 0); // BASE-10: returns ""

        vm.prank(user);
        assertEq(executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(4, address(tok0), c7)), 20e18);

        // 2. Compact 7B hookless native ETH (ETH -> tok1 and tok1 -> ETH)
        bytes memory c7Eth =
            abi.encodePacked(uint8(v4Adapter.FLAG_COMPACT() | v4Adapter.FLAG_NATIVE_ETH()), uint24(500), int24(10));
        assertEq(c7Eth.length, 7);

        uint256 tok1Before = tok1.balanceOf(user);
        vm.prank(user);
        uint256 outTok = executor.execute{value: 1 ether}(
            _req(address(0), address(tok1), 1 ether), _noPartner(), _route1Amt(4, 1 ether, address(tok1), c7Eth)
        );
        assertEq(outTok, 2 ether);
        assertEq(tok1.balanceOf(user) - tok1Before, 2 ether);

        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 outEth = executor.execute(
            _req(address(tok1), address(0), 1 ether), _noPartner(), _route1Amt(4, 1 ether, address(weth), c7Eth)
        );
        assertEq(outEth, 2 ether);
        assertEq(user.balance - ethBefore, 2 ether);

        // 3. Compact 27B hooked (without hookData or limit)
        bytes memory c27Hook = abi.encodePacked(
            uint8(v4Adapter.FLAG_COMPACT() | v4Adapter.FLAG_HAS_HOOKS()), uint24(0x800000), int24(10), address(v4Hook)
        );
        assertEq(c27Hook.length, 27);
        uint256 callsBefore = v4Hook.calls();
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), c27Hook)),
            20e18
        );
        assertEq(v4Hook.calls(), callsBefore + 1);

        // 4. Compact hooked + custom limit + hookData
        uint160 customLimit = 4295128749; // > MIN_SQRT_RATIO
        bytes memory hookExtra = hex"aabbcc";
        bytes memory cFull = abi.encodePacked(
            uint8(
                v4Adapter.FLAG_COMPACT() | v4Adapter.FLAG_HAS_HOOKS() | v4Adapter.FLAG_HAS_LIMIT()
                    | v4Adapter.FLAG_HAS_HOOK_DATA()
            ),
            uint24(3000),
            int24(60),
            address(v4Hook),
            customLimit,
            hookExtra
        );
        assertEq(cFull.length, 50);
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), cFull)),
            20e18
        );
        assertEq(v4Hook.calls(), callsBefore + 2);

        // 5. Compact V4 negative validations
        // Empty payload
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidPayload.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), ""));

        // Unknown flag bit 0x02
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(4, address(tok1), abi.encodePacked(uint8(0x82), uint24(3000), int24(60)))
        );

        // FLAG_HAS_HOOKS with zero hook address
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidHook.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(4, address(tok1), abi.encodePacked(uint8(0x84), uint24(3000), int24(60), address(0)))
        );

        // FLAG_HAS_HOOK_DATA without FLAG_HAS_HOOKS
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidHookData.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(4, address(tok1), abi.encodePacked(uint8(0x90), uint24(3000), int24(60), hex"aa"))
        );

        // FLAG_HAS_HOOK_DATA with empty hookData
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidHookData.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(4, address(tok1), abi.encodePacked(uint8(0x94), uint24(3000), int24(60), address(v4Hook)))
        );

        // FLAG_HAS_LIMIT with limit = 0
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidPriceLimit.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(4, address(tok1), abi.encodePacked(uint8(0x88), uint24(3000), int24(60), uint160(0)))
        );

        // Trailing bytes when !FLAG_HAS_HOOK_DATA
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(4, address(tok1), abi.encodePacked(c7, hex"00"))
        );

        // FLAG_NATIVE_ETH when neither token is WETH
        vm.prank(user);
        vm.expectRevert(AchV4HookAdapterBase.InvalidTokens.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(4, address(tok1), c7Eth));
    }

    function test_BASE08_BASE10_infinityCLCompact6BAnd26BAndNegativeTests() public {
        tok0.mint(address(infVault), 100_000e18);
        tok1.mint(address(infVault), 100_000e18);
        vm.deal(address(infVault), 100 ether);

        // 1. Compact 6B ERC-20 <-> ERC-20
        bytes memory c6 = abi.encodePacked(uint8(0), uint24(500), uint16(60));
        assertEq(c6.length, 6);

        vm.prank(user);
        assertEq(executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), c6)), 20e18);
        assertEq(infVault.lastCallbackReturnLen(), 0); // BASE-10: returns ""

        vm.prank(user);
        assertEq(executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(8, address(tok0), c6)), 20e18);

        // 2. Compact 6B native ETH (ETH -> tok1 and tok1 -> ETH)
        bytes memory c6Eth = abi.encodePacked(infAdapter.FLAG_NATIVE_ETH(), uint24(500), uint16(60));
        assertEq(c6Eth.length, 6);

        uint256 tok1Before = tok1.balanceOf(user);
        vm.prank(user);
        uint256 outTok = executor.execute{value: 1 ether}(
            _req(address(0), address(tok1), 1 ether), _noPartner(), _route1Amt(8, 1 ether, address(tok1), c6Eth)
        );
        assertEq(outTok, 2 ether);
        assertEq(tok1.balanceOf(user) - tok1Before, 2 ether);

        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 outEth = executor.execute(
            _req(address(tok1), address(0), 1 ether), _noPartner(), _route1Amt(8, 1 ether, address(weth), c6Eth)
        );
        assertEq(outEth, 2 ether);
        assertEq(user.balance - ethBefore, 2 ether);

        // 3. Compact 26B with custom limit
        bytes memory c26 = abi.encodePacked(uint8(0), uint24(500), uint16(60), uint160(4295128749));
        assertEq(c26.length, 26);
        vm.prank(user);
        assertEq(executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), c26)), 20e18);

        // 4. Negative tests
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(8, address(tok1), abi.encodePacked(uint8(0x02), uint24(500), uint16(60)))
        );

        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.HookOrFeeUnsupported.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(8, address(tok1), abi.encodePacked(uint8(0), uint24(1_000_000), uint16(60)))
        );

        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidParameters.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(8, address(tok1), abi.encodePacked(uint8(0), uint24(500), uint16(0)))
        );

        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidPriceLimit.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(8, address(tok1), abi.encodePacked(uint8(0), uint24(500), uint16(60), uint160(1)))
        );

        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidTokens.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), c6Eth));
    }

    function test_calldataAndGasBenchmarks_compactV4AndInfinityCLVsLegacy() public {
        tok0.mint(address(v4Manager), 100_000e18);
        tok1.mint(address(v4Manager), 100_000e18);
        tok0.mint(address(infVault), 100_000e18);
        tok1.mint(address(infVault), 100_000e18);

        // V4 Legacy 288B vs Compact 7B
        bytes memory v4Legacy = _route1(
            4,
            address(tok1),
            abi.encode(
                PoolKey(Currency.wrap(address(tok0)), Currency.wrap(address(tok1)), 3000, 60, address(0)),
                true,
                uint160(0),
                bytes("")
            )
        );
        bytes memory v4Compact =
            _route1(4, address(tok1), abi.encodePacked(v4Adapter.FLAG_COMPACT(), uint24(3000), int24(60)));

        uint256 g0 = gasleft();
        vm.prank(user);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), v4Legacy);
        uint256 gasV4Legacy = g0 - gasleft();

        uint256 g1 = gasleft();
        vm.prank(user);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), v4Compact);
        uint256 gasV4Compact = g1 - gasleft();

        // InfinityCL Legacy 224B vs Compact 6B
        bytes memory infLegacy = _route1(
            8,
            address(tok1),
            abi.encode(
                InfinityCLPoolKey(
                    Currency.wrap(address(tok0)),
                    Currency.wrap(address(tok1)),
                    address(0),
                    address(infManager),
                    500,
                    bytes32(uint256(60) << 16)
                ),
                uint160(0)
            )
        );
        bytes memory infCompact = _route1(8, address(tok1), abi.encodePacked(uint8(0), uint24(500), uint16(60)));

        uint256 g2 = gasleft();
        vm.prank(user);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), infLegacy);
        uint256 gasInfLegacy = g2 - gasleft();

        uint256 g3 = gasleft();
        vm.prank(user);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), infCompact);
        uint256 gasInfCompact = g3 - gasleft();

        console2.log("V4 Legacy route bytes:", v4Legacy.length, "gas:", gasV4Legacy);
        console2.log("V4 Compact route bytes:", v4Compact.length, "gas:", gasV4Compact);
        console2.log("InfCL Legacy route bytes:", infLegacy.length, "gas:", gasInfLegacy);
        console2.log("InfCL Compact route bytes:", infCompact.length, "gas:", gasInfCompact);

        assertLt(v4Compact.length, v4Legacy.length);
        assertLt(infCompact.length, infLegacy.length);
        assertLt(gasV4Compact, gasV4Legacy);
        assertLt(gasInfCompact, gasInfLegacy);
    }

    function _etchBaseMockSingletonsAndFactories(DeployBaseHarness deploy) internal {
        vm.etch(deploy.WETH9(), address(new MockWETH9()).code);
        vm.etch(deploy.PERMIT2(), address(new MockPermit2Witness()).code);

        vm.etch(deploy.UNISWAP_V4_POOL_MANAGER(), address(new MockV4PoolManager()).code);
        MockV4PoolManager(payable(deploy.UNISWAP_V4_POOL_MANAGER())).setRateBps(20000);

        vm.etch(deploy.INFINITY_VAULT(), address(new MockInfinityVault()).code);
        MockInfinityCLManager im = new MockInfinityCLManager(deploy.INFINITY_VAULT());
        vm.etch(deploy.INFINITY_CL_POOL_MANAGER(), address(im).code);
        MockInfinityVault(payable(deploy.INFINITY_VAULT())).setManager(deploy.INFINITY_CL_POOL_MANAGER());
        MockInfinityCLManager(deploy.INFINITY_CL_POOL_MANAGER()).setRateBps(20000);

        (address[] memory v2F,,) = deploy.v2Config();
        for (uint256 i; i < v2F.length; ++i) {
            vm.etch(v2F[i], i == 0 ? address(new MockV2Factory()).code : bytes(hex"00"));
        }
        (address[] memory v3F,,) = deploy.v3Config();
        for (uint256 i; i < v3F.length; ++i) {
            vm.etch(v3F[i], i == 4 ? address(new MockV3FeeFactory()).code : bytes(hex"00"));
        }
        (address[] memory solF,) = deploy.solidlyConfig();
        for (uint256 i; i < solF.length; ++i) {
            vm.etch(solF[i], i == 0 ? address(new MockSolidlyFactory()).code : bytes(hex"00"));
        }
        (address[] memory algF,) = deploy.algebraConfig();
        for (uint256 i; i < algF.length; ++i) {
            vm.etch(algF[i], i == 0 ? address(new MockAlgebraFactory()).code : bytes(hex"00"));
        }

        // Wave-1 expanded singletons, factories, and vaults
        vm.etch(
            deploy.INFINITY_BIN_POOL_MANAGER(),
            address(new MockStaticAddressView(deploy.INFINITY_VAULT(), address(0), address(0))).code
        );
        vm.etch(deploy.FLUID_DEX_FACTORY(), bytes(hex"00"));
        vm.etch(deploy.FLUID_LIQUIDITY(), bytes(hex"00"));
        vm.etch(deploy.WOOFI_V2_POOL(), bytes(hex"00"));
        vm.etch(deploy.MAVERICK_V2_FACTORY(), bytes(hex"00"));
        vm.etch(
            deploy.SKY_PSM3(),
            address(new MockStaticAddressView(address(tok0), address(tok1), address(weth))).code
        );
        vm.etch(deploy.BALANCER_V2_VAULT(), bytes(hex"00"));
        vm.etch(deploy.METRIC_FACTORY(), bytes(hex"00"));
        vm.etch(deploy.ELFOMOFI(), bytes(hex"00"));
        vm.etch(deploy.LIQUIDFI(), bytes(hex"00"));
        vm.etch(deploy.SPIRE(), bytes(hex"00"));

        AchVirtualsBondingAdapterBase.BondingSpec[] memory virtS = deploy.virtualsConfig();
        for (uint256 i; i < virtS.length; ++i) {
            vm.etch(virtS[i].bonding, bytes(hex"00"));
            vm.etch(virtS[i].fRouter, bytes(hex"00"));
            vm.etch(virtS[i].fFactory, bytes(hex"00"));
            vm.etch(virtS[i].assetToken, bytes(hex"00"));
        }
        AchCurveAdapterBase.FactorySpec[] memory curveS = deploy.curveConfig();
        for (uint256 i; i < curveS.length; ++i) {
            vm.etch(curveS[i].factory, bytes(hex"00"));
        }
        address[] memory dodoF = deploy.dodoConfig();
        for (uint256 i; i < dodoF.length; ++i) {
            vm.etch(dodoF[i], bytes(hex"00"));
        }
        address[] memory bal3V = deploy.balancerV3Config();
        for (uint256 i; i < bal3V.length; ++i) {
            vm.etch(bal3V[i], bytes(hex"00"));
        }
        AchERC4626AdapterBase.VaultSpec[] memory vaults = deploy.erc4626Config();
        bytes memory vaultMockCode = address(new MockStaticAddressView(address(tok0), address(0), address(0))).code;
        for (uint256 i; i < vaults.length; ++i) {
            vm.etch(vaults[i].vault, vaultMockCode);
        }

        // Wave-2 singletons and factories
        vm.etch(deploy.IZISWAP_FACTORY(), bytes(hex"00"));
        vm.etch(deploy.EULERSWAP_V2_FACTORY(), bytes(hex"00"));
        vm.etch(deploy.MANTA_AMM_V2(), bytes(hex"00"));
        vm.etch(deploy.SYNTROPIA_PROP_POOL(), bytes(hex"00"));
        (address[] memory lbF,) = deploy.liquidityBookConfig();
        for (uint256 i; i < lbF.length; ++i) {
            vm.etch(lbF[i], bytes(hex"00"));
        }
    }

    function test_deployBase_dryRunOperatorWireThenSafeActivateAndLiveSwaps() public {
        DeployBaseHarness deploy = new DeployBaseHarness();
        address baseSafe = address(new MockEthRejectingContract());
        address baseOperator = address(0x0F99);

        // Wrong chainId rejected by preflight
        vm.chainId(1);
        vm.expectRevert("wrong chainId (expected 8453)");
        deploy.preflight(baseSafe, baseOperator);

        vm.chainId(8453);
        _etchBaseMockSingletonsAndFactories(deploy);

        // Invalid Safe / Operator rejected by preflight
        vm.expectRevert("BASE_SAFE must be deployed Safe");
        deploy.preflight(address(0xE0A1), baseOperator);
        vm.expectRevert("BASE_OPERATOR must be nonzero");
        deploy.preflight(baseSafe, address(0));

        vm.setEnv("BASE_SAFE", vm.toString(baseSafe));
        vm.setEnv("BASE_OPERATOR", vm.toString(baseOperator));

        // Operator runs DeployBase.run(): deploys executor + 6 adapters, calls addInitialAdapter(2,3,4,8,9,10),
        // and calls initial activate() -> immediately live & sealed with ZERO Safe approvals needed!
        DeployBase.Deployment memory d = deploy.run();

        assertEq(d.routeExecutor.owner(), baseSafe);
        assertEq(d.routeExecutor.operator(), baseOperator);
        assertEq(d.v4Adapter.owner(), baseSafe);
        assertEq(d.v4Adapter.operator(), baseOperator);
        assertFalse(d.routeExecutor.paused());
        assertTrue(d.routeExecutor.initialized());

        // Bootstrap registration is permanently sealed right after DeployBase.run()
        vm.prank(baseOperator);
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        d.routeExecutor.addInitialAdapter(27, address(d.v2Adapter));

        // Pre-denied V4 hooks active immediately on deploy
        assertTrue(d.v4Adapter.deniedHook(deploy.DENIED_V4_HOOK_BUNNI_A()));
        assertTrue(d.v4Adapter.deniedHook(deploy.DENIED_V4_HOOK_BUNNI_B()));
        assertTrue(d.v4Adapter.deniedHook(deploy.DENIED_V4_HOOK_NGU_TAX()));

        uint16[23] memory ids =
            [uint16(2), 3, 4, 6, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26];
        address[23] memory expectedImpls = [
            address(d.v2Adapter),
            address(d.v3Adapter),
            address(d.v4Adapter),
            address(d.virtualsAdapter),
            address(d.infinityCLAdapter),
            address(d.solidlyV2Adapter),
            address(d.algebraAdapter),
            address(d.curveAdapter),
            address(d.fluidDexT1Adapter),
            address(d.woofiV2Adapter),
            address(d.dodoV2Adapter),
            address(d.maverickV2Adapter),
            address(d.skyPsm3Adapter),
            address(d.balancerV2Adapter),
            address(d.balancerV3Adapter),
            address(d.infinityBinAdapter),
            address(d.erc4626Adapter),
            address(d.metricAdapter),
            address(d.oracleAmmAdapter),
            address(d.iziSwapAdapter),
            address(d.eulerSwapAdapter),
            address(d.liquidityBookAdapter),
            address(d.mantaPropAdapter)
        ];
        for (uint256 i; i < ids.length; ++i) {
            (address impl, bool active) = d.routeExecutor.adapters(ids[i]);
            assertEq(impl, expectedImpls[i]);
            assertTrue(active);
        }

        // Seed pools/liquidity on all 6 Base venues
        address v2Pair = MockV2Factory(deploy.UNISWAP_V2_FACTORY()).createPair(address(tok0), address(tok1), 997, 1000);
        tok0.mint(v2Pair, 100_000e18);
        tok1.mint(v2Pair, 100_000e18);
        MockV2Pair(v2Pair).syncReserves();

        MockV3Pool v3Pool = new MockV3Pool(address(tok0), address(tok1), UNI_V3_CB);
        tok0.mint(address(v3Pool), 100_000e18);
        tok1.mint(address(v3Pool), 100_000e18);
        MockV3FeeFactory(deploy.UNISWAP_V3_FACTORY()).setPool(address(tok0), address(tok1), 3000, address(v3Pool));

        tok0.mint(deploy.UNISWAP_V4_POOL_MANAGER(), 100_000e18);
        tok1.mint(deploy.UNISWAP_V4_POOL_MANAGER(), 100_000e18);
        tok0.mint(deploy.INFINITY_VAULT(), 100_000e18);
        tok1.mint(deploy.INFINITY_VAULT(), 100_000e18);

        address solPool =
            MockSolidlyFactory(deploy.AERODROME_V2_FACTORY()).createPool(address(tok0), address(tok1), false, 30, false);
        tok0.mint(solPool, 100_000e18);
        tok1.mint(solPool, 100_000e18);
        MockSolidlyPool(solPool).syncReserves();

        MockAlgebraPool algPool = new MockAlgebraPool(address(tok0), address(tok1), ALGEBRA_CB);
        tok0.mint(address(algPool), 100_000e18);
        tok1.mint(address(algPool), 100_000e18);
        MockAlgebraFactory(deploy.QUICKSWAP_V4_FACTORY()).setPool(address(tok0), address(tok1), address(algPool));

        vm.prank(user);
        tok0.approve(address(d.routeExecutor), type(uint256).max);

        bytes memory v2Route = _route1(2, address(tok1), abi.encodePacked(deploy.UNISWAP_V2_FACTORY()));
        bytes memory v3Route = _route1(3, address(tok1), abi.encodePacked(deploy.UNISWAP_V3_FACTORY(), uint24(3000)));
        bytes memory v4Route = _route1(4, address(tok1), abi.encodePacked(d.v4Adapter.FLAG_COMPACT(), uint24(3000), int24(60)));
        bytes memory infRoute = _route1(8, address(tok1), abi.encodePacked(uint8(0), uint24(500), uint16(60)));
        bytes memory solRoute = _route1(9, address(tok1), abi.encodePacked(deploy.AERODROME_V2_FACTORY(), uint8(0)));
        bytes memory algRoute = _route1(10, address(tok1), abi.encodePacked(deploy.QUICKSWAP_V4_FACTORY()));

        // Live swaps succeed IMMEDIATELY across all 6 adapters with ZERO Safe tx needed!
        vm.startPrank(user);
        assertGt(d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), v2Route), 9e18);
        assertEq(d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), v3Route), 20e18);
        assertEq(d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), v4Route), 20e18);
        assertEq(d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), infRoute), 20e18);
        assertGt(d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), solRoute), 9.9e18);
        assertEq(d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), algRoute), 20e18);
        vm.stopPrank();

        // Subsequent pause() by Operator halts swaps; ONLY Safe can unpause via activate()!
        vm.prank(baseOperator);
        d.routeExecutor.pause();
        assertTrue(d.routeExecutor.paused());

        vm.prank(user);
        vm.expectRevert(AchRouteExecutorBase.Paused.selector);
        d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), v2Route);

        vm.prank(baseOperator);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        d.routeExecutor.activate();

        vm.prank(baseSafe);
        d.routeExecutor.activate();
        assertFalse(d.routeExecutor.paused());

        vm.prank(user);
        assertGt(d.routeExecutor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), v2Route), 9e18);
    }
}
