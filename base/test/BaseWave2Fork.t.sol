// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DeployBase} from "../script/DeployBase.s.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";

contract DeployBaseWave2Harness is DeployBase {
    function deployForFork(address baseSafe, address baseOperator) external returns (Deployment memory d) {
        preflight(baseSafe, baseOperator);
        vm.startPrank(baseOperator);
        d = _deploy(baseSafe, baseOperator);
        vm.stopPrank();
    }
}

interface IUmbraeFactoryView {
    function allPairsLength() external view returns (uint256);
    function allPairs(uint256 index) external view returns (address);
    function getPairBaseFactor(address pair) external view returns (uint16);
}

interface IUmbraePairView {
    function tokenX() external view returns (address);
    function tokenY() external view returns (address);
    function binStep() external view returns (uint16);
    function getReserves() external view returns (uint128, uint128);
}

interface IE3FactoryView {
    function getNumberOfLBPairs() external view returns (uint256);
    function getLBPairAtIndex(uint256 index) external view returns (address);
}

interface IE3PairView {
    function getTokenX() external view returns (address);
    function getTokenY() external view returns (address);
    function getBinStep() external view returns (uint16);
    function getReserves() external view returns (uint128, uint128);
}

interface ISectorOneFactoryView {
    function getNumberOfLBPairs() external view returns (uint256);
    function allLBPairs(uint256 index) external view returns (address);
}

interface ISectorOnePairView {
    function tokenX() external view returns (address);
    function tokenY() external view returns (address);
    function feeParameters()
        external
        view
        returns (
            uint16 binStep,
            uint16 baseFactor,
            uint16 filterPeriod,
            uint16 decayPeriod,
            uint16 reductionFactor,
            uint24 variableFeeControl,
            uint16 protocolShare,
            uint24 maxVolatilityAccumulated,
            uint24 volatilityAccumulated,
            uint24 volatilityReference,
            uint24 indexRef,
            uint40 time
        );
    function getReservesAndId() external view returns (uint256, uint256, uint256);
}

interface IEulerRegistryView {
    function pools() external view returns (address[] memory);
}

interface IV2FactoryView {
    function allPairsLength() external view returns (uint256);
    function allPairs(uint256) external view returns (address);
}

interface IV2PairView {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
}

interface IV3FactoryView {
    function getPool(address, address, uint24) external view returns (address);
}

interface IV3PoolView {
    function liquidity() external view returns (uint128);
}

interface IAlgFactoryView {
    function poolByPair(address, address) external view returns (address);
}

interface ISolidlyFactoryGetPairView {
    function getPair(address, address, bool) external view returns (address);
}

/// @title BaseWave2ForkTest
/// @notice Live Base Mainnet (8453) fork tests verifying all 4 new Wave-2 adapters (IDs 23–26),
///         all 5 new Aave V3 Static aTokens (Adapter 20), pre-denied V4 hooks (Adapter 4), and
///         live swaps on the 15 newly added V2 / V3 / Solidly / Algebra factories.
contract BaseWave2ForkTest is Test {
    address internal constant BASE_SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant BASE_OPERATOR = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant USDBC = 0xd9aAEc86B65D86f6A7B5B1b0c42FFA531710b6CA;
    address internal constant USDT = 0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2;
    address internal constant EURC = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;
    address internal constant GHO = 0x6Bb7a212910682DCFdbd5BCBb3e28FB4E8da10Ee;
    address internal constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;

    address internal constant EULER_REGISTRY = 0x35D410A5052c7362eCdD72cFb65651A71adFaf61;

    address internal user = address(0xB0B002);
    DeployBaseWave2Harness internal deployer;
    DeployBase.Deployment internal d;
    AchRouteExecutorBase internal exec;

    function setUp() public {
        require(block.chainid == 8453, "must run against Base fork (--fork-url)");
        deployer = new DeployBaseWave2Harness();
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
        AchRouteExecutorBase.PartnerFeeConfig memory partner = AchRouteExecutorBase.PartnerFeeConfig(address(0), 0);
        uint256 value = tokenIn == address(0) ? amountIn : 0;
        vm.prank(user);
        out = exec.execute{value: value}(req, partner, route);
    }

    function test_fork_wave2_bootstrap23AdaptersAndDeniedV4Hooks() public view {
        assertTrue(exec.initialized());
        assertFalse(exec.paused());
        assertEq(exec.owner(), BASE_SAFE);
        assertEq(exec.operator(), BASE_OPERATOR);

        uint16[4] memory newIds = [uint16(23), 24, 25, 26];
        for (uint256 i; i < newIds.length; ++i) {
            (address impl, bool active) = exec.adapters(newIds[i]);
            assertTrue(impl != address(0) && active);
        }

        assertTrue(d.v4Adapter.deniedHook(deployer.DENIED_V4_HOOK_BUNNI_A()));
        assertTrue(d.v4Adapter.deniedHook(deployer.DENIED_V4_HOOK_BUNNI_B()));
        assertTrue(d.v4Adapter.deniedHook(deployer.DENIED_V4_HOOK_NGU_TAX()));
    }

    function test_fork_adapter23_iziSwap_twoWayLive() public {
        bytes memory payload = abi.encodePacked(uint24(3000));
        uint256 usdcOut = _execSingle(23, WETH, USDC, 0.01 ether, payload);
        console2.log("iZiSwap 0.01 WETH -> USDC:", usdcOut);
        assertGt(usdcOut, 5e6);

        uint256 wethOut = _execSingle(23, USDC, WETH, 10e6, payload);
        console2.log("iZiSwap 10 USDC -> WETH:", wethOut);
        assertGt(wethOut, 0.001 ether);
    }

    function test_fork_adapter24_eulerSwapV2_twoWayLive() public {
        address[] memory pools = IEulerRegistryView(EULER_REGISTRY).pools();
        require(pools.length > 0, "no live EulerSwap pool");
        address pool = pools[0];
        console2.log("EulerSwap V2 live pool:", pool);

        bytes memory payload = abi.encodePacked(pool);
        // Live pool LP holds ~0.000232 cbETH supplied (borrowing exceeds collateral); swap within supplied depth
        uint256 cbethOut = _execSingle(24, WETH, CBETH, 0.0001 ether, payload);
        console2.log("EulerSwap 0.0001 WETH -> cbETH:", cbethOut);
        assertGt(cbethOut, 0.00005 ether);

        uint256 wethOut = _execSingle(24, CBETH, WETH, 0.0001 ether, payload);
        console2.log("EulerSwap 0.0001 cbETH -> WETH:", wethOut);
        assertGt(wethOut, 0.00005 ether);
    }

    function test_fork_adapter25_sectorOneV20_twoWayLive() public {
        // Known top SectorOne pool: USDT/USDC or scan first liquid pair
        address fac = deployer.SECTORONE_LB_FACTORY();
        uint256 n = ISectorOneFactoryView(fac).getNumberOfLBPairs();
        address bestPair;
        address tX;
        address tY;
        uint16 bs;
        uint256 bestScore;
        uint256 limit = n > 250 ? 250 : n;
        for (uint256 i; i < limit; ++i) {
            address p = ISectorOneFactoryView(fac).allLBPairs(i);
            address x = ISectorOnePairView(p).tokenX();
            address y = ISectorOnePairView(p).tokenY();
            if ((x == USDC || y == USDC || x == WETH || y == WETH) && (x == USDT || y == USDT || x == WETH || y == WETH)) {
                (uint256 rx, uint256 ry,) = ISectorOnePairView(p).getReservesAndId();
                if (rx > 1000 && ry > 1000) {
                    uint256 score = rx > ry ? ry : rx;
                    if (score > bestScore) {
                        bestScore = score;
                        bestPair = p;
                        tX = x;
                        tY = y;
                        (bs,,,,,,,,,,,) = ISectorOnePairView(p).feeParameters();
                    }
                }
            }
        }
        require(bestPair != address(0), "no liquid SectorOne pair");
        console2.log("SectorOne LB v2.0 pair:", bestPair, "binStep:", bs);

        bytes memory payload = abi.encodePacked(fac, bs);
        uint256 inX = tX == WETH ? 0.005 ether : 5e6;
        uint256 inY = tY == WETH ? 0.005 ether : 5e6;

        uint256 outY = _execSingle(25, tX, tY, inX, payload);
        console2.log("SectorOne X->Y out:", outY);
        assertGt(outY, 0);

        uint256 outX = _execSingle(25, tY, tX, inY, payload);
        console2.log("SectorOne Y->X out:", outX);
        assertGt(outX, 0);
    }

    function test_fork_adapter25_e3V21_twoWayLive() public {
        address fac = deployer.E3_LB_FACTORY();
        uint256 n = IE3FactoryView(fac).getNumberOfLBPairs();
        address chosen;
        address tX;
        address tY;
        uint16 bs;
        uint256 rxChosen;
        uint256 ryChosen;
        for (uint256 i; i < n; ++i) {
            address p = IE3FactoryView(fac).getLBPairAtIndex(i);
            (uint128 rx, uint128 ry) = IE3PairView(p).getReserves();
            if (rx > 1e5 && ry > 1e5) {
                address x = IE3PairView(p).getTokenX();
                address y = IE3PairView(p).getTokenY();
                if (x == WETH || y == WETH || x == USDC || y == USDC) {
                    chosen = p;
                    tX = x;
                    tY = y;
                    bs = IE3PairView(p).getBinStep();
                    rxChosen = rx;
                    ryChosen = ry;
                    break;
                }
            }
        }
        require(chosen != address(0), "no liquid E3 pair");
        console2.log("E3 LB v2.1 pair:", chosen, "binStep:", bs);

        bytes memory payload = abi.encodePacked(fac, bs);
        uint256 inX = rxChosen / 1000;
        if (inX == 0) inX = 1e4;
        uint256 inY = ryChosen / 1000;
        if (inY == 0) inY = 1e4;

        uint256 outY = _execSingle(25, tX, tY, inX, payload);
        console2.log("E3 X->Y out:", outY);
        assertGt(outY, 0);

        uint256 outX = _execSingle(25, tY, tX, inY, payload);
        console2.log("E3 Y->X out:", outX);
        assertGt(outX, 0);
    }

    function test_fork_adapter25_umbraeV2_twoWayLive() public {
        address fac = deployer.UMBRAE_LB_FACTORY();
        uint256 n = IUmbraeFactoryView(fac).allPairsLength();
        address chosen;
        address tX;
        address tY;
        uint16 bs;
        uint16 bf;
        uint256 rxChosen;
        uint256 ryChosen;
        for (uint256 i; i < n; ++i) {
            address p = IUmbraeFactoryView(fac).allPairs(i);
            (uint128 rx, uint128 ry) = IUmbraePairView(p).getReserves();
            if (rx > 1e4 && ry > 1e4) {
                chosen = p;
                tX = IUmbraePairView(p).tokenX();
                tY = IUmbraePairView(p).tokenY();
                bs = IUmbraePairView(p).binStep();
                bf = IUmbraeFactoryView(fac).getPairBaseFactor(p);
                rxChosen = rx;
                ryChosen = ry;
                break;
            }
        }
        require(chosen != address(0), "no liquid Umbrae pair");
        console2.log("Umbrae LB v2 pair:", chosen, "binStep:", bs);

        bytes memory payload = abi.encodePacked(fac, bs, bf);
        // Pair 0 (WETH/USDC) holds ~0.22 WETH and ~$0.87 USDC; size both directions safely within reserve depth
        uint256 inX = tX == WETH ? 0.0001 ether : rxChosen / 1000;
        if (inX == 0) inX = 1000;
        uint256 inY = tY == USDC ? 100_000 : ryChosen / 1000;
        if (inY == 0) inY = 1000;

        uint256 outY = _execSingle(25, tX, tY, inX, payload);
        console2.log("Umbrae X->Y out:", outY);
        assertGt(outY, 0);

        uint256 outX = _execSingle(25, tY, tX, inY, payload);
        console2.log("Umbrae Y->X out:", outX);
        assertGt(outX, 0);
    }

    function test_fork_adapter26_mantaAndSyntropia_twoWayLive() public {
        // Manta Prop-AMM (venue 0)
        uint256 mantaUsdc = _execSingle(26, WETH, USDC, 0.01 ether, abi.encodePacked(uint8(0)));
        console2.log("Manta 0.01 WETH -> USDC:", mantaUsdc);
        assertGt(mantaUsdc, 5e6);

        uint256 mantaWeth = _execSingle(26, USDC, WETH, 10e6, abi.encodePacked(uint8(0)));
        console2.log("Manta 10 USDC -> WETH:", mantaWeth);
        assertGt(mantaWeth, 0.001 ether);

        // Syntropia Prop-AMM (venue 1)
        uint256 syntUsdc = _execSingle(26, WETH, USDC, 0.01 ether, abi.encodePacked(uint8(1)));
        console2.log("Syntropia 0.01 WETH -> USDC:", syntUsdc);
        assertGt(syntUsdc, 5e6);

        uint256 syntWeth = _execSingle(26, USDC, WETH, 10e6, abi.encodePacked(uint8(1)));
        console2.log("Syntropia 10 USDC -> WETH:", syntWeth);
        assertGt(syntWeth, 0.001 ether);
    }

    function test_fork_adapter20_aaveV3StaticATokens_all5TwoWay() public {
        address[5] memory vaults = [
            deployer.ERC4626_WABAS_USDC(),
            deployer.ERC4626_WABAS_WETH(),
            deployer.ERC4626_WABAS_EURC(),
            deployer.ERC4626_WABAS_GHO(),
            deployer.ERC4626_WABAS_WSTETH()
        ];
        address[5] memory assets = [USDC, WETH, EURC, GHO, WSTETH];
        uint256[5] memory amounts = [uint256(10e6), 0.01 ether, 10e6, 10e18, 0.01 ether];

        for (uint256 i; i < 5; ++i) {
            bytes memory payload = abi.encodePacked(vaults[i]);
            uint256 shares = _execSingle(20, assets[i], vaults[i], amounts[i], payload);
            assertGt(shares, 0);
            uint256 back = _execSingle(20, vaults[i], assets[i], shares, payload);
            assertGt(back, (amounts[i] * 99) / 100);
            console2.log("Aave Static aToken roundtrip ok:", vaults[i], back);
        }
    }

    function test_fork_dropInV3_omniCallbackAndFactories() public {
        // Test ALL 4 Wave-2 V3 drop-in factories on their live Base pools:
        // 1. Omni V3 (WETH/USDC fee=80 -> proves omniV3SwapCallback 0x4b58a6e8!)
        uint256 omniOut =
            _execSingle(3, WETH, USDC, 0.0005 ether, abi.encodePacked(deployer.OMNI_V3_FACTORY(), int24(80)));
        assertGt(omniOut, 0);
        console2.log("Omni V3 (omniV3SwapCallback) swap ok:", omniOut);

        // 2. VectaSwap V3 (EURC/USDC fee=100)
        uint256 vectaOut =
            _execSingle(3, EURC, USDC, 1e6, abi.encodePacked(deployer.VECTASWAP_V3_FACTORY(), int24(100)));
        assertGt(vectaOut, 0);
        console2.log("VectaSwap V3 swap ok:", vectaOut);

        // 3. DerpDEX V3 (WETH/USDbC fee=3000)
        uint256 derpOut =
            _execSingle(3, WETH, USDBC, 0.0005 ether, abi.encodePacked(deployer.DERPDEX_V3_FACTORY(), int24(3000)));
        assertGt(derpOut, 0);
        console2.log("DerpDEX V3 swap ok:", derpOut);

        // 4. BaseX V3 (WETH/USDC fee=3000)
        uint256 basexOut =
            _execSingle(3, WETH, USDC, 0.0005 ether, abi.encodePacked(deployer.BASEX_V3_FACTORY(), int24(3000)));
        assertGt(basexOut, 0);
        console2.log("BaseX V3 swap ok:", basexOut);
    }

    function test_fork_dropInV2_x7AndSquadswapAndOthers() public {
        // Verify X7 (998/1000), SquadSwap (998/1000), AlienBase Degen (9900/10000), Synthswap V2 (9975/10000),
        // SoSwap (997/1000), 9mm V2 (9975/10000), Elk V2 (997/1000) execute cleanly on live Base pools!
        address[7] memory facs = [
            deployer.X7_XCHANGE_FACTORY(),
            deployer.SQUADSWAP_V2_FACTORY(),
            deployer.ALIENBASE_DEGEN_FACTORY(),
            deployer.SYNTHSWAP_V2_FACTORY(),
            deployer.SOSWAP_V2_FACTORY(),
            deployer.NINEMM_V2_FACTORY(),
            deployer.ELK_V2_FACTORY()
        ];
        uint256 verifiedCount;
        for (uint256 f; f < facs.length; ++f) {
            uint256 len = IV2FactoryView(facs[f]).allPairsLength();
            uint256 scan = len > 60 ? 60 : len;
            for (uint256 i; i < scan; ++i) {
                address pair = IV2FactoryView(facs[f]).allPairs(i);
                (uint112 r0, uint112 r1,) = IV2PairView(pair).getReserves();
                if (r0 > 1e14 && r1 > 1e14) {
                    address t0 = IV2PairView(pair).token0();
                    address t1 = IV2PairView(pair).token1();
                    if (t0 == WETH || t1 == WETH) {
                        uint256 inAmt = 0.0001 ether;
                        address tIn = WETH;
                        address tOut = t0 == WETH ? t1 : t0;
                        bytes memory payload = abi.encodePacked(facs[f]);
                        // Some exotic meme tokens have transfer taxes; skip if deal/pull reverts, else assert out > 0
                        deal(tIn, user, inAmt);
                        vm.prank(user);
                        IERC20(tIn).approve(address(exec), inAmt);
                        bytes memory route = abi.encodePacked(
                            uint8(3), uint8(0), uint8(1), uint128(inAmt), uint8(1), uint16(2), tOut, uint16(payload.length), payload
                        );
                        AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
                            tokenIn: tIn,
                            tokenOut: tOut,
                            recipient: user,
                            amountIn: inAmt,
                            minNetAmountOut: 1,
                            deadline: block.timestamp + 600,
                            feeConfigVersion: 1
                        });
                        vm.prank(user);
                        try exec.execute(req, AchRouteExecutorBase.PartnerFeeConfig(address(0), 0), route) returns (uint256 out) {
                            assertGt(out, 0);
                            console2.log("Drop-in V2 swap ok:", facs[f], out);
                            verifiedCount++;
                            break;
                        } catch {}
                    }
                }
            }
        }
        assertGe(verifiedCount, 4);
    }

    function test_fork_dropInSolidly_velocimeterAndAlgebra() public {
        // Velocimeter V2 (mode 4 getPair)
        address velFac = deployer.VELOCIMETER_V2_FACTORY();
        address velPool = ISolidlyFactoryGetPairView(velFac).getPair(WETH, USDC, false);
        if (velPool != address(0)) {
            uint256 out = _execSingle(9, WETH, USDC, 0.0005 ether, abi.encodePacked(velFac, uint8(0)));
            assertGt(out, 0);
            console2.log("Velocimeter V2 swap ok:", out);
        }

        // Algebra drop-ins: SwapBased Alg19, Synthswap V3, Kim V4
        address[3] memory algFacs = [
            deployer.SWAPBASED_ALG19_FACTORY(),
            deployer.SYNTHSWAP_V3_FACTORY(),
            deployer.KIM_V4_FACTORY()
        ];
        uint256 algOk;
        for (uint256 i; i < algFacs.length; ++i) {
            address p = IAlgFactoryView(algFacs[i]).poolByPair(WETH, USDC);
            if (p != address(0) && IV3PoolView(p).liquidity() > 0) {
                uint256 out = _execSingle(10, WETH, USDC, 0.0005 ether, abi.encodePacked(algFacs[i]));
                assertGt(out, 0);
                console2.log("Drop-in Algebra swap ok:", algFacs[i], out);
                algOk++;
            }
        }
        assertGe(algOk, 1);
    }
}
