// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {IPermit2WitnessBase} from "../src/interfaces/IPermit2WitnessBase.sol";
import {AchSponsoredExecutorBaseV5} from "../src/AchSponsoredExecutorBaseV5.sol";

/// @title DeployBaseSponsoredV5
/// @notice Base Mainnet (chain 8453) ATOMIC 1-TRANSACTION deployment script for AchSponsoredExecutorBaseV5
///         (zero-approval-tx exact-amount atomic EIP-2612 permit + Permit2 witness gasless executor).
/// @dev Dry-run: `forge script script/DeployBaseSponsoredV5.s.sol --rpc-url https://mainnet.base.org`
///      All allowlists (USDC, EURC, cbBTC — strictly 0-approval; AchRouteExecutorBase, KyberSwap, LI.FI Diamond;
///      Relayer 1 & Relayer 2) are wired atomically in the constructor with zero unsealed bootstrap window.
///      From block 0, all additive governance and `unpause()` are strictly `SAFE_OWNER` (`onlyOwner`);
///      `OPERATOR` is containment-only (`pause()`, `remove*`).
contract DeployBaseSponsoredV5 is Script {
    uint256 public constant BASE_CHAIN_ID = 8453;

    // ── Verified Base Mainnet (8453) Addresses ──
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public constant SAFE_OWNER = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address public constant OPERATOR = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    // Sponsored 0-approval inputs (strictly USDC, EURC, cbBTC — no cbETH)
    address public constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address public constant EURC = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;
    address public constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;

    // Execution & approval targets
    address public constant ROUTE_EXECUTOR_BASE = 0x57F8C5C1950E70162778EE9643A9455D830407e1;
    address public constant KYBER_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;
    address public constant LIFI_DIAMOND = 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;

    // Allowlisted relayers
    address public constant RELAYER_1 = 0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC;
    address public constant RELAYER_2 = 0x6e0df2d65d309b55B217B5237657302386E75584;

    function run() external returns (AchSponsoredExecutorBaseV5 deployed) {
        address baseSafe = vm.envOr("BASE_SAFE", SAFE_OWNER);
        address baseOperator = vm.envOr("BASE_OPERATOR", OPERATOR);
        address[] memory defaultRelayers = _defaultRelayers();
        address[] memory initialRelayers = vm.envOr("BASE_RELAYERS", ",", defaultRelayers);
        preflight(baseSafe, baseOperator, initialRelayers);

        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        if (pk != 0) {
            vm.startBroadcast(pk);
        } else {
            vm.startBroadcast();
        }
        deployed = _deploy(baseSafe, baseOperator, initialRelayers);
        vm.stopBroadcast();

        _verifyPostState(deployed, baseSafe, baseOperator, initialRelayers);
        _logDeployment(baseSafe, baseOperator, initialRelayers, deployed);
    }

    function preflight(address baseSafe, address baseOperator, address[] memory initialRelayers) public view {
        require(block.chainid == BASE_CHAIN_ID, "wrong chainId (expected 8453)");
        require(baseSafe != address(0) && baseSafe.code.length != 0, "SAFE_OWNER must be deployed Safe");
        require(baseOperator != address(0), "OPERATOR must be nonzero");
        require(baseSafe != baseOperator, "SAFE_OWNER must differ from OPERATOR");
        require(initialRelayers.length > 0, "initialRelayers must be non-empty");
        for (uint256 i; i < initialRelayers.length; ++i) {
            require(initialRelayers[i] != address(0), "relayer address must be nonzero");
        }
        require(PERMIT2.code.length != 0, "missing Permit2");
        require(IPermit2WitnessBase(PERMIT2).DOMAIN_SEPARATOR() != bytes32(0), "bad Permit2 DOMAIN_SEPARATOR");
        require(USDC.code.length != 0 && IERC20Permit(USDC).DOMAIN_SEPARATOR() != bytes32(0), "bad USDC permit");
        require(EURC.code.length != 0 && IERC20Permit(EURC).DOMAIN_SEPARATOR() != bytes32(0), "bad EURC permit");
        require(CBBTC.code.length != 0 && IERC20Permit(CBBTC).DOMAIN_SEPARATOR() != bytes32(0), "bad cbBTC permit");
        // Verify nonces() view succeeds on all 3 sponsored inputs
        IERC20Permit(USDC).nonces(address(1));
        IERC20Permit(EURC).nonces(address(1));
        IERC20Permit(CBBTC).nonces(address(1));
        require(ROUTE_EXECUTOR_BASE.code.length != 0, "missing AchRouteExecutorBase");
        require(KYBER_ROUTER.code.length != 0, "missing Kyber router");
        require(LIFI_DIAMOND.code.length != 0, "missing LI.FI diamond");
    }

    function _defaultRelayers() internal pure returns (address[] memory relayers) {
        relayers = new address[](2);
        relayers[0] = RELAYER_1;
        relayers[1] = RELAYER_2;
    }

    function _deploy(address baseSafe, address baseOperator, address[] memory initialRelayers)
        internal
        returns (AchSponsoredExecutorBaseV5 exec)
    {
        address[] memory inputs = new address[](3);
        inputs[0] = USDC;
        inputs[1] = EURC;
        inputs[2] = CBBTC;

        address[] memory targets = new address[](3);
        targets[0] = ROUTE_EXECUTOR_BASE;
        targets[1] = KYBER_ROUTER;
        targets[2] = LIFI_DIAMOND;

        address[] memory spenders = new address[](3);
        spenders[0] = ROUTE_EXECUTOR_BASE;
        spenders[1] = KYBER_ROUTER;
        spenders[2] = LIFI_DIAMOND;

        // Single atomic constructor deployment: zero bootstrap window!
        exec = new AchSponsoredExecutorBaseV5(
            PERMIT2,
            baseSafe,
            baseOperator,
            inputs,
            targets,
            spenders,
            initialRelayers
        );
    }

    function _verifyPostState(
        AchSponsoredExecutorBaseV5 exec,
        address baseSafe,
        address baseOperator,
        address[] memory initialRelayers
    ) internal view {
        require(block.chainid == BASE_CHAIN_ID, "wrong chainId (expected 8453)");
        require(exec.owner() == baseSafe, "owner mismatch");
        require(exec.operator() == baseOperator, "operator mismatch");
        require(!exec.paused(), "unexpectedly paused");
        require(exec.relayerEnforcement(), "relayerEnforcement disabled");
        require(address(exec.PERMIT2()) == PERMIT2, "permit2 mismatch");
        require(exec.getInputTokens().length == 3, "input count mismatch");
        require(exec.isInputToken(USDC) && exec.isInputToken(EURC) && exec.isInputToken(CBBTC), "inputs missing");
        require(exec.getExecutionTargets().length == 3, "target count mismatch");
        require(
            exec.isExecutionTarget(ROUTE_EXECUTOR_BASE) && exec.isExecutionTarget(KYBER_ROUTER)
                && exec.isExecutionTarget(LIFI_DIAMOND),
            "targets missing"
        );
        require(exec.getApprovalTargets().length == 3, "spender count mismatch");
        require(
            exec.isApprovalTarget(ROUTE_EXECUTOR_BASE) && exec.isApprovalTarget(KYBER_ROUTER)
                && exec.isApprovalTarget(LIFI_DIAMOND),
            "spenders missing"
        );
        require(
            exec.getRelayers().length == initialRelayers.length && exec.getRelayers().length > 0,
            "relayer count mismatch"
        );
        for (uint256 i; i < initialRelayers.length; ++i) {
            require(exec.isRelayer(initialRelayers[i]), "relayer missing");
        }
    }

    function _logDeployment(
        address baseSafe,
        address baseOperator,
        address[] memory initialRelayers,
        AchSponsoredExecutorBaseV5 exec
    ) internal pure {
        console2.log("=== Base Mainnet (8453) AchSponsoredExecutorBaseV5 Atomic 1-Tx Deployment ===");
        console2.log("SAFE_OWNER (owner)         :", baseSafe);
        console2.log("OPERATOR (containment)     :", baseOperator);
        console2.log("AchSponsoredExecutorBaseV5 :", address(exec));
        console2.log("Relayers count             :", initialRelayers.length);
    }
}
