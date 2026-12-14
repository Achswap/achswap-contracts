// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AchRouteExecutorV3} from "../src/v3/AchRouteExecutorV3.sol";
import {AchSponsoredExecutorV4} from "../src/v3/AchSponsoredExecutorV4.sol";
import {AchV2PairAdapterV3} from "../src/v3/AchV2PairAdapterV3.sol";
import {AchV3PoolAdapterV3} from "../src/v3/AchV3PoolAdapterV3.sol";
import {AchV4HookAdapterV3} from "../src/v3/AchV4HookAdapterV3.sol";
import {AchLunyaPoolAdapterV3} from "../src/v3/AchLunyaPoolAdapterV3.sol";
import {AchVirtualsBondingAdapterV3} from "../src/v3/AchVirtualsBondingAdapterV3.sol";
import {AchInfinityCLAdapterV3} from "../src/v3/AchInfinityCLAdapterV3.sol";

/// @title DeployArcV3
/// @notice Arc Mainnet (chain 5042) single-broadcast deployment script for AchRouteExecutorV3,
///         AchSponsoredExecutorV4 (gasless), and consolidated V3 adapters (IDs 2, 3, 4, 5, 6, 8).
/// @dev Dry-run only by default: `FOUNDRY_CONFIG=foundry.v3.toml forge script script/DeployArcV3.s.sol --rpc-url $ARC_RPC_URL`
///      Requires `ARC_SAFE` (deployed Arc Safe multisig) for block-0 owner & protocolFeeRecipient.
///      Reads `ARC_OPERATOR` (`vm.envOr("ARC_OPERATOR", msg.sender)`) for the operations EOA and optional
///      comma-separated `ARC_RELAYERS` (defaulting to the two live Arc Mainnet relayers).
///      When broadcasted by `ARC_OPERATOR`, completes the ENTIRE initial deployment & bootstrap with ZERO Safe
///      approvals required (wires adapters 2,3,4,5,6,8 + `routeExecutor.activate()`, wires initial gasless
///      allowlists + `sponsoredExecutor.finalizeBootstrap()`), permanently sealing both bootstraps so all future
///      `activateAdapter`, unpauses, disables, allowlist additions, and fee changes require `ARC_SAFE`.
contract DeployArcV3 is Script {
    uint256 public constant ARC_CHAIN_ID = 5042;
    uint16 public constant INITIAL_PROTOCOL_FEE_BPS = 0;

    // ── Verified Arc Mainnet (5042) Core Singletons ──
    address public constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    uint256 public constant USDC_SCALE = 1e12;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public constant UNISWAP_V4_POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address public constant INFINITY_CL_POOL_MANAGER = 0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b;
    address public constant INFINITY_VAULT = 0x238a358808379702088667322f80aC48bAd5e6c4;

    // ── Verified Arc Mainnet (5042) Gasless Allowlist Tokens, External Targets & Relayers ──
    address public constant EURC = 0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1;
    address public constant CIRBTC = 0x171A4217b86A807A64eB94757Db6849fb4bDbAA0;
    address public constant KYBER_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;
    address public constant LIFI_DIAMOND = 0xA4072583658Fae592A3506A42431cb6316a8d40b;
    address public constant RELAYER_1 = 0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC;
    address public constant RELAYER_2 = 0x6e0df2d65d309b55B217B5237657302386E75584;

    // ── Verified Arc Mainnet (5042) V2 Factories (Adapter 2; ACTFUN 0x96E4... intentionally omitted) ──
    address public constant UNISWAP_V2_FACTORY = 0x89e5DB8B5aA49aA85AC63f691524311AEB649eba;
    address public constant ACHSWAP_V2_FACTORY = 0xb0C2B0acb9c13079dDd871eDaF43Aabf6e88C530;
    address public constant DYORSWAP_V2_FACTORY = 0x942Bd5BFdc5317C5507e326f8EB4BB6058AB5C10;
    address public constant ARCHITEX_V2_FACTORY = 0x3648cc1323b4729e472cffdC570C6096565b0923;

    // ── Verified Arc Mainnet (5042) V3 / Slipstream Factories (13 consolidated into Adapter 3) ──
    address public constant UNISWAP_V3_FACTORY = 0xf0db7b58379503491d857dB50AC9ece64c653918;
    address public constant ACHSWAP_V3_FACTORY = 0xaE54BF4C8078BaAAf7e17f8e01659Ea470a989FC;
    address public constant SYNTHRA_V3_FACTORY = 0x6307fc239C7964942c1BfFE51930E55606619c74;
    address public constant UNITFLOW_V3_FACTORY = 0x5bfBCeb73d39F722B1cB83fD2F11736b28c1Be6d;
    address public constant SYNTHRA_V3_SECOND_FACTORY = 0x84169F9aDF4F5F0e483BfC350498a85b1d7eC638;
    address public constant FLUTCHPAD_V3_FACTORY = 0x389016a3c28150881FD91A0063109F7107c3F193;
    address public constant SUSHISWAP_V3_FACTORY = 0x7282249282902e1f99c2CB0A04230091bd30FE3A;
    address public constant BUGLE_V3_FACTORY = 0xB09f790A1907a1db006e88F14C4f0168fBee9598;
    address public constant AERO_CL_B89D_FACTORY = 0xb89Df768aF2CFE637ceB352c587Fe8edAf491d03;
    address public constant ARCHERY_SLIPSTREAM_FACTORY = 0xC481038C013FE96F38CE7A2dC417b2B1B78b16A4;
    address public constant TOPAZ_SLIPSTREAM_FACTORY = 0xaa5865dC3A60b25D305226d66fd573021f0D8fFB;
    address public constant AERO_CL_0462_FACTORY = 0x04625B046C69577EfC40e6c0Bb83CDBAfab5a55F;
    address public constant AERO_CL_7F83_FACTORY = 0x7F83235643181E440433400a027618Cd50879751;

    // ── Verified Arc Mainnet (5042) Lunya (Adapter 5) & Virtuals (Adapter 6) ──
    address public constant LUNYA_FACTORY = 0x711492DF23F320745de6fD7f0ab9564FDBfeA016;
    bytes4 public constant LUNYA_CALLBACK = bytes4(0xd9c40d3a);

    address public constant VIRTUALS_BONDING = 0xe026b7F0faC92F611495fC482C6493b9955EcafA;
    address public constant VIRTUALS_F_ROUTER = 0xB0CAe8fE86Ad8B852bf93825BB878Ea5c5AF1c89;
    address public constant VIRTUALS_F_FACTORY = 0x7841C01489bE445DC038201f8D5D21b6052A955E;
    address public constant VIRTUALS_ASSET = 0x8C4252c87081c88c6Ad57d6dD97E1cAFebF842B7;

    // ── Callback Selectors ──
    bytes4 public constant UNI_V3_CALLBACK = bytes4(0xfa461e33);
    bytes4 public constant ACHSWAP_V3_CALLBACK = bytes4(0x0e380b8a);
    bytes4 public constant SYNTHRA_V3_CALLBACK = bytes4(0x13abb0ca);
    bytes4 public constant UNITFLOW_V3_CALLBACK = bytes4(0x82800e84);

    struct Deployment {
        AchRouteExecutorV3 routeExecutor;
        AchSponsoredExecutorV4 sponsoredExecutor;
        AchV2PairAdapterV3 v2Adapter;
        AchV3PoolAdapterV3 v3Adapter;
        AchV4HookAdapterV3 v4Adapter;
        AchLunyaPoolAdapterV3 lunyaAdapter;
        AchVirtualsBondingAdapterV3 virtualsAdapter;
        AchInfinityCLAdapterV3 infinityCLAdapter;
    }

    function run() external returns (Deployment memory deployed) {
        address arcSafe = vm.envAddress("ARC_SAFE");
        address arcOperator = vm.envOr("ARC_OPERATOR", msg.sender);
        address[] memory defaultRelayers = _defaultRelayers();
        address[] memory initialRelayers = vm.envOr("ARC_RELAYERS", ",", defaultRelayers);
        preflight(arcSafe, arcOperator);

        vm.startBroadcast(arcOperator);
        deployed = _deploy(arcSafe, arcOperator, initialRelayers);
        vm.stopBroadcast();

        _logDeployment(arcSafe, arcOperator, initialRelayers, deployed);
    }

    function preflight(address arcSafe, address arcOperator) public view {
        require(block.chainid == ARC_CHAIN_ID, "wrong chainId (expected 5042)");
        require(arcSafe != address(0) && arcSafe.code.length != 0, "ARC_SAFE must be deployed Safe");
        require(arcOperator != address(0), "ARC_OPERATOR must be nonzero");

        require(PERMIT2.code.length != 0, "missing Permit2");
        require(EURC.code.length != 0, "missing EURC");
        require(CIRBTC.code.length != 0, "missing cirBTC");
        require(KYBER_ROUTER.code.length != 0, "missing Kyber router");
        require(LIFI_DIAMOND.code.length != 0, "missing LI.FI diamond");
        require(UNISWAP_V4_POOL_MANAGER.code.length != 0, "missing V4 PoolManager");
        require(INFINITY_CL_POOL_MANAGER.code.length != 0, "missing Infinity CLPoolManager");
        require(INFINITY_VAULT.code.length != 0, "missing Infinity Vault");
        require(LUNYA_FACTORY.code.length != 0, "missing Lunya factory");
        require(VIRTUALS_BONDING.code.length != 0, "missing Virtuals Bonding");
        require(VIRTUALS_F_ROUTER.code.length != 0, "missing Virtuals FRouter");
        require(VIRTUALS_F_FACTORY.code.length != 0, "missing Virtuals FFactory");
        require(VIRTUALS_ASSET.code.length != 0, "missing Virtuals VIRTUAL");

        (address[] memory v2Factories,,) = _v2Config();
        for (uint256 i; i < v2Factories.length; ++i) {
            require(v2Factories[i].code.length != 0, "missing V2 factory");
        }

        (address[] memory v3Factories,,) = _v3Config();
        for (uint256 i; i < v3Factories.length; ++i) {
            require(v3Factories[i].code.length != 0, "missing V3 factory");
        }
    }

    function _defaultRelayers() internal pure returns (address[] memory relayers) {
        relayers = new address[](2);
        relayers[0] = RELAYER_1;
        relayers[1] = RELAYER_2;
    }

    function _deploy(address arcSafe, address arcOperator, address[] memory initialRelayers)
        internal
        returns (Deployment memory d)
    {
        d.routeExecutor = new AchRouteExecutorV3(
            arcSafe, arcOperator, arcSafe, INITIAL_PROTOCOL_FEE_BPS, USDC_NATIVE, USDC_SCALE, PERMIT2
        );
        d.sponsoredExecutor = new AchSponsoredExecutorV4(PERMIT2, arcSafe, arcOperator);

        (address[] memory v2Factories, uint32[] memory v2Mults, uint32[] memory v2Denoms) = _v2Config();
        d.v2Adapter = new AchV2PairAdapterV3(address(d.routeExecutor), v2Factories, v2Mults, v2Denoms);

        (address[] memory v3Factories, uint8[] memory v3Modes, bytes4[] memory v3Callbacks) = _v3Config();
        d.v3Adapter = new AchV3PoolAdapterV3(address(d.routeExecutor), v3Factories, v3Modes, v3Callbacks);

        d.v4Adapter = new AchV4HookAdapterV3(
            address(d.routeExecutor), UNISWAP_V4_POOL_MANAGER, USDC_NATIVE, USDC_SCALE, arcSafe, arcOperator
        );
        d.lunyaAdapter = new AchLunyaPoolAdapterV3(address(d.routeExecutor), LUNYA_FACTORY, LUNYA_CALLBACK);
        d.virtualsAdapter = new AchVirtualsBondingAdapterV3(
            address(d.routeExecutor), VIRTUALS_BONDING, VIRTUALS_F_ROUTER, VIRTUALS_F_FACTORY, VIRTUALS_ASSET
        );
        d.infinityCLAdapter = new AchInfinityCLAdapterV3(
            address(d.routeExecutor), INFINITY_CL_POOL_MANAGER, INFINITY_VAULT
        );

        // Wire & immediately activate AchRouteExecutorV3 (seals addInitialAdapter permanently)
        d.routeExecutor.addInitialAdapter(2, address(d.v2Adapter));
        d.routeExecutor.addInitialAdapter(3, address(d.v3Adapter));
        d.routeExecutor.addInitialAdapter(4, address(d.v4Adapter));
        d.routeExecutor.addInitialAdapter(5, address(d.lunyaAdapter));
        d.routeExecutor.addInitialAdapter(6, address(d.virtualsAdapter));
        d.routeExecutor.addInitialAdapter(8, address(d.infinityCLAdapter));
        d.routeExecutor.activate();

        // Wire initial AchSponsoredExecutorV4 allowlists & permanently seal bootstrap
        d.sponsoredExecutor.addInputToken(USDC_NATIVE);
        d.sponsoredExecutor.addInputToken(EURC);
        d.sponsoredExecutor.addInputToken(CIRBTC);

        d.sponsoredExecutor.addTarget(address(d.routeExecutor));
        d.sponsoredExecutor.addTarget(KYBER_ROUTER);
        d.sponsoredExecutor.addTarget(LIFI_DIAMOND);

        d.sponsoredExecutor.addApprovalTarget(address(d.routeExecutor));
        d.sponsoredExecutor.addApprovalTarget(KYBER_ROUTER);
        d.sponsoredExecutor.addApprovalTarget(LIFI_DIAMOND);

        for (uint256 i; i < initialRelayers.length; ++i) {
            address r = initialRelayers[i];
            if (r != address(0) && !d.sponsoredExecutor.isRelayer(r)) {
                d.sponsoredExecutor.addRelayer(r);
            }
        }
        d.sponsoredExecutor.finalizeBootstrap();
    }

    function _v2Config()
        internal
        pure
        returns (address[] memory factories, uint32[] memory mults, uint32[] memory denoms)
    {
        factories = new address[](4);
        mults = new uint32[](4);
        denoms = new uint32[](4);

        factories[0] = UNISWAP_V2_FACTORY;
        mults[0] = 997;
        denoms[0] = 1000;
        factories[1] = ACHSWAP_V2_FACTORY;
        mults[1] = 997;
        denoms[1] = 1000;
        factories[2] = DYORSWAP_V2_FACTORY;
        mults[2] = 997;
        denoms[2] = 1000;
        factories[3] = ARCHITEX_V2_FACTORY;
        mults[3] = 997;
        denoms[3] = 1000;
    }

    function _v3Config()
        internal
        pure
        returns (address[] memory factories, uint8[] memory keyModes, bytes4[] memory callbacks)
    {
        factories = new address[](13);
        keyModes = new uint8[](13);
        callbacks = new bytes4[](13);

        // Fee-keyed V3 factories (KEY_FEE = 1)
        factories[0] = UNISWAP_V3_FACTORY;
        keyModes[0] = 1;
        callbacks[0] = UNI_V3_CALLBACK;
        factories[1] = ACHSWAP_V3_FACTORY;
        keyModes[1] = 1;
        callbacks[1] = ACHSWAP_V3_CALLBACK;
        factories[2] = SYNTHRA_V3_FACTORY;
        keyModes[2] = 1;
        callbacks[2] = SYNTHRA_V3_CALLBACK;
        factories[3] = UNITFLOW_V3_FACTORY;
        keyModes[3] = 1;
        callbacks[3] = UNITFLOW_V3_CALLBACK;
        factories[4] = SYNTHRA_V3_SECOND_FACTORY;
        keyModes[4] = 1;
        callbacks[4] = SYNTHRA_V3_CALLBACK;
        factories[5] = FLUTCHPAD_V3_FACTORY;
        keyModes[5] = 1;
        callbacks[5] = UNI_V3_CALLBACK;
        factories[6] = SUSHISWAP_V3_FACTORY;
        keyModes[6] = 1;
        callbacks[6] = UNI_V3_CALLBACK;
        factories[7] = BUGLE_V3_FACTORY;
        keyModes[7] = 1;
        callbacks[7] = UNI_V3_CALLBACK;

        // Spacing-keyed Slipstream / Aero CL factories (KEY_TICK_SPACING = 2)
        factories[8] = AERO_CL_B89D_FACTORY;
        keyModes[8] = 2;
        callbacks[8] = UNI_V3_CALLBACK;
        factories[9] = ARCHERY_SLIPSTREAM_FACTORY;
        keyModes[9] = 2;
        callbacks[9] = UNI_V3_CALLBACK;
        factories[10] = TOPAZ_SLIPSTREAM_FACTORY;
        keyModes[10] = 2;
        callbacks[10] = UNI_V3_CALLBACK;
        factories[11] = AERO_CL_0462_FACTORY;
        keyModes[11] = 2;
        callbacks[11] = UNI_V3_CALLBACK;
        factories[12] = AERO_CL_7F83_FACTORY;
        keyModes[12] = 2;
        callbacks[12] = UNI_V3_CALLBACK;
    }

    function _logDeployment(
        address arcSafe,
        address arcOperator,
        address[] memory initialRelayers,
        Deployment memory d
    ) internal pure {
        console2.log("=== AchSwap Arc Mainnet (5042) V3 Deployment ===");
        console2.log("Safe Owner / FeeRecipient:", arcSafe);
        console2.log("Operator (EOA):           ", arcOperator);
        console2.log("AchRouteExecutorV3:       ", address(d.routeExecutor));
        console2.log("AchSponsoredExecutorV4:   ", address(d.sponsoredExecutor));
        console2.log("Adapter 2 (V2 Pair, 4):   ", address(d.v2Adapter));
        console2.log("Adapter 3 (V3/Slip, 13):  ", address(d.v3Adapter));
        console2.log("Adapter 4 (Uniswap V4):   ", address(d.v4Adapter));
        console2.log("Adapter 5 (Lunya):        ", address(d.lunyaAdapter));
        console2.log("Adapter 6 (Virtuals):     ", address(d.virtualsAdapter));
        console2.log("Adapter 8 (Infinity CL):  ", address(d.infinityCLAdapter));
        console2.log("Initial relayers wired:   ", initialRelayers.length);
        console2.log("Status: LIVE & SEALED (adapters 2,3,4,5,6,8 active; gasless allowlists & bootstrap sealed).");
        console2.log("Safe-only governance: all future activateAdapter, unpause, disableAdapter,");
        console2.log("  gasless allowlist additions, setOperator, and fee/recipient changes require ARC_SAFE.");
    }
}
