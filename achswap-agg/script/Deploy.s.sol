// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ════════════════════════════════════════════════════════════════════
//  AchSwap wrapped-native profile — Deploy Script
//  forge script script/Deploy.s.sol --rpc-url arc --broadcast
// ════════════════════════════════════════════════════════════════════
//
//  Fill in the addresses below before running. This script intentionally
//  supports only the single-WUSDC wrapped profile and does not deploy gasless.
//  Use scripts/deploy.js for arc-native or per-router wrapper profiles.
//  All existing Arc Testnet contracts stay as-is — nothing redeployed.
//
// ════════════════════════════════════════════════════════════════════

import "forge-std/Script.sol";
import "../src/AchVault.sol";
import "../src/AchV2Adapter.sol";
import "../src/AchV3Adapter.sol";
import "../src/AchV4Adapter.sol";
import "../src/AchQuoteEngine.sol";
import "../src/AchExecutionRouter.sol";

contract Deploy is Script {

    // ── Already deployed on Arc — DO NOT change ───────────────────────
    address constant V2_ROUTER   = address(0); // your AchSwap V2 router
    address constant V2_FACTORY  = address(0); // your AchSwap V2 factory
    address constant V3_ROUTER   = address(0); // your AchSwap V3 router
    address constant V3_FACTORY  = address(0); // your AchSwap V3 factory
    address constant V3_QUOTER   = address(0); // your AchSwap V3 quoter
    address constant WUSDC       = address(0); // WUSDC address on Arc
    address constant POOL_MANAGER = address(0); // V4 PoolManager (deploy separately first)
    // ─────────────────────────────────────────────────────────────────

    function run() external {
        vm.startBroadcast();

        // 1. Vault — no deps
        AchVault vault = new AchVault();
        console.log("AchVault:", address(vault));

        // 2. Adapters — no deps on each other
        AchV2Adapter v2Adapter = new AchV2Adapter(V2_ROUTER, V2_FACTORY, WUSDC);
        console.log("AchV2Adapter:", address(v2Adapter));

        AchV3Adapter v3Adapter = new AchV3Adapter(V3_ROUTER, V3_FACTORY, V3_QUOTER, WUSDC);
        console.log("AchV3Adapter:", address(v3Adapter));

        AchV4Adapter v4Adapter = new AchV4Adapter(POOL_MANAGER);
        console.log("AchV4Adapter:", address(v4Adapter));

        // 3. Quote engine — depends on adapters
        AchQuoteEngine quoteEngine = new AchQuoteEngine();
        quoteEngine.addAdapterWithMetadata(
            address(v2Adapter), 1, bytes32("ACHSWAP_V2"), V2_ROUTER, V2_FACTORY, address(0), WUSDC
        ); // idx 0
        quoteEngine.addAdapterWithMetadata(
            address(v3Adapter), 2, bytes32("ACHSWAP_V3"), V3_ROUTER, V3_FACTORY, V3_QUOTER, WUSDC
        ); // idx 1
        quoteEngine.addAdapterWithMetadata(
            address(v4Adapter), 3, bytes32("ACHSWAP_V4"), address(0), address(0), address(0), address(0)
        ); // idx 2
        console.log("AchQuoteEngine:", address(quoteEngine));

        // 4. Execution router — depends on quoteEngine + vault
        AchExecutionRouter router = new AchExecutionRouter(address(quoteEngine), address(vault));
        console.log("AchExecutionRouter:", address(router));

        // 5. Wire vault to router
        vault.setRouter(address(router));
        quoteEngine.setRouter(address(router));
        v2Adapter.setExecutor(address(router));
        v3Adapter.setExecutor(address(router));
        v4Adapter.setExecutor(address(router));

        vm.stopBroadcast();

        console.log("\n=== Deployment Complete ===");
        console.log("Vault:         ", address(vault));
        console.log("V2 Adapter:    ", address(v2Adapter));
        console.log("V3 Adapter:    ", address(v3Adapter));
        console.log("V4 Adapter:    ", address(v4Adapter));
        console.log("Quote Engine:  ", address(quoteEngine));
        console.log("Router:        ", address(router));
    }
}
