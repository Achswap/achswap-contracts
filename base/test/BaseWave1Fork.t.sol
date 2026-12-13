// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DeployBase} from "../script/DeployBase.s.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {IFluidDexFactory} from "../src/adapters/AchFluidDexT1AdapterBase.sol";
import {IMetricFactory} from "../src/adapters/AchMetricAdapterBase.sol";
import {ICurveFactoryBase, ICurvePoolBase} from "../src/adapters/AchCurveAdapterBase.sol";
import {IBinPoolManager} from "../src/interfaces/IInfinityBinBase.sol";

interface ICurveCountableFactory is ICurveFactoryBase {
    function pool_count() external view returns (uint256);
}

interface IFluidCountableFactory is IFluidDexFactory {
    function totalDexes() external view returns (uint256);
}

interface IMetricCountableFactory is IMetricFactory {
    function nextPoolIdx() external view returns (uint256);
}

interface ICurveTokenGetter {
    function tokenA() external view returns (address);
    function tokenB() external view returns (address);
}

contract DeployBaseForkHarness is DeployBase {
    function deployForFork(address baseSafe, address baseOperator) external returns (Deployment memory d) {
        preflight(baseSafe, baseOperator);
        vm.startPrank(baseOperator);
        d = _deploy(baseSafe, baseOperator);
        vm.stopPrank();
    }
}

/// @title BaseWave1ForkTest
/// @notice End-to-end live Base Mainnet (chain 8453) fork suite verifying `DeployBase` bootstrap + real swaps
///         across all 19 adapters (IDs 2, 3, 4, 6, 8, 9, 10, 11..22), multi-hop & DAG splits, and post-seal roles.
contract BaseWave1ForkTest is Test {
    address internal constant BASE_SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant BASE_OPERATOR = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    // Live Base Mainnet tokens
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant USDT = 0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2;
    address internal constant DAI = 0x50c5725949A6F0c72E6C4a641F24049A917DB0Cb;
    address internal constant USDS = 0x820C137fa70C8691f0e44Dc420a5e53c168921Dc;
    address internal constant SUSDS = 0x5875eEE11Cf8398102FdAd704C9E96607675467a;
    address internal constant EURC = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address internal constant TBTC = 0x236aa50979D5f3De3Bd1Eeb40E81137F22ab794b;
    address internal constant WBTC = 0x0555E30da8f98308EdB960aa94C0Db47230d2B9c;
    address internal constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address internal constant WEETH = 0x04C0599Ae5A44757c0af6F9eC3b93da8976c150A;
    address internal constant SUPEROETHB = 0xDBFeFD2e8460a6Ee4955A68582F85708BAEA60A3;
    address internal constant SYRUPUSDC = 0x660975730059246A68521a3e2FBD4740173100f5;
    address internal constant VIRTUAL = 0x0b3e328455c4059EEb9e3f84b5543F74E24e7E1b;
    address internal constant USDA = 0x0000206329b97DB379d5E1Bf586BbDB969C63274;
    address internal constant NVDAC = 0xb20000000000000000000078ee7ce2fE4908108C;
    address internal constant SUSA = 0xB0BC7D9D1BC233069c1c0C86B0dC0AF31D1De989;
    address internal constant SVID = 0x22BAC05Ce5954d64876536B7BBCB98651950ADBD;

    // Live pool / hook references
    address internal constant V4_DYN_HOOK = 0x81f989dcB1677ccEa3A4f822aa871c08bD2400C4;
    address internal constant CURVE_WETH_SUPEROETH = 0x302A94E3C28c290EAF2a4605FC52e11Eb915f378;
    address internal constant CURVE_BTC_TRI = 0xfac15A759d0F887Bc7F5ab874491258CF6EC8acE;
    address internal constant CURVE_TWOCRYPTO_SAMPLE = 0xba0C274085A078D19C46F2D902698A841cBFb289;
    address internal constant CURVE_TRICRYPTO_SAMPLE = 0x6e53131F68a034873b6bFA15502aF094Ef0c5854;
    address internal constant CURVE_WETH_CBETH = 0x11C1fBd4b3De66bC0565779b35171a6CF3E71f59;
    address internal constant CURVE_PLAIN_4POOL = 0xf6C5F01C7F3148891ad0e19DF78743D31E390D1f;
    address internal constant FLUID_WEETH_ETH = 0x3C0441B42195F4aD6aa9a0978E06096ea616CDa7;
    address internal constant FLUID_WSTETH_ETH = 0x667701e51B4D1Ca244F17C78F7aB8744B4C99F9B;
    address internal constant FLUID_SYRUP_USDC = 0xc800b0e15c40a1Ff0539218100c86F4c1BAC8D9C;
    address internal constant MAV_DAI_USDC = 0x5Fb33b095c6e739BE19364Ab408CD8f102262bB6;
    bytes32 internal constant BALV2_WETH_USDC_ECLP =
        0x97a3ece859d9c1c41e225fbd6f10359dae7a73c9000200000000000000000202;
    address internal constant FRONTIER_WETH_USDC = 0xC2476d038d1f222F6b9364aaB362679b415eEC4c;
    address internal constant FRONTIER_LST_4POOL = 0x1bFD9e31B5E9cC758484BB6b0789A270dfe04d9F;
    address internal constant METRIC_CBBTC_USDC = 0xe7a490d18f32a6558Cef81a9e663A69a29CE51B4;
    address internal constant METRIC_WETH_USDC = 0xFF72Ee7c432C2B2F3D2762752362a29e7F5a338E;

    address internal user = address(0xA11CE01);
    DeployBaseForkHarness internal deployer;
    DeployBase.Deployment internal d;
    AchRouteExecutorBase internal exec;

    function setUp() public {
        require(block.chainid == 8453, "must run against Base fork (--fork-url)");
        deployer = new DeployBaseForkHarness();
        d = deployer.deployForFork(BASE_SAFE, BASE_OPERATOR);
        exec = d.routeExecutor;

        vm.deal(user, 50 ether);
    }

    function _execSingle(uint16 adapterId, address tokenIn, address tokenOut, uint256 amountIn, bytes memory payload)
        internal
        returns (uint256 out)
    {
        if (tokenIn != address(0)) {
            deal(tokenIn, user, amountIn);
            vm.prank(user);
            IERC20(tokenIn).approve(address(exec), amountIn);
        }
        address hopOut = tokenOut == address(0) ? WETH : tokenOut;
        bytes memory route = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(amountIn), uint8(1), adapterId, hopOut, uint16(payload.length), payload
        );
        AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            recipient: user,
            amountIn: amountIn,
            minNetAmountOut: 1,
            deadline: block.timestamp + 600,
            feeConfigVersion: 1
        });
        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0});
        uint256 ethVal = tokenIn == address(0) ? amountIn : 0;
        vm.prank(user);
        out = exec.execute{value: ethVal}(req, partner, route);
        assertGt(out, 0, "zero swap output");
    }

    function _findCurveIndex(address factory, address targetPool) internal view returns (uint24) {
        uint256 count = ICurveCountableFactory(factory).pool_count();
        for (uint256 idx; idx < count; ++idx) {
            if (ICurveFactoryBase(factory).pool_list(idx) == targetPool) {
                return uint24(idx);
            }
        }
        revert("curve pool index not found");
    }

    function _findFluidDexId(address targetDex) internal view returns (uint16) {
        uint256 total = IFluidCountableFactory(deployer.FLUID_DEX_FACTORY()).totalDexes();
        for (uint256 id = 1; id <= total; ++id) {
            if (IFluidDexFactory(deployer.FLUID_DEX_FACTORY()).getDexAddress(id) == targetDex) {
                return uint16(id);
            }
        }
        revert("fluid dexId not found");
    }

    function _findMetricIdx(address targetPool) internal view returns (uint32) {
        uint256 nextIdx = IMetricCountableFactory(deployer.METRIC_FACTORY()).nextPoolIdx();
        for (uint256 idx = 1; idx < nextIdx; ++idx) {
            if (IMetricFactory(deployer.METRIC_FACTORY()).idxToPool(idx) == targetPool) {
                return uint32(idx);
            }
        }
        revert("metric poolIdx not found");
    }

    function testFork_00_bootstrapSealedAndAll19AdaptersActive() public {
        assertEq(exec.owner(), BASE_SAFE);
        assertEq(exec.operator(), BASE_OPERATOR);
        assertTrue(exec.initialized());
        assertFalse(exec.paused());

        uint16[19] memory ids = [uint16(2), 3, 4, 6, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22];
        for (uint256 i; i < ids.length; ++i) {
            (address impl, bool active) = exec.adapters(ids[i]);
            assertTrue(impl != address(0) && active, "adapter inactive");
        }

        // Bootstrap permanently sealed
        vm.prank(BASE_OPERATOR);
        vm.expectRevert(AchRouteExecutorBase.InvalidConfig.selector);
        exec.addInitialAdapter(23, address(d.v2Adapter));

        // Operator can pause, only Safe can unpause
        vm.prank(BASE_OPERATOR);
        exec.pause();
        assertTrue(exec.paused());
        vm.prank(BASE_OPERATOR);
        vm.expectRevert(AchRouteExecutorBase.Unauthorized.selector);
        exec.activate();
        vm.prank(BASE_SAFE);
        exec.activate();
        assertFalse(exec.paused());
    }

    function testFork_adapter02_v2ExpandedFactories() public {
        uint256 outUni = _execSingle(2, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.UNISWAP_V2_FACTORY()));
        uint256 outRub = _execSingle(2, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.RUBICON_V2_FACTORY()));
        uint256 outQs = _execSingle(2, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.QUICKSWAP_V2_FACTORY()));
        console2.log("Adapter 2 (0.005 WETH->USDC) Uni / Rubicon / Quick:", outUni, outRub, outQs);
    }

    function testFork_adapter03_v3ExpandedFactories() public {
        uint256 outSol =
            _execSingle(3, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.SOLIDLY_V3_FACTORY(), int24(10)));
        uint256 outSb =
            _execSingle(3, WETH, CBBTC, 0.001 ether, abi.encodePacked(deployer.SWAPBASED_V3_FACTORY(), uint24(80)));
        uint256 outRub =
            _execSingle(3, WETH, CBBTC, 0.001 ether, abi.encodePacked(deployer.RUBICON_V3_FACTORY(), uint24(500)));
        uint256 outTopaz =
            _execSingle(3, WETH, USDC, 0.002 ether, abi.encodePacked(deployer.TOPAZ_CL_FACTORY(), int24(50)));
        uint256 out9mm =
            _execSingle(3, WETH, USDC, 0.001 ether, abi.encodePacked(deployer.NINEMM_V3_FACTORY(), uint24(2500)));
        uint256 outWind =
            _execSingle(3, WETH, USDC, 0.0005 ether, abi.encodePacked(deployer.WINDSWAP_V3_FACTORY(), int24(2)));
        console2.log("Adapter 3 Solidly / Topaz / 9mm:", outSol, outTopaz, out9mm);
        console2.log("Adapter 3 SwapBased(cbBTC) / Rubicon(cbBTC) / Wind:", outSb, outRub, outWind);
    }

    function testFork_adapter04_uniswapV4HooklessAndSwapHook() public {
        bytes memory syrupKey = abi.encodePacked(uint8(0x80), uint24(800), int24(5));
        uint256 outSyrup = _execSingle(4, USDC, SYRUPUSDC, 10e6, syrupKey);
        // Live dynamic-fee swap-hook pool USDC/NVDAc
        bytes memory nvdaHookKey = abi.encodePacked(uint8(0x80 | 0x04), uint24(0x800000), int24(10), V4_DYN_HOOK);
        uint256 outNvda = _execSingle(4, USDC, NVDAC, 10e6, nvdaHookKey);
        console2.log("Adapter 4 syrupUSDC / hooked NVDAc:", outSyrup, outNvda);
    }

    function testFork_adapter06_virtualsBondingV1AndV4() public {
        bytes memory v1 = abi.encodePacked(deployer.VIRTUALS_BONDING_V1());
        uint256 susaOut = _execSingle(6, VIRTUAL, SUSA, 1 ether, v1);
        uint256 virtBack1 = _execSingle(6, SUSA, VIRTUAL, susaOut / 2, v1);

        bytes memory v4 = abi.encodePacked(deployer.VIRTUALS_BONDING_V4());
        uint256 svidOut = _execSingle(6, VIRTUAL, SVID, 1 ether, v4);
        uint256 virtBack4 = _execSingle(6, SVID, VIRTUAL, svidOut / 2, v4);
        console2.log("Adapter 6 Virtuals V1 back / V4 back:", virtBack1, virtBack4);
    }

    function testFork_adapter08_infinityCLV2NativeEth() public {
        // Legacy 6B native ETH flag on live ETH/USDC fee=201, ts=10
        bytes memory ethUsdc = abi.encodePacked(uint8(0x01), uint24(201), uint16(10));
        uint256 usdcOut = _execSingle(8, address(0), USDC, 0.005 ether, ethUsdc);
        uint256 ethBack = _execSingle(8, USDC, address(0), usdcOut / 2, ethUsdc);
        // Compact V2 flag on live ETH/cbBTC fee=47, ts=1
        bytes memory v2EthBtc = abi.encodePacked(uint8(0x80 | 0x01), uint24(47), int24(1));
        uint256 btcOut = _execSingle(8, address(0), CBBTC, 0.005 ether, v2EthBtc);
        console2.log("Adapter 8 InfCL usdcOut / ethBack / btcOut:", usdcOut, ethBack, btcOut);
    }

    function testFork_adapter09_solidlyMode4AndAerodrome() public {
        uint256 outAero = _execSingle(9, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.AERODROME_V2_FACTORY(), uint8(0)));
        uint256 outHydrex = _execSingle(9, USDC, USDT, 10e6, abi.encodePacked(deployer.HYDREX_V2_FACTORY(), uint8(1)));
        uint256 outInfusion = _execSingle(9, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.INFUSION_FACTORY(), uint8(0)));
        uint256 outScale = _execSingle(9, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.SCALE_FACTORY(), uint8(0)));
        console2.log("Adapter 9 Aero / Hydrex / Infusion:", outAero, outHydrex, outInfusion);
        console2.log("Adapter 9 Scale:", outScale);
    }

    function testFork_adapter10_algebraExpandedFactories() public {
        uint256 outNami = _execSingle(10, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.NAMI_INTEGRAL_FACTORY()));
        uint256 outTreble2 = _execSingle(10, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.TREBLE_V4_2_FACTORY()));
        uint256 outThirdfy = _execSingle(10, WETH, VIRTUAL, 0.001 ether, abi.encodePacked(deployer.THIRDFY_V4_FACTORY()));
        console2.log("Adapter 10 Nami / TrebleV4_2 / Thirdfy:", outNami, outTreble2, outThirdfy);
    }

    function _swapCurvePair(address factory, address pool, uint256 amtIn) internal returns (uint256 out) {
        uint24 idx = _findCurveIndex(factory, pool);
        address c0 = ICurvePoolBase(pool).coins(0);
        address c1 = ICurvePoolBase(pool).coins(1);
        bytes memory payload = abi.encodePacked(factory, idx, uint8(0), uint8(1));
        out = _execSingle(11, c0, c1, amtIn, payload);
        assertEq(IERC20(c0).allowance(address(d.curveAdapter), pool), 0, "curve approval leak");
    }

    function testFork_adapter11_curveAllFiveFactories() public {
        uint256 outNg = _swapCurvePair(deployer.CURVE_STABLESWAP_NG_FACTORY(), CURVE_WETH_SUPEROETH, 0.01 ether);
        uint256 outBtc = _swapCurvePair(deployer.CURVE_STABLESWAP_NG_FACTORY(), CURVE_BTC_TRI, 100_000);
        uint256 outTwo = _swapCurvePair(deployer.CURVE_TWOCRYPTO_NG_FACTORY(), CURVE_TWOCRYPTO_SAMPLE, 10e18);
        uint256 outTri = _swapCurvePair(deployer.CURVE_TRICRYPTO_NG_FACTORY(), CURVE_TRICRYPTO_SAMPLE, 10e18);
        uint256 outCv2 = _swapCurvePair(deployer.CURVE_CRYPTO_V2_FACTORY(), CURVE_WETH_CBETH, 0.01 ether);
        uint256 outPlain = _swapCurvePair(deployer.CURVE_PLAIN_FACTORY(), CURVE_PLAIN_4POOL, 10e6);
        console2.log("Adapter 11 Curve NG / BTC / Two:", outNg, outBtc, outTwo);
        console2.log("Adapter 11 Curve Tri / CryptoV2 / Plain:", outTri, outCv2, outPlain);
    }

    function testFork_adapter12_fluidDexT1Erc20AndNativeEth() public {
        uint16 syrupId = _findFluidDexId(FLUID_SYRUP_USDC);
        uint256 outUsdc = _execSingle(12, SYRUPUSDC, USDC, 10e6, abi.encodePacked(syrupId));
        uint256 outSyrup = _execSingle(12, USDC, SYRUPUSDC, 10e6, abi.encodePacked(syrupId));

        uint16 wstId = _findFluidDexId(FLUID_WSTETH_ETH);
        uint256 outWst = _execSingle(12, address(0), WSTETH, 0.01 ether, abi.encodePacked(wstId));
        uint256 outEthFromWst = _execSingle(12, WSTETH, address(0), 0.01 ether, abi.encodePacked(wstId));

        uint16 weId = _findFluidDexId(FLUID_WEETH_ETH);
        uint256 outEthFromWe = _execSingle(12, WEETH, address(0), 0.01 ether, abi.encodePacked(weId));
        console2.log("Adapter 12 Fluid syrupUSDC->USDC / USDC->syrupUSDC:", outUsdc, outSyrup);
        console2.log("Adapter 12 Fluid ETH->wst / wst->ETH / we->ETH:", outWst, outEthFromWst, outEthFromWe);
    }

    function testFork_adapter13_woofiV2() public {
        uint256 outUsdc = _execSingle(13, WETH, USDC, 0.005 ether, "");
        uint256 outWeth = _execSingle(13, USDC, WETH, 10e6, "");
        console2.log("Adapter 13 WOOFi WETH->USDC / USDC->WETH:", outUsdc, outWeth);
    }

    function testFork_adapter14_dodoV2BothDirections() public {
        bytes memory sellBase = abi.encodePacked(deployer.DODO_DPP_FACTORY(), uint8(1), uint16(0));
        bytes memory sellQuote = abi.encodePacked(deployer.DODO_DPP_FACTORY(), uint8(0), uint16(0));
        uint256 outUsdc = _execSingle(14, WETH, USDC, 0.005 ether, sellBase);
        uint256 outWeth = _execSingle(14, USDC, WETH, 10e6, sellQuote);
        console2.log("Adapter 14 DODO DPP WETH->USDC / USDC->WETH:", outUsdc, outWeth);
    }

    function testFork_adapter15_maverickV2BothDirections() public {
        bytes memory payload = abi.encodePacked(MAV_DAI_USDC);
        uint256 outUsdc = _execSingle(15, DAI, USDC, 10e18, payload);
        uint256 outDai = _execSingle(15, USDC, DAI, 10e6, payload);
        console2.log("Adapter 15 Maverick V2 DAI->USDC / USDC->DAI:", outUsdc, outDai);
    }

    function testFork_adapter16_skyPsm3RoundTrip() public {
        uint256 usdsOut = _execSingle(16, USDC, USDS, 100e6, "");
        uint256 susdsOut = _execSingle(16, USDS, SUSDS, usdsOut, "");
        uint256 usdcBack = _execSingle(16, SUSDS, USDC, susdsOut, "");
        assertEq(IERC20(USDC).allowance(address(d.skyPsm3Adapter), deployer.SKY_PSM3()), 0);
        console2.log("Adapter 16 Sky PSM3 100 USDC->USDS->sUSDS->USDC:", usdsOut, susdsOut, usdcBack);
    }

    function testFork_adapter17_balancerV2GyroEclp() public {
        uint256 outUsdc = _execSingle(17, WETH, USDC, 0.005 ether, abi.encodePacked(BALV2_WETH_USDC_ECLP));
        assertEq(IERC20(WETH).allowance(address(d.balancerV2Adapter), deployer.BALANCER_V2_VAULT()), 0);
        console2.log("Adapter 17 BalV2 GyroECLP WETH->USDC:", outUsdc);
    }

    function testFork_adapter18_balancerV3FrontierAndDustDonation() public {
        // Donate 1234 wei of WETH directly to Frontier Vault before swap to verify settle(token, amountHint) doesn't DoS
        address frontierVault = deployer.FRONTIER_V3_VAULT();
        deal(WETH, address(0xD057), 1234);
        vm.prank(address(0xD057));
        IERC20(WETH).transfer(frontierVault, 1234);

        uint256 outUsdc =
            _execSingle(18, WETH, USDC, 0.005 ether, abi.encodePacked(deployer.FRONTIER_V3_VAULT(), FRONTIER_WETH_USDC));
        uint256 outWst =
            _execSingle(18, WEETH, WSTETH, 0.01 ether, abi.encodePacked(deployer.FRONTIER_V3_VAULT(), FRONTIER_LST_4POOL));
        console2.log("Adapter 18 Frontier WETH->USDC / weETH->wstETH:", outUsdc, outWst);
    }

    function testFork_adapter19_infinityBinBinding() public view {
        assertEq(address(d.infinityBinAdapter.vault()), deployer.INFINITY_VAULT());
        assertEq(address(d.infinityBinAdapter.poolManager()), deployer.INFINITY_BIN_POOL_MANAGER());
        assertEq(IBinPoolManager(deployer.INFINITY_BIN_POOL_MANAGER()).vault(), deployer.INFINITY_VAULT());
        assertEq(d.infinityBinAdapter.owner(), BASE_SAFE);
        assertEq(d.infinityBinAdapter.operator(), BASE_OPERATOR);
    }

    function _checkVaultRoundTrip(string memory label, address vault, address asset, uint256 depositAmt) internal {
        bytes memory p = abi.encodePacked(vault);
        uint256 shares = _execSingle(20, asset, vault, depositAmt, p);
        assertEq(IERC20(asset).allowance(address(d.erc4626Adapter), vault), 0, "erc4626 approval leak");
        uint256 back = _execSingle(20, vault, asset, shares / 2, p);
        console2.log(string.concat("Adapter 20 ", label, " shares / halfRedeemBack:"), shares, back);
    }

    function testFork_adapter20_erc4626AllSevenVaults() public {
        _checkVaultRoundTrip("steakUSDC", deployer.ERC4626_STEAK_USDC(), USDC, 100e6);
        _checkVaultRoundTrip("sparkUSDC", deployer.ERC4626_SPARK_USDC(), USDC, 100e6);
        _checkVaultRoundTrip("yoUSD", deployer.ERC4626_YO_USD(), USDC, 100e6);
        _checkVaultRoundTrip("yoETH", deployer.ERC4626_YO_ETH(), WETH, 0.05 ether);
        _checkVaultRoundTrip("mwUSDC", deployer.ERC4626_MW_USDC(), USDC, 100e6);
        _checkVaultRoundTrip("yoBTC", deployer.ERC4626_YO_BTC(), CBBTC, 100_000);
        _checkVaultRoundTrip("stUSD", deployer.ERC4626_ST_USD(), USDA, 100e18);
    }

    function testFork_adapter21_metricPropAmmBothDirections() public {
        uint32 btcIdx = _findMetricIdx(METRIC_CBBTC_USDC);
        uint256 outUsdcFromBtc = _execSingle(21, CBBTC, USDC, 100_000, abi.encodePacked(btcIdx));
        uint256 outBtcFromUsdc = _execSingle(21, USDC, CBBTC, 50e6, abi.encodePacked(btcIdx));

        uint32 ethIdx = _findMetricIdx(METRIC_WETH_USDC);
        uint256 outUsdcFromEth = _execSingle(21, WETH, USDC, 0.01 ether, abi.encodePacked(ethIdx));
        uint256 outEthFromUsdc = _execSingle(21, USDC, WETH, 50e6, abi.encodePacked(ethIdx));
        console2.log("Adapter 21 Metric cbBTC<->USDC idx/out1/out2:", btcIdx, outUsdcFromBtc, outBtcFromUsdc);
        console2.log("Adapter 21 Metric WETH<->USDC idx/out1/out2:", ethIdx, outUsdcFromEth, outEthFromUsdc);
    }

    function testFork_adapter22_oracleAmmsAllThreeVenues() public {
        // Venue 0: ElfoMofi (void return + zero leftover inside ElfoMofi contract)
        uint256 elfoUsdc = _execSingle(22, WETH, USDC, 0.01 ether, abi.encodePacked(uint8(0)));
        uint256 elfoBtc = _execSingle(22, USDC, CBBTC, 50e6, abi.encodePacked(uint8(0)));
        assertEq(IERC20(WETH).balanceOf(deployer.ELFOMOFI()), 0, "elfo leftover WETH");
        assertEq(IERC20(USDC).balanceOf(deployer.ELFOMOFI()), 0, "elfo leftover USDC");

        // Venue 1: LiquidFi (tuple return + zero leftover inside LiquidFi entry)
        uint256 liqUsdc = _execSingle(22, WETH, USDC, 0.01 ether, abi.encodePacked(uint8(1)));
        assertEq(IERC20(WETH).balanceOf(deployer.LIQUIDFI()), 0, "liquidfi leftover WETH");

        // Venue 2: Spire (pull + approval reset)
        uint256 spireUsdc = _execSingle(22, WETH, USDC, 0.01 ether, abi.encodePacked(uint8(2)));
        uint256 spireWeth = _execSingle(22, USDC, WETH, 20e6, abi.encodePacked(uint8(2)));
        assertEq(IERC20(WETH).allowance(address(d.oracleAmmAdapter), deployer.SPIRE()), 0);
        assertEq(IERC20(USDC).allowance(address(d.oracleAmmAdapter), deployer.SPIRE()), 0);
        console2.log("Adapter 22 Elfo USDC / Elfo cbBTC / LiquidFi:", elfoUsdc, elfoBtc, liqUsdc);
        console2.log("Adapter 22 Spire USDC / WETH:", spireUsdc, spireWeth);
    }

    function testFork_23_multiHopAndDagSplit() public {
        // 1. Multi-hop v3 linear: Native ETH -> Metric (WETH->USDC) -> Sky PSM3 (USDC->USDS)
        uint32 ethIdx = _findMetricIdx(METRIC_WETH_USDC);
        bytes memory p1 = abi.encodePacked(ethIdx);
        bytes memory linear = abi.encodePacked(
            uint8(3),
            uint8(0),
            uint8(1),
            uint128(0.01 ether),
            uint8(2),
            uint16(21),
            USDC,
            uint16(p1.length),
            p1,
            uint16(16),
            USDS,
            uint16(0)
        );
        vm.prank(user);
        uint256 usdsOut = exec.execute{value: 0.01 ether}(
            AchRouteExecutorBase.SwapRequest(address(0), USDS, user, 0.01 ether, 1, block.timestamp + 600, 1),
            AchRouteExecutorBase.PartnerFeeConfig(address(0), 0),
            linear
        );
        assertGt(usdsOut, 0);

        // 2. DAG v4 split: WETH -> 50% Solidly V3 + 50% DODO V2 -> USDC
        deal(WETH, user, 0.02 ether);
        vm.prank(user);
        IERC20(WETH).approve(address(exec), 0.02 ether);
        bytes memory solP = abi.encodePacked(deployer.SOLIDLY_V3_FACTORY(), int24(10));
        bytes memory dodoP = abi.encodePacked(deployer.DODO_DPP_FACTORY(), uint8(1), uint16(0));
        bytes memory dag = abi.encodePacked(
            uint8(4),
            uint8(0),
            uint8(2), // 2 tokens: 0=WETH, 1=USDC
            uint8(2), // 2 edges
            uint8(0),
            uint8(1),
            uint16(3),
            uint16(5000),
            uint16(solP.length),
            solP,
            uint8(0),
            uint8(1),
            uint16(14),
            uint16(10000), // 100% of remaining 50%
            uint16(dodoP.length),
            dodoP
        );
        vm.prank(user);
        uint256 splitUsdc = exec.execute(
            AchRouteExecutorBase.SwapRequest(WETH, USDC, user, 0.02 ether, 1, block.timestamp + 600, 1),
            AchRouteExecutorBase.PartnerFeeConfig(address(0), 0),
            dag
        );
        assertGt(splitUsdc, 0);
        console2.log("Multi-hop ETH->Metric->SkyPSM3 (USDS) / DAG split 0.02 WETH->USDC:", usdsOut, splitUsdc);
    }
}
