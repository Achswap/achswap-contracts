// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {IPermit2WitnessV3} from "../src/v3/interfaces/IPermit2WitnessV3.sol";
import {AchSponsoredExecutorV5} from "../src/v3/AchSponsoredExecutorV5.sol";

/// @title DeployArcSponsoredV5
/// @notice Arc Mainnet (chain 5042) ATOMIC 1-TRANSACTION deployment script for AchSponsoredExecutorV5
///         (zero-approval-tx exact-amount atomic EIP-2612 permit + Permit2 witness gasless executor).
/// @dev Dry-run: `FOUNDRY_CONFIG=foundry.v3.toml forge script script/DeployArcSponsoredV5.s.sol --rpc-url https://rpc.mainnet.arc.io`
///      All allowlists (USDC 0x3600, EURC, cirBTC; AchRouteExecutorV3, Kyber, LI.FI; Relayer 1 & Relayer 2)
///      are wired atomically in the constructor with zero unsealed bootstrap window. From block 0, all additive
///      governance and `unpause()` are strictly `ARC_SAFE` (`onlyOwner`); `ARC_OPERATOR` is containment-only.
contract DeployArcSponsoredV5 is Script {
    uint256 public constant ARC_CHAIN_ID = 5042;

    // ── Verified Arc Mainnet (5042) Addresses ──
    address public constant DEFAULT_ARC_SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    address public constant EURC = 0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1;
    address public constant CIRBTC = 0x171A4217b86A807A64eB94757Db6849fb4bDbAA0;

    address public constant ROUTE_EXECUTOR_V3 = 0xC78789b1c32DF7Dc2d92CE5795777AC5F3E0c1Cb;
    address public constant KYBER_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;
    address public constant LIFI_DIAMOND = 0xA4072583658Fae592A3506A42431cb6316a8d40b;

    address public constant RELAYER_1 = 0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC;
    address public constant RELAYER_2 = 0x6e0df2d65d309b55B217B5237657302386E75584;

    function run() external returns (AchSponsoredExecutorV5 deployed) {
        address arcSafe = vm.envOr("ARC_SAFE", DEFAULT_ARC_SAFE);
        address arcOperator = vm.envOr("ARC_OPERATOR", msg.sender);
        address[] memory defaultRelayers = _defaultRelayers();
        address[] memory initialRelayers = vm.envOr("ARC_RELAYERS", ",", defaultRelayers);
        preflight(arcSafe, arcOperator, initialRelayers);

        vm.startBroadcast(arcOperator);
        deployed = _deploy(arcSafe, arcOperator, initialRelayers);
        vm.stopBroadcast();

        _verifyPostState(deployed, arcSafe, arcOperator, initialRelayers);
        _logDeployment(arcSafe, arcOperator, initialRelayers, deployed);
    }

    function preflight(address arcSafe, address arcOperator, address[] memory initialRelayers) public view {
        require(block.chainid == ARC_CHAIN_ID, "wrong chainId (expected 5042)");
        require(arcSafe != address(0) && arcSafe.code.length != 0, "ARC_SAFE must be deployed Safe");
        require(arcOperator != address(0), "ARC_OPERATOR must be nonzero");
        require(initialRelayers.length > 0, "ARC_RELAYERS must be non-empty");
        for (uint256 i; i < initialRelayers.length; ++i) {
            require(initialRelayers[i] != address(0), "relayer address must be nonzero");
        }
        require(PERMIT2.code.length != 0, "missing Permit2");
        require(IPermit2WitnessV3(PERMIT2).DOMAIN_SEPARATOR() != bytes32(0), "bad Permit2 DOMAIN_SEPARATOR");
        require(USDC_NATIVE.code.length != 0 && IERC20Permit(USDC_NATIVE).DOMAIN_SEPARATOR() != bytes32(0), "bad USDC permit");
        require(EURC.code.length != 0 && IERC20Permit(EURC).DOMAIN_SEPARATOR() != bytes32(0), "bad EURC permit");
        require(CIRBTC.code.length != 0 && IERC20Permit(CIRBTC).DOMAIN_SEPARATOR() != bytes32(0), "bad cirBTC permit");
        // Verify nonces() view succeeds on all 3 sponsored inputs
        IERC20Permit(USDC_NATIVE).nonces(address(1));
        IERC20Permit(EURC).nonces(address(1));
        IERC20Permit(CIRBTC).nonces(address(1));
        require(ROUTE_EXECUTOR_V3.code.length != 0, "missing AchRouteExecutorV3");
        require(KYBER_ROUTER.code.length != 0, "missing Kyber router");
        require(LIFI_DIAMOND.code.length != 0, "missing LI.FI diamond");
    }

    function _defaultRelayers() internal pure returns (address[] memory relayers) {
        relayers = new address[](2);
        relayers[0] = RELAYER_1;
        relayers[1] = RELAYER_2;
    }

    function _deploy(address arcSafe, address arcOperator, address[] memory initialRelayers)
        internal
        returns (AchSponsoredExecutorV5 exec)
    {
        address[] memory inputs = new address[](3);
        inputs[0] = USDC_NATIVE;
        inputs[1] = EURC;
        inputs[2] = CIRBTC;

        address[] memory targets = new address[](3);
        targets[0] = ROUTE_EXECUTOR_V3;
        targets[1] = KYBER_ROUTER;
        targets[2] = LIFI_DIAMOND;

        address[] memory spenders = new address[](3);
        spenders[0] = ROUTE_EXECUTOR_V3;
        spenders[1] = KYBER_ROUTER;
        spenders[2] = LIFI_DIAMOND;

        // Single atomic constructor deployment: zero bootstrap window!
        exec = new AchSponsoredExecutorV5(
            PERMIT2,
            arcSafe,
            arcOperator,
            inputs,
            targets,
            spenders,
            initialRelayers
        );
    }

    function _verifyPostState(
        AchSponsoredExecutorV5 exec,
        address arcSafe,
        address arcOperator,
        address[] memory initialRelayers
    ) internal view {
        require(exec.owner() == arcSafe, "owner mismatch");
        require(exec.operator() == arcOperator, "operator mismatch");
        require(!exec.paused(), "unexpectedly paused");
        require(exec.relayerEnforcement(), "relayerEnforcement disabled");
        require(address(exec.PERMIT2()) == PERMIT2, "permit2 mismatch");
        require(exec.getRelayers().length == initialRelayers.length && exec.getRelayers().length > 0, "relayer count mismatch");
        require(exec.isInputToken(USDC_NATIVE) && exec.isInputToken(EURC) && exec.isInputToken(CIRBTC), "inputs missing");
        require(
            exec.isExecutionTarget(ROUTE_EXECUTOR_V3) && exec.isExecutionTarget(KYBER_ROUTER)
                && exec.isExecutionTarget(LIFI_DIAMOND),
            "targets missing"
        );
        require(
            exec.isApprovalTarget(ROUTE_EXECUTOR_V3) && exec.isApprovalTarget(KYBER_ROUTER)
                && exec.isApprovalTarget(LIFI_DIAMOND),
            "spenders missing"
        );
        for (uint256 i; i < initialRelayers.length; ++i) {
            require(exec.isRelayer(initialRelayers[i]), "relayer missing");
        }
    }

    function _logDeployment(
        address arcSafe,
        address arcOperator,
        address[] memory initialRelayers,
        AchSponsoredExecutorV5 exec
    ) internal pure {
        console2.log("=== Arc Mainnet (5042) AchSponsoredExecutorV5 Atomic 1-Tx Deployment ===");
        console2.log("ARC_SAFE (owner)       :", arcSafe);
        console2.log("ARC_OPERATOR           :", arcOperator);
        console2.log("AchSponsoredExecutorV5 :", address(exec));
        console2.log("Relayers count         :", initialRelayers.length);
    }
}
