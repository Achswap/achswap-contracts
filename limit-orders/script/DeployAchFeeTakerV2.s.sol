// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AchFeeTakerV2} from "../src/AchFeeTakerV2.sol";

interface ICreateX {
    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address newContract);
    function computeCreate3Address(bytes32 salt) external view returns (address computedAddress);
}

/**
 * @title DeployAchFeeTakerV2
 * @notice Deterministically deploys governed `AchFeeTakerV2` (initial 0.01% = 10/1e5, max cap
 *         0.50% = 500/1e5, immediate deployer/Safe fee decreases, Safe-approved 48h timelock +
 *         release for increases) at the EXACT SAME `0x00000000…` vanity address across Arc Mainnet
 *         (5042), Base Mainnet (8453), and any future EVM chain via CreateX `deployCreate3`.
 *
 * Existing `AchLimitOrderProtocol` and `AchLimitFiller` contracts are reused unchanged so
 * makers need zero new token approvals.
 *
 * Env vars:
 * - `FEETAKER_V2_CREATEX_SALT` (required): Mined 32-byte permissioned cross-chain CreateX salt
 *   (`bytes20(deployer) ++ 0x00 ++ bytes11(nonce)`).
 */
contract DeployAchFeeTakerV2 is Script {
    address internal constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant PROPOSER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    address internal constant ARC_LOP = 0x00000000889E547Cee4774354dF428D4eD9C2aeB;
    address internal constant ARC_UNSUPPORTED_WETH = 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f;

    address internal constant BASE_LOP = 0x111111125421cA6dc452d289314280a0f8842A65;
    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;

    uint16 internal constant INITIAL_FEE_1E5 = 10; // 0.01% (1 bp)

    function run() external {
        address lop;
        address weth;
        string memory label;

        if (block.chainid == 5042) {
            lop = ARC_LOP;
            weth = ARC_UNSUPPORTED_WETH;
            label = "Arc Mainnet (5042)";
        } else if (block.chainid == 8453) {
            lop = BASE_LOP;
            weth = BASE_WETH;
            label = "Base Mainnet (8453)";
        } else {
            revert("Unsupported chainId: expected 5042 (Arc) or 8453 (Base)");
        }

        require(CREATEX.code.length > 0, "CreateX missing");
        require(lop.code.length > 0, "LOP missing");
        require(SAFE.code.length > 0, "Safe multisig missing");

        bytes32 salt = vm.envBytes32("FEETAKER_V2_CREATEX_SALT");
        address deployer = address(bytes20(salt));
        require(deployer == PROPOSER, "Salt deployer prefix must match PROPOSER");
        require(salt[20] == 0x00, "Salt byte 20 must be 0x00 (cross-chain)");

        bytes32 guardedSalt = keccak256(abi.encode(deployer, salt));
        address predicted = ICreateX(CREATEX).computeCreate3Address(guardedSalt);
        require((uint160(predicted) >> 128) == 0, "Predicted address must start with 0x00000000");

        bytes memory initCode = abi.encodePacked(
            type(AchFeeTakerV2).creationCode,
            abi.encode(lop, IERC20(address(0)), weth, SAFE, PROPOSER, INITIAL_FEE_1E5)
        );

        vm.startBroadcast(deployer);
        address deployed = ICreateX(CREATEX).deployCreate3(salt, initCode);
        vm.stopBroadcast();

        require(deployed == predicted, "CreateX CREATE3 deployed address mismatch");

        AchFeeTakerV2 feeTaker = AchFeeTakerV2(payable(deployed));
        require(feeTaker.owner() == SAFE, "owner != Safe");
        require(feeTaker.feeProposer() == PROPOSER, "proposer mismatch");
        require(feeTaker.protocolFee1e5() == INITIAL_FEE_1E5, "initialFee1e5 mismatch");
        require(feeTaker.MAX_FEE_1E5() == 500, "MAX_FEE_1E5 mismatch");
        require(feeTaker.FEE_INCREASE_DELAY() == 48 hours, "FEE_INCREASE_DELAY mismatch");

        console2.log("=== AchFeeTakerV2 Deployed via CreateX CREATE3 ===");
        console2.log("Network:       ", label);
        console2.log("AchFeeTakerV2: ", deployed);
        console2.log("Salt:          ", vm.toString(salt));
        console2.log("LOP:           ", lop);
        console2.log("Safe Owner:    ", SAFE);
        console2.log("Fee Proposer:  ", PROPOSER);
        console2.log("Initial Fee1e5:", INITIAL_FEE_1E5);
    }
}
