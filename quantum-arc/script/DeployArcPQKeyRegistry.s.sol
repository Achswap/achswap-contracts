// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AchPQKeyRegistry} from "../src/AchPQKeyRegistry.sol";

/// @notice Deploys the zero-custody, immutable `AchPQKeyRegistry` sandbox on Arc Mainnet (chainId 5042).
contract DeployArcPQKeyRegistry is Script {
    uint256 internal constant ARC_MAINNET_CHAIN_ID = 5042;

    function run() external returns (AchPQKeyRegistry registry) {
        require(block.chainid == ARC_MAINNET_CHAIN_ID, "Must deploy on Arc Mainnet (5042)");

        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);

        vm.startBroadcast(deployerKey);
        registry = new AchPQKeyRegistry();
        vm.stopBroadcast();

        require(address(registry).code.length > 0, "Empty deployed bytecode");
        require(
            keccak256(bytes(registry.PURPOSE_REGISTER_POP())) == keccak256("ACH_PQ_KEY_REGISTER_POP"),
            "Unexpected register purpose"
        );
        require(
            keccak256(bytes(registry.PURPOSE_ATTEST())) == keccak256("ACH_PQ_ATTESTATION"),
            "Unexpected attest purpose"
        );

        console2.log("Deployer:", deployer);
        console2.log("AchPQKeyRegistry:", address(registry));
    }
}
