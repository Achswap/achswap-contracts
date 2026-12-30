// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AchPQSignatureEnforcer} from "../src/AchPQSignatureEnforcer.sol";

/// @notice Deploys the immutable, zero-admin `AchPQSignatureEnforcer` (MetaMask Delegation
///         Framework v1.3.0 ICaveatEnforcer) on Arc Mainnet (chainId 5042).
contract DeployArcPQSignatureEnforcer is Script {
    uint256 internal constant ARC_MAINNET_CHAIN_ID = 5042;

    /// @notice MetaMask Delegation Framework v1.3.0 DelegationManager deployed on Arc Mainnet.
    address internal constant ARC_DELEGATION_MANAGER = 0xdb9B1e94B5b69Df7e401DDbedE43491141047dB3;

    function run() external returns (AchPQSignatureEnforcer enforcer) {
        require(block.chainid == ARC_MAINNET_CHAIN_ID, "Must deploy on Arc Mainnet (5042)");
        require(ARC_DELEGATION_MANAGER.code.length > 0, "DelegationManager missing bytecode");

        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);

        vm.startBroadcast(deployerKey);
        enforcer = new AchPQSignatureEnforcer(ARC_DELEGATION_MANAGER);
        vm.stopBroadcast();

        require(address(enforcer).code.length > 0, "Empty deployed bytecode");
        require(enforcer.delegationManager() == ARC_DELEGATION_MANAGER, "Unexpected DelegationManager");
        require(enforcer.CANONICAL_TERMS_LENGTH() == 160, "Unexpected terms length");
        require(enforcer.MODE_PINNED() == 0, "Unexpected MODE_PINNED");
        require(enforcer.MODE_ACHSWAP_REGISTRY() == 1, "Unexpected MODE_ACHSWAP_REGISTRY");
        require(enforcer.MODE_CIRCLE_PQ_REGISTRY() == 2, "Unexpected MODE_CIRCLE_PQ_REGISTRY");
        require(
            enforcer.CIRCLE_SCHEME_SLH_DSA_SHA2_128S()
                == 0x0000000000000000000000000000000000000000020000000000000000010001,
            "Unexpected Circle SLH-DSA scheme"
        );
        require(
            keccak256(bytes(enforcer.PURPOSE_DELEGATION_EXEC()))
                == keccak256("ACH_PQ_AGENT_DELEGATION_EXEC"),
            "Unexpected execution purpose"
        );

        console2.log("Deployer:", deployer);
        console2.log("DelegationManager:", ARC_DELEGATION_MANAGER);
        console2.log("AchPQSignatureEnforcer:", address(enforcer));
    }
}
