// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchV2PairAdapterBase} from "../src/adapters/AchV2PairAdapterBase.sol";
import {AchV3PoolAdapterBase} from "../src/adapters/AchV3PoolAdapterBase.sol";
import {AchV4HookAdapterBase} from "../src/adapters/AchV4HookAdapterBase.sol";
import {AchVirtualsBondingAdapterBase} from "../src/adapters/AchVirtualsBondingAdapterBase.sol";
import {AchInfinityCLAdapterBase} from "../src/adapters/AchInfinityCLAdapterBase.sol";
import {AchSolidlyV2AdapterBase} from "../src/adapters/AchSolidlyV2AdapterBase.sol";
import {AchAlgebraAdapterBase} from "../src/adapters/AchAlgebraAdapterBase.sol";
import {AchCurveAdapterBase} from "../src/adapters/AchCurveAdapterBase.sol";
import {AchFluidDexT1AdapterBase} from "../src/adapters/AchFluidDexT1AdapterBase.sol";
import {AchWooFiV2AdapterBase} from "../src/adapters/AchWooFiV2AdapterBase.sol";
import {AchDodoV2AdapterBase} from "../src/adapters/AchDodoV2AdapterBase.sol";
import {AchMaverickV2AdapterBase} from "../src/adapters/AchMaverickV2AdapterBase.sol";
import {AchSkyPSM3AdapterBase} from "../src/adapters/AchSkyPSM3AdapterBase.sol";
import {AchBalancerV2AdapterBase} from "../src/adapters/AchBalancerV2AdapterBase.sol";
import {AchBalancerV3AdapterBase} from "../src/adapters/AchBalancerV3AdapterBase.sol";
import {AchInfinityBinAdapterBase} from "../src/adapters/AchInfinityBinAdapterBase.sol";
import {AchERC4626AdapterBase} from "../src/adapters/AchERC4626AdapterBase.sol";
import {AchMetricAdapterBase} from "../src/adapters/AchMetricAdapterBase.sol";
import {AchOracleAmmAdapterBase} from "../src/adapters/AchOracleAmmAdapterBase.sol";
import {AchIziSwapAdapterBase} from "../src/adapters/AchIziSwapAdapterBase.sol";
import {AchEulerSwapV2AdapterBase} from "../src/adapters/AchEulerSwapV2AdapterBase.sol";
import {AchLiquidityBookAdapterBase} from "../src/adapters/AchLiquidityBookAdapterBase.sol";
import {AchMantaPropAdapterBase} from "../src/adapters/AchMantaPropAdapterBase.sol";

/// @title DeployBase
/// @notice Base Mainnet (chain 8453) unified 23-adapter swap-only deployment script for the AchSwap Base suite.
/// @dev Gasless execution (`AchSponsoredExecutorBase`) is Arc-only and is NOT deployed on Base.
///      Dry-run only by default: `forge script script/DeployBase.s.sol --rpc-url $BASE_RPC_URL`
///      Requires `BASE_SAFE` (deployed Base Safe multisig) for block-0 owner & protocolFeeRecipient.
///      Reads `BASE_OPERATOR` (`vm.envOr("BASE_OPERATOR", msg.sender)`) for the operations EOA.
///      The operator deploys `AchRouteExecutorBase` + all 23 adapters (IDs 2,3,4,6,8,9,10,11..26),
///      pre-denies hacked/tax V4 hooks (Bunni V2, NGU) on Adapter 4, registers every adapter via
///      `addInitialAdapter`, and calls initial `activate()` so the deployment is immediately live & sealed
///      (`initialized = true`, `paused = false`) with zero Safe approvals or 2-day timelock needed at launch.
///      Post-launch unpauses, adapter activations/disables, ERC-4626 vault additions, hook allow-listing,
///      and fee/operator updates strictly require `BASE_SAFE`.
contract DeployBase is Script {
    uint256 public constant BASE_CHAIN_ID = 8453;
    uint16 public constant INITIAL_PROTOCOL_FEE_BPS = 0;

    // ── Verified Base Mainnet (8453) Core Singletons ──
    address public constant WETH9 = 0x4200000000000000000000000000000000000006;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public constant UNISWAP_V4_POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address public constant INFINITY_VAULT = 0x238a358808379702088667322f80aC48bAd5e6c4;
    address public constant INFINITY_CL_POOL_MANAGER = 0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b;
    address public constant INFINITY_BIN_POOL_MANAGER = 0xC697d2898e0D09264376196696c51D7aBbbAA4a9;

    // ── Verified Base Mainnet (8453) V2 Factories (Adapter 2 — 18 factories) ──
    address public constant UNISWAP_V2_FACTORY = 0x8909Dc15e40173Ff4699343b6eB8132c65e18eC6;
    address public constant ALIENBASE_V2_FACTORY = 0x3E84D913803b02A4a7f027165E8cA42C14C0FdE7;
    address public constant BASESWAP_V2_FACTORY = 0xFDa619b6d20975be80A10332cD39b9a4b0FAa8BB;
    address public constant SUSHISWAP_V2_FACTORY = 0x71524B4f93c58fcbF659783284E38825f0622859;
    address public constant SWAPBASED_V2_FACTORY = 0x04C9f118d21e8B767D2e50C946f0cC9F6C367300;
    address public constant PANCAKE_V2_FACTORY = 0x02a84c1b3BBD7401a5f7fa98a384EBC70bB5749E;
    address public constant DACKIE_V2_FACTORY = 0x591f122D1df761E616c13d265006fcbf4c6d6551;
    address public constant SHARKSWAP_V2_FACTORY = 0x57592D44eb60011500961EF177BFf8D8691D5a8B;
    address public constant OMNI_V2_FACTORY = 0x7d9D51267f7e9e6b46a48E0A75c0086F46777087;
    address public constant RUBICON_V2_FACTORY = 0xA5cA8Ba2e3017E9aF3Bd9EDa69e9E8C263Abf6cD;
    address public constant QUICKSWAP_V2_FACTORY = 0xEC6540261aaaE13F236A032d454dc9287E52e56A;
    address public constant X7_XCHANGE_FACTORY = 0x8B76C05676D205563ffC1cbd11c0A6e3d83929c5;
    address public constant ALIENBASE_DEGEN_FACTORY = 0x2d5dd5fa7B8a1BFBDbB0916B42280208Ee6DE51e;
    address public constant SYNTHSWAP_V2_FACTORY = 0x4bd16d59A5E1E0DB903F724aa9d721a31d7D720D;
    address public constant SOSWAP_V2_FACTORY = 0x539db2B4FE8016DB2594d7CfbeAb4d2B730b723E;
    address public constant SQUADSWAP_V2_FACTORY = 0xba34aA640b8Be02A439221BCbea1f48c1035EEF9;
    address public constant NINEMM_V2_FACTORY = 0x4c1b8D4ae77A37b94e195CAB316391d3C687ebd1;
    address public constant ELK_V2_FACTORY = 0xfbb4E52FEcc90924c79F980eb24a9794ae4aFFA4;

    // ── Verified Base Mainnet (8453) V3 / Slipstream Factories (Adapter 3 — 21 factories) ──
    address public constant AERO_CL_NEW_FACTORY = 0x9CB220581b91b0C83223012FE69688b92aD07a76;
    address public constant AERODROME_CL_V1_FACTORY = 0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A;
    address public constant AERODROME_CL_V2_FACTORY = 0xaDe65c38CD4849aDBA595a4323a8C7DdfE89716a;
    address public constant AERODROME_CL_V3_FACTORY = 0xf8f2eB4940CFE7d13603DDDD87f123820Fc061Ef;
    address public constant UNISWAP_V3_FACTORY = 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;
    address public constant PANCAKE_V3_FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address public constant SUSHI_V3_FACTORY = 0xc35DADB65012eC5796536bD9864eD8773aBc74C4;
    address public constant ALIENBASE_CL_FACTORY = 0x0Fd83557b2be93617c9C1C1B6fd549401C74558C;
    address public constant BASESWAP_V3_FACTORY = 0x38015D05f4fEC8AFe15D7cc0386a126574e8077B;
    address public constant DACKIE_V3_FACTORY = 0x3D237AC6D2f425D2E890Cc99198818cc1FA48870;
    address public constant THICK_V3_FACTORY = 0xE6dA85feb3B4E0d6AEd95c41a125fba859bB9d24;
    address public constant SOLIDLY_V3_FACTORY = 0x70Fe4a44EA505cFa3A57b95cF2862D4fd5F0f687;
    address public constant SWAPBASED_V3_FACTORY = 0xb5620F90e803C7F957A9EF351B8DB3C746021BEa;
    address public constant RUBICON_V3_FACTORY = 0xB5E5A9e628FEF819150A6E5127aB481cee5d6Ca9;
    address public constant TOPAZ_CL_FACTORY = 0xaa5865dC3A60b25D305226d66fd573021f0D8fFB;
    address public constant NINEMM_V3_FACTORY = 0x7b72C4002EA7c276dd717B96b20f4956c5C904E7;
    address public constant WINDSWAP_V3_FACTORY = 0x8888A3D87EF6aBC5F50572661E4729A45b255cF6;
    address public constant VECTASWAP_V3_FACTORY = 0xe84FA17C2Ea423E0dea3C986EE3E1560D684bb2d;
    address public constant OMNI_V3_FACTORY = 0xd6Ab0566e7E60B67c50AC73ddFf4e3DdcB829EC2;
    address public constant DERPDEX_V3_FACTORY = 0xedDef4273518b137CDbcB3a7FA1C6a688303dFe2;
    address public constant BASEX_V3_FACTORY = 0xdC323d16C451819890805737997F4Ede96b95e3e;

    // ── Verified Base Mainnet (8453) Virtuals Bonding Curves (Adapter 6 — 3 bondings) ──
    address public constant VIRTUAL_TOKEN = 0x0b3e328455c4059EEb9e3f84b5543F74E24e7E1b;
    address public constant VIRTUALS_BONDING_V1 = 0xF66DeA7b3e897cD44A5a231c61B6B4423d613259;
    address public constant VIRTUALS_FROUTER_V1 = 0x8292B43aB73EfAC11FAF357419C38ACF448202C5;
    address public constant VIRTUALS_FFACTORY_V1 = 0x158d7CcaA23DC3c8861c3323eD546E3d25e74309;
    address public constant VIRTUALS_BONDING_V2 = 0xc3538DdD84619e761b4c03cAf2F785f79889958d;
    address public constant VIRTUALS_BONDING_V4 = 0xA31bD6A0EdBC4Da307b8FA92bD6Cf39E0faE262c;
    address public constant VIRTUALS_FROUTER_V2 = 0xBfCE3fbe9cE3a19adb8DbB096Ea2Cb2bb1073F95;
    address public constant VIRTUALS_FFACTORY_V2 = 0xD7D3C85B4f2e9bee1998cD2E98820e647792d284;

    // ── Verified Base Mainnet (8453) Solidly V2 Factories (Adapter 9 — 7 factories) ──
    address public constant AERODROME_V2_FACTORY = 0x420DD381b31aEf6683db6B902084cB0FFECe40Da;
    address public constant AERO_BASIC_VOLATILE_FACTORY = 0x8E6a9FCd1d638CC760Ffba397605Fe3355dE76D2;
    address public constant AERO_BASIC_STABLE_FACTORY = 0x78589E876edcEbdce72ee3436ab3c9AD3a7cEF2D;
    address public constant HYDREX_V2_FACTORY = 0xC47F17c4fd96F50eFD2A2448ceDe5C185c084bf0;
    address public constant INFUSION_FACTORY = 0x2D9A3a2bd6400eE28d770c7254cA840c82faf23f;
    address public constant SCALE_FACTORY = 0xEd8db60aCc29e14bC867a497D94ca6e3CeB5eC04;
    address public constant VELOCIMETER_V2_FACTORY = 0xe21Aac7F113Bd5DC2389e4d8a8db854a87fD6951;

    // ── Verified Base Mainnet (8453) Algebra Integral & V1.9 Factories (Adapter 10 — 9 factories) ──
    address public constant QUICKSWAP_V4_FACTORY = 0xC5396866754799B9720125B104AE01d935Ab9C7b;
    address public constant HYDREX_INTEGRAL_FACTORY = 0x36077D39cdC65E1e3FB65810430E5b2c4D5fA29E;
    address public constant TREBLE_V4_FACTORY = 0xAC900f12fB25d514e3ccFE8572B153A9991cA4e7;
    address public constant NAMI_INTEGRAL_FACTORY = 0xf4502A98A15e82D66d28D2381E2F3A407ea45b83;
    address public constant TREBLE_V4_2_FACTORY = 0x6e606Cf94A4DDc01aEed2Fce16d1b4f5B33e0A31;
    address public constant THIRDFY_V4_FACTORY = 0xEFCB993e113ea8197C17c6f4959495929Be0B68e;
    address public constant SWAPBASED_ALG19_FACTORY = 0xC207628E5e2b59E9C690071e68c7C1c4193b0252;
    address public constant SYNTHSWAP_V3_FACTORY = 0xa37359E63D1aa44C0ACb2a4605D3B45785C97eE3;
    address public constant KIM_V4_FACTORY = 0x2F0d41f94d5D1550b79A83D2fe85C82d68c5a3ca;

    // ── Verified Base Mainnet (8453) Curve Factories (Adapter 11 — 5 factories) ──
    address public constant CURVE_STABLESWAP_NG_FACTORY = 0xd2002373543Ce3527023C75e7518C274A51ce712;
    address public constant CURVE_TWOCRYPTO_NG_FACTORY = 0xc9Fe0C63Af9A39402e8a5514f9c43Af0322b665F;
    address public constant CURVE_TRICRYPTO_NG_FACTORY = 0xA5961898870943c68037F6848d2D866Ed2016bcB;
    address public constant CURVE_CRYPTO_V2_FACTORY = 0x5EF72230578b3e399E6C6F4F6360edF95e83BBfd;
    address public constant CURVE_PLAIN_FACTORY = 0x3093f9B57A428F3EB6285a589cb35bEA6e78c336;

    // ── Verified Base Mainnet (8453) Fluid, WOOFi, DODO, Maverick, Sky PSM3 (Adapters 12–16) ──
    address public constant FLUID_DEX_FACTORY = 0x91716C4EDA1Fb55e84Bf8b4c7085f84285c19085;
    address public constant FLUID_LIQUIDITY = 0x52Aa899454998Be5b000Ad077a46Bbe360F4e497;
    address public constant WOOFI_V2_POOL = 0x5520385bFcf07Ec87C4c53A7d8d65595Dff69FA4;
    address public constant DODO_DPP_FACTORY = 0xc0F9553Df63De5a97Fe64422c8578D0657C360f7;
    address public constant DODO_DVM_FACTORY = 0x0226fCE8c969604C3A0AD19c37d1FAFac73e13c2;
    address public constant DODO_DSP_FACTORY = 0x200D866Edf41070DE251Ef92715a6Ea825A5Eb80;
    address public constant MAVERICK_V2_FACTORY = 0x0A7e848Aca42d879EF06507Fca0E7b33A0a63c1e;
    address public constant SKY_PSM3 = 0x1601843c5E9bC251A3272907010AFa41Fa18347E;

    // ── Verified Base Mainnet (8453) Balancer V2/V3 & ERC-4626 Vaults (Adapters 17, 18, 20) ──
    address public constant BALANCER_V2_VAULT = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address public constant BALANCER_V3_VAULT = 0xbA1333333333a1BA1108E8412f11850A5C319bA9;
    address public constant FRONTIER_V3_VAULT = 0xFF00009C1A83Ec25434522ef355b99e9a70000FF;

    address public constant ERC4626_STEAK_USDC = 0xbeeF010f9cb27031ad51e3333f9aF9C6B1228183;
    address public constant ERC4626_SPARK_USDC = 0x7BfA7C4f149E7415b73bdeDfe609237e29CBF34A;
    address public constant ERC4626_YO_USD = 0x0000000f2eB9f69274678c76222B35eEc7588a65;
    address public constant ERC4626_YO_ETH = 0x3A43AEC53490CB9Fa922847385D82fe25d0E9De7;
    address public constant ERC4626_MW_USDC = 0xc1256Ae5FF1cf2719D4937adb3bbCCab2E00A2Ca;
    address public constant ERC4626_YO_BTC = 0xbCbc8cb4D1e8ED048a6276a5E94A3e952660BcbC;
    address public constant ERC4626_ST_USD = 0x0022228a2cc5E7eF0274A7Baa600d44da5aB5776;
    address public constant ERC4626_WABAS_USDC = 0xC768c589647798a6EE01A91FdE98EF2ed046DBD6;
    address public constant ERC4626_WABAS_WETH = 0xe298b938631f750DD409fB18227C4a23dCdaab9b;
    address public constant ERC4626_WABAS_EURC = 0x729F75Aff28c726e32403e80cef2aFb518CFbfa7;
    address public constant ERC4626_WABAS_GHO = 0x88b1Cd4b430D95b406E382C3cDBaE54697a0286E;
    address public constant ERC4626_WABAS_WSTETH = 0x0830820D1A9aa1554364752d6D8F55C836871B74;

    // ── Verified Base Mainnet (8453) Permissionless Prop-AMMs & Wave-2 Adapters (Adapters 21–26) ──
    address public constant METRIC_FACTORY = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;
    address public constant ELFOMOFI = 0xf0f0F0F0FB0d738452EfD03A28e8be14C76d5f73;
    address public constant LIQUIDFI = 0x114B11ae066A7785452c4570b42Fff1b7fa5b001;
    address public constant SPIRE = 0x96386042B06da6886a0d815c56Dc52f5500c3F5c;

    address public constant IZISWAP_FACTORY = 0x8c7d3063579BdB0b90997e18A770eaE32E1eBb08;
    address public constant EULERSWAP_V2_FACTORY = 0x6C5f4c239ceD289447737EAB8eEA64523bd9c05E;
    address public constant SECTORONE_LB_FACTORY = 0x217da3e53F221D1f36e8b09bc7d55d4012C0aa70;
    address public constant E3_LB_FACTORY = 0x8597dB3ba8dE6BAAdEDa8cBa4dAC653E24a0e57B;
    address public constant UMBRAE_LB_FACTORY = 0x9DBB9289d0D75508b5D8EE01FfE4eb7c412F733b;
    address public constant MANTA_AMM_V2 = 0x5D2806B9Af9E9f740b55eDa02a8484aF5805803a;
    address public constant SYNTROPIA_PROP_POOL = 0x05ca2d5786703B34fCa134bc64ae44392E753713;

    // ── Pre-denied Uniswap V4 Hooks (hacked Bunni V2 + 20% NGU tax hook) ──
    address public constant DENIED_V4_HOOK_BUNNI_A = 0x0000fE59823933AC763611a69c88F91d45F81888;
    address public constant DENIED_V4_HOOK_BUNNI_B = 0x0010d0D5dB05933Fa0D9F7038D365E1541a41888;
    address public constant DENIED_V4_HOOK_NGU_TAX = 0xd376f5e29c3215859eC9fAcbcd63Ed6FD87c30c0;

    bytes4 public constant UNISWAP_V3_CALLBACK = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 public constant PANCAKE_V3_CALLBACK = bytes4(keccak256("pancakeV3SwapCallback(int256,int256,bytes)"));
    bytes4 public constant SOLIDLY_V3_CALLBACK = bytes4(keccak256("solidlyV3SwapCallback(int256,int256,bytes)"));
    bytes4 public constant NINEMM_V3_CALLBACK = bytes4(keccak256("nineMMV3SwapCallback(int256,int256,bytes)"));
    bytes4 public constant OMNI_V3_CALLBACK = bytes4(keccak256("omniV3SwapCallback(int256,int256,bytes)"));
    bytes4 public constant ALGEBRA_CALLBACK = bytes4(keccak256("algebraSwapCallback(int256,int256,bytes)"));

    struct Deployment {
        AchRouteExecutorBase routeExecutor;
        AchV2PairAdapterBase v2Adapter;
        AchV3PoolAdapterBase v3Adapter;
        AchV4HookAdapterBase v4Adapter;
        AchVirtualsBondingAdapterBase virtualsAdapter;
        AchInfinityCLAdapterBase infinityCLAdapter;
        AchSolidlyV2AdapterBase solidlyV2Adapter;
        AchAlgebraAdapterBase algebraAdapter;
        AchCurveAdapterBase curveAdapter;
        AchFluidDexT1AdapterBase fluidDexT1Adapter;
        AchWooFiV2AdapterBase woofiV2Adapter;
        AchDodoV2AdapterBase dodoV2Adapter;
        AchMaverickV2AdapterBase maverickV2Adapter;
        AchSkyPSM3AdapterBase skyPsm3Adapter;
        AchBalancerV2AdapterBase balancerV2Adapter;
        AchBalancerV3AdapterBase balancerV3Adapter;
        AchInfinityBinAdapterBase infinityBinAdapter;
        AchERC4626AdapterBase erc4626Adapter;
        AchMetricAdapterBase metricAdapter;
        AchOracleAmmAdapterBase oracleAmmAdapter;
        AchIziSwapAdapterBase iziSwapAdapter;
        AchEulerSwapV2AdapterBase eulerSwapAdapter;
        AchLiquidityBookAdapterBase liquidityBookAdapter;
        AchMantaPropAdapterBase mantaPropAdapter;
    }

    function run() external returns (Deployment memory deployed) {
        address baseSafe = vm.envAddress("BASE_SAFE");
        address baseOperator = vm.envOr("BASE_OPERATOR", msg.sender);
        preflight(baseSafe, baseOperator);

        vm.startBroadcast(baseOperator);
        deployed = _deploy(baseSafe, baseOperator);
        vm.stopBroadcast();

        _logDeployment(baseSafe, baseOperator, deployed);
    }

    function preflight(address baseSafe, address baseOperator) public view {
        require(block.chainid == BASE_CHAIN_ID, "wrong chainId (expected 8453)");
        require(baseSafe != address(0) && baseSafe.code.length != 0, "BASE_SAFE must be deployed Safe");
        require(baseOperator != address(0), "BASE_OPERATOR must be nonzero");
        require(baseSafe != baseOperator, "BASE_SAFE must differ from BASE_OPERATOR");

        require(WETH9.code.length != 0, "missing WETH9");
        require(PERMIT2.code.length != 0, "missing Permit2");
        require(UNISWAP_V4_POOL_MANAGER.code.length != 0, "missing V4 PoolManager");
        require(INFINITY_VAULT.code.length != 0, "missing Infinity Vault");
        require(INFINITY_CL_POOL_MANAGER.code.length != 0, "missing Infinity CLPoolManager");
        require(INFINITY_BIN_POOL_MANAGER.code.length != 0, "missing Infinity BinPoolManager");
        require(FLUID_DEX_FACTORY.code.length != 0, "missing FluidDexFactory");
        require(FLUID_LIQUIDITY.code.length != 0, "missing FluidLiquidity");
        require(WOOFI_V2_POOL.code.length != 0, "missing WooPPV2");
        require(MAVERICK_V2_FACTORY.code.length != 0, "missing MaverickV2Factory");
        require(SKY_PSM3.code.length != 0, "missing Sky PSM3");
        require(BALANCER_V2_VAULT.code.length != 0, "missing BalancerV2 Vault");
        require(METRIC_FACTORY.code.length != 0, "missing Metric Factory");
        require(ELFOMOFI.code.length != 0, "missing ElfoMofi");
        require(LIQUIDFI.code.length != 0, "missing LiquidFi");
        require(SPIRE.code.length != 0, "missing Spire");
        require(IZISWAP_FACTORY.code.length != 0, "missing iZiSwapFactory");
        require(EULERSWAP_V2_FACTORY.code.length != 0, "missing EulerSwapFactory");
        require(MANTA_AMM_V2.code.length != 0, "missing MantaAMMV2");
        require(SYNTROPIA_PROP_POOL.code.length != 0, "missing Syntropia Pool");
        require(DENIED_V4_HOOK_BUNNI_A != address(0), "zero denied hook A");
        require(DENIED_V4_HOOK_BUNNI_B != address(0), "zero denied hook B");
        require(DENIED_V4_HOOK_NGU_TAX != address(0), "zero denied hook NGU");

        (address[] memory v2Factories,,) = _v2Config();
        for (uint256 i; i < v2Factories.length; ++i) {
            require(v2Factories[i].code.length != 0, "missing V2 factory");
        }

        (address[] memory v3Factories,,) = _v3Config();
        for (uint256 i; i < v3Factories.length; ++i) {
            require(v3Factories[i].code.length != 0, "missing V3 factory");
        }

        AchVirtualsBondingAdapterBase.BondingSpec[] memory virtSpecs = _virtualsConfig();
        for (uint256 i; i < virtSpecs.length; ++i) {
            require(virtSpecs[i].bonding.code.length != 0, "missing Virtuals bonding");
            require(virtSpecs[i].fRouter.code.length != 0, "missing Virtuals fRouter");
            require(virtSpecs[i].fFactory.code.length != 0, "missing Virtuals fFactory");
            require(virtSpecs[i].assetToken.code.length != 0, "missing Virtuals assetToken");
        }

        (address[] memory solidlyFactories,) = _solidlyConfig();
        for (uint256 i; i < solidlyFactories.length; ++i) {
            require(solidlyFactories[i].code.length != 0, "missing Solidly factory");
        }

        (address[] memory algebraFactories,) = _algebraConfig();
        for (uint256 i; i < algebraFactories.length; ++i) {
            require(algebraFactories[i].code.length != 0, "missing Algebra factory");
        }

        AchCurveAdapterBase.FactorySpec[] memory curveSpecs = _curveConfig();
        for (uint256 i; i < curveSpecs.length; ++i) {
            require(curveSpecs[i].factory.code.length != 0, "missing Curve factory");
        }

        address[] memory dodoFactories = _dodoConfig();
        for (uint256 i; i < dodoFactories.length; ++i) {
            require(dodoFactories[i].code.length != 0, "missing DODO factory");
        }

        address[] memory balV3Vaults = _balancerV3Config();
        for (uint256 i; i < balV3Vaults.length; ++i) {
            require(balV3Vaults[i].code.length != 0, "missing BalancerV3 vault");
        }

        AchERC4626AdapterBase.VaultSpec[] memory vaults = _erc4626Config();
        for (uint256 i; i < vaults.length; ++i) {
            require(vaults[i].vault.code.length != 0, "missing ERC4626 vault");
        }

        (address[] memory lbFactories,) = _liquidityBookConfig();
        for (uint256 i; i < lbFactories.length; ++i) {
            require(lbFactories[i].code.length != 0, "missing LiquidityBook factory");
        }
    }

    function _deploy(address baseSafe, address baseOperator) internal returns (Deployment memory d) {
        d.routeExecutor = new AchRouteExecutorBase(
            baseSafe, baseOperator, baseSafe, INITIAL_PROTOCOL_FEE_BPS, WETH9, PERMIT2
        );
        address exec = address(d.routeExecutor);

        {
            (address[] memory v2Factories, uint32[] memory v2Mults, uint32[] memory v2Denoms) = _v2Config();
            d.v2Adapter = new AchV2PairAdapterBase(exec, v2Factories, v2Mults, v2Denoms);

            (address[] memory v3Factories, uint8[] memory v3Modes, bytes4[] memory v3Callbacks) = _v3Config();
            d.v3Adapter = new AchV3PoolAdapterBase(exec, v3Factories, v3Modes, v3Callbacks);

            d.v4Adapter = new AchV4HookAdapterBase(exec, UNISWAP_V4_POOL_MANAGER, WETH9, baseSafe, baseOperator);
            d.v4Adapter.setHookDenied(DENIED_V4_HOOK_BUNNI_A, true);
            d.v4Adapter.setHookDenied(DENIED_V4_HOOK_BUNNI_B, true);
            d.v4Adapter.setHookDenied(DENIED_V4_HOOK_NGU_TAX, true);

            d.virtualsAdapter = new AchVirtualsBondingAdapterBase(exec, _virtualsConfig());
            d.infinityCLAdapter =
                new AchInfinityCLAdapterBase(exec, INFINITY_VAULT, INFINITY_CL_POOL_MANAGER, WETH9, baseSafe, baseOperator);

            (address[] memory solidlyFactories, uint8[] memory solidlyModes) = _solidlyConfig();
            d.solidlyV2Adapter = new AchSolidlyV2AdapterBase(exec, solidlyFactories, solidlyModes);

            (address[] memory algebraFactories, bytes4[] memory algebraCallbacks) = _algebraConfig();
            d.algebraAdapter = new AchAlgebraAdapterBase(exec, algebraFactories, algebraCallbacks);
        }

        {
            d.curveAdapter = new AchCurveAdapterBase(exec, _curveConfig());
            d.fluidDexT1Adapter = new AchFluidDexT1AdapterBase(exec, FLUID_DEX_FACTORY, FLUID_LIQUIDITY, WETH9);
            d.woofiV2Adapter = new AchWooFiV2AdapterBase(exec, WOOFI_V2_POOL);
            d.dodoV2Adapter = new AchDodoV2AdapterBase(exec, _dodoConfig());
            d.maverickV2Adapter = new AchMaverickV2AdapterBase(exec, MAVERICK_V2_FACTORY);
            d.skyPsm3Adapter = new AchSkyPSM3AdapterBase(exec, SKY_PSM3);
            d.balancerV2Adapter = new AchBalancerV2AdapterBase(exec, BALANCER_V2_VAULT);
            d.balancerV3Adapter = new AchBalancerV3AdapterBase(exec, _balancerV3Config());
            d.infinityBinAdapter = new AchInfinityBinAdapterBase(
                exec, INFINITY_VAULT, INFINITY_BIN_POOL_MANAGER, WETH9, baseSafe, baseOperator
            );
            d.erc4626Adapter = new AchERC4626AdapterBase(exec, baseSafe, baseOperator, _erc4626Config());
            d.metricAdapter = new AchMetricAdapterBase(exec, METRIC_FACTORY);
            d.oracleAmmAdapter = new AchOracleAmmAdapterBase(exec, ELFOMOFI, LIQUIDFI, SPIRE);
        }

        {
            d.iziSwapAdapter = new AchIziSwapAdapterBase(exec, IZISWAP_FACTORY);
            d.eulerSwapAdapter = new AchEulerSwapV2AdapterBase(exec, EULERSWAP_V2_FACTORY);
            (address[] memory lbFactories, uint8[] memory lbModes) = _liquidityBookConfig();
            d.liquidityBookAdapter = new AchLiquidityBookAdapterBase(exec, lbFactories, lbModes);
            d.mantaPropAdapter =
                new AchMantaPropAdapterBase(exec, baseSafe, baseOperator, MANTA_AMM_V2, SYNTROPIA_PROP_POOL);
        }

        d.routeExecutor.addInitialAdapter(2, address(d.v2Adapter));
        d.routeExecutor.addInitialAdapter(3, address(d.v3Adapter));
        d.routeExecutor.addInitialAdapter(4, address(d.v4Adapter));
        d.routeExecutor.addInitialAdapter(6, address(d.virtualsAdapter));
        d.routeExecutor.addInitialAdapter(8, address(d.infinityCLAdapter));
        d.routeExecutor.addInitialAdapter(9, address(d.solidlyV2Adapter));
        d.routeExecutor.addInitialAdapter(10, address(d.algebraAdapter));
        d.routeExecutor.addInitialAdapter(11, address(d.curveAdapter));
        d.routeExecutor.addInitialAdapter(12, address(d.fluidDexT1Adapter));
        d.routeExecutor.addInitialAdapter(13, address(d.woofiV2Adapter));
        d.routeExecutor.addInitialAdapter(14, address(d.dodoV2Adapter));
        d.routeExecutor.addInitialAdapter(15, address(d.maverickV2Adapter));
        d.routeExecutor.addInitialAdapter(16, address(d.skyPsm3Adapter));
        d.routeExecutor.addInitialAdapter(17, address(d.balancerV2Adapter));
        d.routeExecutor.addInitialAdapter(18, address(d.balancerV3Adapter));
        d.routeExecutor.addInitialAdapter(19, address(d.infinityBinAdapter));
        d.routeExecutor.addInitialAdapter(20, address(d.erc4626Adapter));
        d.routeExecutor.addInitialAdapter(21, address(d.metricAdapter));
        d.routeExecutor.addInitialAdapter(22, address(d.oracleAmmAdapter));
        d.routeExecutor.addInitialAdapter(23, address(d.iziSwapAdapter));
        d.routeExecutor.addInitialAdapter(24, address(d.eulerSwapAdapter));
        d.routeExecutor.addInitialAdapter(25, address(d.liquidityBookAdapter));
        d.routeExecutor.addInitialAdapter(26, address(d.mantaPropAdapter));
        d.routeExecutor.activate();

        require(d.routeExecutor.initialized(), "executor not initialized");
        require(!d.routeExecutor.paused(), "executor paused");
        require(d.routeExecutor.owner() == baseSafe, "wrong owner");
        require(d.routeExecutor.operator() == baseOperator, "wrong operator");
    }

    function _v2Config()
        internal
        pure
        returns (address[] memory factories, uint32[] memory mults, uint32[] memory denoms)
    {
        factories = new address[](18);
        mults = new uint32[](18);
        denoms = new uint32[](18);

        factories[0] = UNISWAP_V2_FACTORY;
        mults[0] = 997;
        denoms[0] = 1000;
        factories[1] = ALIENBASE_V2_FACTORY;
        mults[1] = 9984;
        denoms[1] = 10000;
        factories[2] = BASESWAP_V2_FACTORY;
        mults[2] = 9975;
        denoms[2] = 10000;
        factories[3] = SUSHISWAP_V2_FACTORY;
        mults[3] = 997;
        denoms[3] = 1000;
        factories[4] = SWAPBASED_V2_FACTORY;
        mults[4] = 997;
        denoms[4] = 1000;
        factories[5] = PANCAKE_V2_FACTORY;
        mults[5] = 9975;
        denoms[5] = 10000;
        factories[6] = DACKIE_V2_FACTORY;
        mults[6] = 9975;
        denoms[6] = 10000;
        factories[7] = SHARKSWAP_V2_FACTORY;
        mults[7] = 997;
        denoms[7] = 1000;
        factories[8] = OMNI_V2_FACTORY;
        mults[8] = 9975;
        denoms[8] = 10000;
        factories[9] = RUBICON_V2_FACTORY;
        mults[9] = 997;
        denoms[9] = 1000;
        factories[10] = QUICKSWAP_V2_FACTORY;
        mults[10] = 997;
        denoms[10] = 1000;
        factories[11] = X7_XCHANGE_FACTORY;
        mults[11] = 998;
        denoms[11] = 1000;
        factories[12] = ALIENBASE_DEGEN_FACTORY;
        mults[12] = 9900;
        denoms[12] = 10000;
        factories[13] = SYNTHSWAP_V2_FACTORY;
        mults[13] = 9975;
        denoms[13] = 10000;
        factories[14] = SOSWAP_V2_FACTORY;
        mults[14] = 997;
        denoms[14] = 1000;
        factories[15] = SQUADSWAP_V2_FACTORY;
        mults[15] = 998;
        denoms[15] = 1000;
        factories[16] = NINEMM_V2_FACTORY;
        mults[16] = 9975;
        denoms[16] = 10000;
        factories[17] = ELK_V2_FACTORY;
        mults[17] = 997;
        denoms[17] = 1000;
    }

    function _v3Config()
        internal
        pure
        returns (address[] memory factories, uint8[] memory keyModes, bytes4[] memory callbacks)
    {
        factories = new address[](21);
        keyModes = new uint8[](21);
        callbacks = new bytes4[](21);

        // Spacing-keyed Slipstream / Aero CL / Solidly V3 factories (KEY_TICK_SPACING = 2)
        factories[0] = AERO_CL_NEW_FACTORY;
        keyModes[0] = 2;
        callbacks[0] = UNISWAP_V3_CALLBACK;
        factories[1] = AERODROME_CL_V1_FACTORY;
        keyModes[1] = 2;
        callbacks[1] = UNISWAP_V3_CALLBACK;
        factories[2] = AERODROME_CL_V2_FACTORY;
        keyModes[2] = 2;
        callbacks[2] = UNISWAP_V3_CALLBACK;
        factories[3] = AERODROME_CL_V3_FACTORY;
        keyModes[3] = 2;
        callbacks[3] = UNISWAP_V3_CALLBACK;

        // Fee-keyed V3 factories (KEY_FEE = 1)
        factories[4] = UNISWAP_V3_FACTORY;
        keyModes[4] = 1;
        callbacks[4] = UNISWAP_V3_CALLBACK;
        factories[5] = PANCAKE_V3_FACTORY;
        keyModes[5] = 1;
        callbacks[5] = PANCAKE_V3_CALLBACK;
        factories[6] = SUSHI_V3_FACTORY;
        keyModes[6] = 1;
        callbacks[6] = UNISWAP_V3_CALLBACK;
        factories[7] = ALIENBASE_CL_FACTORY;
        keyModes[7] = 1;
        callbacks[7] = UNISWAP_V3_CALLBACK;
        factories[8] = BASESWAP_V3_FACTORY;
        keyModes[8] = 1;
        callbacks[8] = UNISWAP_V3_CALLBACK;
        factories[9] = DACKIE_V3_FACTORY;
        keyModes[9] = 1;
        callbacks[9] = PANCAKE_V3_CALLBACK;
        factories[10] = THICK_V3_FACTORY;
        keyModes[10] = 1;
        callbacks[10] = UNISWAP_V3_CALLBACK;

        // Wave-1 expanded V3 / Slipstream factories
        factories[11] = SOLIDLY_V3_FACTORY;
        keyModes[11] = 2;
        callbacks[11] = SOLIDLY_V3_CALLBACK;
        factories[12] = SWAPBASED_V3_FACTORY;
        keyModes[12] = 1;
        callbacks[12] = PANCAKE_V3_CALLBACK;
        factories[13] = RUBICON_V3_FACTORY;
        keyModes[13] = 1;
        callbacks[13] = UNISWAP_V3_CALLBACK;
        factories[14] = TOPAZ_CL_FACTORY;
        keyModes[14] = 2;
        callbacks[14] = UNISWAP_V3_CALLBACK;
        factories[15] = NINEMM_V3_FACTORY;
        keyModes[15] = 1;
        callbacks[15] = NINEMM_V3_CALLBACK;
        factories[16] = WINDSWAP_V3_FACTORY;
        keyModes[16] = 2;
        callbacks[16] = UNISWAP_V3_CALLBACK;

        // Wave-2 expanded V3 factories
        factories[17] = VECTASWAP_V3_FACTORY;
        keyModes[17] = 1;
        callbacks[17] = UNISWAP_V3_CALLBACK;
        factories[18] = OMNI_V3_FACTORY;
        keyModes[18] = 1;
        callbacks[18] = OMNI_V3_CALLBACK;
        factories[19] = DERPDEX_V3_FACTORY;
        keyModes[19] = 1;
        callbacks[19] = UNISWAP_V3_CALLBACK;
        factories[20] = BASEX_V3_FACTORY;
        keyModes[20] = 1;
        callbacks[20] = UNISWAP_V3_CALLBACK;
    }

    function _virtualsConfig() internal pure returns (AchVirtualsBondingAdapterBase.BondingSpec[] memory specs) {
        specs = new AchVirtualsBondingAdapterBase.BondingSpec[](3);
        specs[0] = AchVirtualsBondingAdapterBase.BondingSpec({
            bonding: VIRTUALS_BONDING_V1,
            fRouter: VIRTUALS_FROUTER_V1,
            fFactory: VIRTUALS_FFACTORY_V1,
            assetToken: VIRTUAL_TOKEN
        });
        specs[1] = AchVirtualsBondingAdapterBase.BondingSpec({
            bonding: VIRTUALS_BONDING_V2,
            fRouter: VIRTUALS_FROUTER_V2,
            fFactory: VIRTUALS_FFACTORY_V2,
            assetToken: VIRTUAL_TOKEN
        });
        specs[2] = AchVirtualsBondingAdapterBase.BondingSpec({
            bonding: VIRTUALS_BONDING_V4,
            fRouter: VIRTUALS_FROUTER_V2,
            fFactory: VIRTUALS_FFACTORY_V2,
            assetToken: VIRTUAL_TOKEN
        });
    }

    function _solidlyConfig() internal pure returns (address[] memory factories, uint8[] memory modes) {
        factories = new address[](7);
        modes = new uint8[](7);
        factories[0] = AERODROME_V2_FACTORY;
        modes[0] = 1; // MODE_3ARG_STABLE_FLAG (getPool(t0, t1, stable))
        factories[1] = AERO_BASIC_VOLATILE_FACTORY;
        modes[1] = 2; // MODE_2ARG_VOLATILE (getPool(t0, t1))
        factories[2] = AERO_BASIC_STABLE_FACTORY;
        modes[2] = 3; // MODE_2ARG_STABLE (getPool(t0, t1))
        factories[3] = HYDREX_V2_FACTORY;
        modes[3] = 4; // MODE_3ARG_GETPAIR (getPair(t0, t1, stable))
        factories[4] = INFUSION_FACTORY;
        modes[4] = 4;
        factories[5] = SCALE_FACTORY;
        modes[5] = 4;
        factories[6] = VELOCIMETER_V2_FACTORY;
        modes[6] = 4;
    }

    function _algebraConfig() internal pure returns (address[] memory factories, bytes4[] memory callbacks) {
        factories = new address[](9);
        callbacks = new bytes4[](9);
        factories[0] = QUICKSWAP_V4_FACTORY;
        callbacks[0] = ALGEBRA_CALLBACK;
        factories[1] = HYDREX_INTEGRAL_FACTORY;
        callbacks[1] = ALGEBRA_CALLBACK;
        factories[2] = TREBLE_V4_FACTORY;
        callbacks[2] = ALGEBRA_CALLBACK;
        factories[3] = NAMI_INTEGRAL_FACTORY;
        callbacks[3] = ALGEBRA_CALLBACK;
        factories[4] = TREBLE_V4_2_FACTORY;
        callbacks[4] = ALGEBRA_CALLBACK;
        factories[5] = THIRDFY_V4_FACTORY;
        callbacks[5] = ALGEBRA_CALLBACK;
        factories[6] = SWAPBASED_ALG19_FACTORY;
        callbacks[6] = ALGEBRA_CALLBACK;
        factories[7] = SYNTHSWAP_V3_FACTORY;
        callbacks[7] = ALGEBRA_CALLBACK;
        factories[8] = KIM_V4_FACTORY;
        callbacks[8] = ALGEBRA_CALLBACK;
    }

    function _curveConfig() internal pure returns (AchCurveAdapterBase.FactorySpec[] memory specs) {
        specs = new AchCurveAdapterBase.FactorySpec[](5);
        specs[0] = AchCurveAdapterBase.FactorySpec(CURVE_STABLESWAP_NG_FACTORY, 1);
        specs[1] = AchCurveAdapterBase.FactorySpec(CURVE_TWOCRYPTO_NG_FACTORY, 2);
        specs[2] = AchCurveAdapterBase.FactorySpec(CURVE_TRICRYPTO_NG_FACTORY, 3);
        specs[3] = AchCurveAdapterBase.FactorySpec(CURVE_CRYPTO_V2_FACTORY, 3);
        specs[4] = AchCurveAdapterBase.FactorySpec(CURVE_PLAIN_FACTORY, 1);
    }

    function _dodoConfig() internal pure returns (address[] memory factories) {
        factories = new address[](3);
        factories[0] = DODO_DPP_FACTORY;
        factories[1] = DODO_DVM_FACTORY;
        factories[2] = DODO_DSP_FACTORY;
    }

    function _balancerV3Config() internal pure returns (address[] memory vaults) {
        vaults = new address[](2);
        vaults[0] = BALANCER_V3_VAULT;
        vaults[1] = FRONTIER_V3_VAULT;
    }

    function _erc4626Config() internal pure returns (AchERC4626AdapterBase.VaultSpec[] memory vaults) {
        vaults = new AchERC4626AdapterBase.VaultSpec[](12);
        vaults[0] = AchERC4626AdapterBase.VaultSpec(ERC4626_STEAK_USDC, true, true);
        vaults[1] = AchERC4626AdapterBase.VaultSpec(ERC4626_SPARK_USDC, true, true);
        vaults[2] = AchERC4626AdapterBase.VaultSpec(ERC4626_YO_USD, true, true);
        vaults[3] = AchERC4626AdapterBase.VaultSpec(ERC4626_YO_ETH, true, true);
        vaults[4] = AchERC4626AdapterBase.VaultSpec(ERC4626_MW_USDC, true, true);
        vaults[5] = AchERC4626AdapterBase.VaultSpec(ERC4626_YO_BTC, true, true);
        vaults[6] = AchERC4626AdapterBase.VaultSpec(ERC4626_ST_USD, true, true);
        vaults[7] = AchERC4626AdapterBase.VaultSpec(ERC4626_WABAS_USDC, true, true);
        vaults[8] = AchERC4626AdapterBase.VaultSpec(ERC4626_WABAS_WETH, true, true);
        vaults[9] = AchERC4626AdapterBase.VaultSpec(ERC4626_WABAS_EURC, true, true);
        vaults[10] = AchERC4626AdapterBase.VaultSpec(ERC4626_WABAS_GHO, true, true);
        vaults[11] = AchERC4626AdapterBase.VaultSpec(ERC4626_WABAS_WSTETH, true, true);
    }

    function _liquidityBookConfig() internal pure returns (address[] memory factories, uint8[] memory modes) {
        factories = new address[](3);
        modes = new uint8[](3);
        factories[0] = SECTORONE_LB_FACTORY;
        modes[0] = 1; // MODE_LB_V20
        factories[1] = E3_LB_FACTORY;
        modes[1] = 2; // MODE_LB_V21
        factories[2] = UMBRAE_LB_FACTORY;
        modes[2] = 3; // MODE_UMBRAE_V2
    }

    function _logDeployment(address baseSafe, address baseOperator, Deployment memory d) internal pure {
        console2.log("=== AchSwap Base Mainnet (8453) Unified 23-Adapter Deployment ===");
        console2.log("Safe Owner / FeeRecipient:  ", baseSafe);
        console2.log("Operator (EOA):             ", baseOperator);
        console2.log("AchRouteExecutorBase:       ", address(d.routeExecutor));
        console2.log("Adapter  2 (V2 Pair x18):   ", address(d.v2Adapter));
        console2.log("Adapter  3 (V3/CL x21):     ", address(d.v3Adapter));
        console2.log("Adapter  4 (Uniswap V4):    ", address(d.v4Adapter));
        console2.log("Adapter  6 (Virtuals x3):   ", address(d.virtualsAdapter));
        console2.log("Adapter  8 (Infinity CL V2):", address(d.infinityCLAdapter));
        console2.log("Adapter  9 (Solidly V2 x7): ", address(d.solidlyV2Adapter));
        console2.log("Adapter 10 (Algebra x9):    ", address(d.algebraAdapter));
        console2.log("Adapter 11 (Curve x5):      ", address(d.curveAdapter));
        console2.log("Adapter 12 (Fluid DEX T1):  ", address(d.fluidDexT1Adapter));
        console2.log("Adapter 13 (WOOFi V2.2):    ", address(d.woofiV2Adapter));
        console2.log("Adapter 14 (DODO V2 x3):    ", address(d.dodoV2Adapter));
        console2.log("Adapter 15 (Maverick V2):   ", address(d.maverickV2Adapter));
        console2.log("Adapter 16 (Sky PSM3):      ", address(d.skyPsm3Adapter));
        console2.log("Adapter 17 (Balancer V2):   ", address(d.balancerV2Adapter));
        console2.log("Adapter 18 (Balancer V3 x2):", address(d.balancerV3Adapter));
        console2.log("Adapter 19 (Infinity Bin):  ", address(d.infinityBinAdapter));
        console2.log("Adapter 20 (ERC-4626 x12):  ", address(d.erc4626Adapter));
        console2.log("Adapter 21 (Metric Prop):   ", address(d.metricAdapter));
        console2.log("Adapter 22 (Oracle AMM x3): ", address(d.oracleAmmAdapter));
        console2.log("Adapter 23 (iZiSwap):       ", address(d.iziSwapAdapter));
        console2.log("Adapter 24 (EulerSwap V2):  ", address(d.eulerSwapAdapter));
        console2.log("Adapter 25 (LiqBook x3):    ", address(d.liquidityBookAdapter));
        console2.log("Adapter 26 (Manta/Syntr x2):", address(d.mantaPropAdapter));
        console2.log("Status: LIVE & SEALED (initialized = true, paused = false); all 23 adapters active; gasless NOT deployed.");
    }
}
