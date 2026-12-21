// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AchFeeTaker} from "../src/AchFeeTaker.sol";
import {AchLimitFiller} from "../src/AchLimitFiller.sol";

/**
 * @title DeployBaseLimitOrders
 * @notice Atomic deployment script for Base Mainnet (chain 8453):
 *         Reuses canonical audited 1inch Limit Order Protocol v4 (`0x1111…2A65`) and deploys:
 *         1. `AchFeeTaker` bound to canonical `0x1111…2A65` (`owner = Safe`, `Ownable2Step`, `WETH9 = 0x4200…0006`).
 *         2. `AchLimitFiller` allowlisting ONLY `AchRouteExecutorBase` + `KyberSwap` (`owner = Safe`,
 *            containment `operator = 0x5820…DC11`, initial keepers = AchSwap relayers).
 *
 * Env vars:
 * - `LIMIT_KEEPER_ADDRESS` (optional): Extra dedicated keeper EOA to include alongside default relayers.
 */
contract DeployBaseLimitOrders is Script {
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant OPERATOR = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;
    address internal constant RELAYER_1 = 0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC;
    address internal constant RELAYER_2 = 0x6e0df2d65d309b55B217B5237657302386E75584;
    address internal constant BASE_CANONICAL_LOP_V4 = 0x111111125421cA6dc452d289314280a0f8842A65;
    address internal constant BASE_EXECUTOR = 0x57F8C5C1950E70162778EE9643A9455D830407e1;
    address internal constant KYBER_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;
    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;

    function run() external {
        require(block.chainid == 8453, "Must run on Base Mainnet (8453)");
        require(BASE_CANONICAL_LOP_V4.code.length > 20_000, "Canonical 1inch LOP v4 missing");
        require(BASE_EXECUTOR.code.length > 0, "AchRouteExecutorBase missing");
        require(KYBER_ROUTER.code.length > 0, "KyberSwap router missing");
        require(BASE_WETH.code.length > 0, "Base WETH9 missing");
        require(SAFE.code.length > 0, "Safe multisig missing");

        address extraKeeper = vm.envOr("LIMIT_KEEPER_ADDRESS", address(0));
        address[] memory initialKeepers = new address[](extraKeeper != address(0) ? 3 : 2);
        initialKeepers[0] = RELAYER_1;
        initialKeepers[1] = RELAYER_2;
        if (extraKeeper != address(0)) initialKeepers[2] = extraKeeper;

        vm.startBroadcast();
        AchFeeTaker feeTaker = new AchFeeTaker(BASE_CANONICAL_LOP_V4, IERC20(address(0)), BASE_WETH, SAFE);
        require(feeTaker.owner() == SAFE, "FeeTaker owner != Safe");

        AchLimitFiller filler = new AchLimitFiller(
            BASE_CANONICAL_LOP_V4, BASE_EXECUTOR, KYBER_ROUTER, initialKeepers, OPERATOR, SAFE
        );
        require(filler.owner() == SAFE, "Filler owner != Safe");
        require(filler.operator() == OPERATOR, "Filler operator mismatch");
        require(filler.isKeeper(RELAYER_1) && filler.isKeeper(RELAYER_2), "Filler relayer keepers missing");
        require(filler.ACH_ROUTE_EXECUTOR() == BASE_EXECUTOR, "Filler executor mismatch");
        require(filler.KYBER_ROUTER() == KYBER_ROUTER, "Filler Kyber mismatch");
        vm.stopBroadcast();

        console2.log("=== Base Mainnet (8453) Limit Orders Deployed ===");
        console2.log("Canonical 1inch LOP v4:", BASE_CANONICAL_LOP_V4);
        console2.log("AchFeeTaker:           ", address(feeTaker));
        console2.log("AchLimitFiller:        ", address(filler));
        console2.log("Safe Owner:            ", SAFE);
        console2.log("Containment Operator:  ", OPERATOR);
        console2.log("Keeper 1 (Relayer 1):  ", RELAYER_1);
        console2.log("Keeper 2 (Relayer 2):  ", RELAYER_2);
    }
}
