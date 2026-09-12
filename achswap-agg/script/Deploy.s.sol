// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

// ════════════════════════════════════════════════════════════════════
//  AchSwap wrapped-native profile — Deploy Script
//  forge script script/Deploy.s.sol --rpc-url arc --broadcast
// ════════════════════════════════════════════════════════════════════
//
//  Provide dependency addresses through environment variables. This script intentionally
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
import "../src/AchFeeController.sol";

contract Deploy is Script {

    function liquidityDomain(uint8 protocol, address anchor) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(
            "ACHSWAP_LIQUIDITY_DOMAIN_V1", block.chainid, protocol, anchor
        ));
    }

    function run() external {
        address v2Router = vm.envAddress("V2_ROUTER");
        address v2Factory = vm.envAddress("V2_FACTORY");
        address v3Router = vm.envAddress("V3_ROUTER");
        address v3Factory = vm.envAddress("V3_FACTORY");
        address v3Quoter = vm.envAddress("V3_QUOTER");
        address wusdc = vm.envAddress("WUSDC");
        address poolManager = vm.envAddress("POOL_MANAGER");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");

        vm.startBroadcast();

        // 1. Shared fee governance + vault
        AchFeeController feeController = new AchFeeController(feeRecipient);
        console.log("AchFeeController:", address(feeController));
        AchVault vault = new AchVault();
        console.log("AchVault:", address(vault));

        // 2. Adapters — no deps on each other
        AchV2Adapter v2Adapter = new AchV2Adapter(v2Router, v2Factory, wusdc);
        console.log("AchV2Adapter:", address(v2Adapter));

        AchV3Adapter v3Adapter = new AchV3Adapter(v3Router, v3Factory, v3Quoter, wusdc);
        console.log("AchV3Adapter:", address(v3Adapter));

        AchV4Adapter v4Adapter = new AchV4Adapter(poolManager);
        console.log("AchV4Adapter:", address(v4Adapter));

        // 3. Quote engine — depends on adapters
        AchQuoteEngine quoteEngine = new AchQuoteEngine(address(feeController));
        quoteEngine.addAdapterWithMetadata(
            address(v2Adapter), 1, bytes32("ACHSWAP_V2"), liquidityDomain(1, v2Factory),
            v2Router, v2Factory, address(0), wusdc
        ); // idx 0
        quoteEngine.addAdapterWithMetadata(
            address(v3Adapter), 2, bytes32("ACHSWAP_V3"), liquidityDomain(2, v3Factory),
            v3Router, v3Factory, v3Quoter, wusdc
        ); // idx 1
        quoteEngine.addAdapterWithMetadata(
            address(v4Adapter), 3, bytes32("ACHSWAP_V4"), liquidityDomain(3, poolManager),
            address(0), address(0), address(0), address(0)
        ); // idx 2
        console.log("AchQuoteEngine:", address(quoteEngine));

        // 4. Execution router — depends on quoteEngine + vault
        AchExecutionRouter router = new AchExecutionRouter(
            address(quoteEngine), address(vault), address(feeController)
        );
        console.log("AchExecutionRouter:", address(router));

        // 5. Wire vault to router
        vault.setRouter(address(router));
        quoteEngine.setRouter(address(router));
        v2Adapter.setExecutor(address(router));
        v3Adapter.setExecutor(address(router));
        v4Adapter.setExecutor(address(router));

        vm.stopBroadcast();

        console.log("\n=== Deployment Complete ===");
        console.log("Fee Controller:", address(feeController));
        console.log("Vault:         ", address(vault));
        console.log("V2 Adapter:    ", address(v2Adapter));
        console.log("V3 Adapter:    ", address(v3Adapter));
        console.log("V4 Adapter:    ", address(v4Adapter));
        console.log("Quote Engine:  ", address(quoteEngine));
        console.log("Router:        ", address(router));
    }
}
