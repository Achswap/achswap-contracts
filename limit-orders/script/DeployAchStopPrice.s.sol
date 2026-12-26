// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console2} from "forge-std/Script.sol";
import {AchStopPrice} from "../src/AchStopPrice.sol";
import {AchStopPairs} from "./AchStopPairs.sol";

interface ICreateX {
    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address newContract);
    function computeCreate3Address(bytes32 salt) external view returns (address computedAddress);
}

interface ISymbol {
    function symbol() external view returns (string memory);
}

/**
 * @title DeployAchStopPrice
 * @notice Deploys `AchStopPrice` through CreateX `deployCreate3` at the same address on Arc (5042) and Base (8453).
 *
 * Without `--broadcast` this is a dry run: it checks the chain, the address and every setting, and reads a live price for
 * every pair. No environment variable is needed; the broadcast must come from `AchStopPairs.DEPLOYER`.
 */
contract DeployAchStopPrice is Script {
    address internal constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;

    function run() external {
        (address sequencer, uint256 wait, AchStopPrice.Pair[] memory pairs) = AchStopPairs.forChain(block.chainid);
        address safe = AchStopPairs.SAFE;
        address deployer = AchStopPairs.DEPLOYER;
        bytes32 salt = AchStopPairs.SALT;

        require(CREATEX.code.length > 0, "CreateX missing");
        require(safe.code.length > 0, "Safe multisig missing");
        require(address(bytes20(salt)) == deployer, "Salt deployer prefix must match DEPLOYER");
        require(salt[20] == 0x00, "Salt byte 20 must be 0x00 (cross-chain)");
        address predicted = ICreateX(CREATEX).computeCreate3Address(keccak256(abi.encode(deployer, salt)));
        require(predicted == AchStopPairs.EXPECTED, "Predicted address is not the expected one");
        require((uint160(predicted) >> 128) == 0, "Predicted address must start with 0x00000000");
        require(predicted.code.length == 0, "Already deployed on this chain");

        bytes memory initCode =
            abi.encodePacked(type(AchStopPrice).creationCode, abi.encode(safe, sequencer, wait, pairs));
        vm.startBroadcast(deployer);
        address deployed = ICreateX(CREATEX).deployCreate3(salt, initCode);
        vm.stopBroadcast();
        require(deployed == predicted, "CreateX CREATE3 deployed address mismatch");

        AchStopPrice stop = AchStopPrice(deployed);
        require(stop.owner() == safe && stop.pendingOwner() == address(0), "owner != Safe");
        require(stop.SEQUENCER_FEED() == sequencer && stop.SEQUENCER_WAIT() == wait, "sequencer mismatch");
        require(stop.pairCount() == pairs.length, "pair count mismatch");
        console2.log("AchStopPrice", deployed, "on chain", block.chainid);

        for (uint256 i; i < pairs.length; ++i) {
            AchStopPrice.Pair memory want = pairs[i];
            AchStopPrice.Entry memory got = stop.pair(i + 1);
            require(got.sellToken == want.sellToken && got.buyToken == want.buyToken, "token mismatch");
            require(got.sellFeed == want.sellFeed && got.buyFeed == want.buyFeed, "feed mismatch");
            require(got.sellMaxAge == want.sellMaxAge && got.buyMaxAge == want.buyMaxAge, "age mismatch");
            require(got.buyAnswerCap == want.buyAnswerCap, "cap mismatch");
            AchStopPrice.Reference memory ref = stop.referencePrice(i + 1);
            require(ref.state == AchStopPrice.State.Ok, "a pair has no usable price now");
            console2.log(
                string.concat(vm.toString(i + 1), " ", ISymbol(got.sellToken).symbol(), ", price x 1e6:"),
                ref.sellAnswer * 1e6 / ref.buyAnswer,
                "age (s):",
                block.timestamp - ref.sellUpdatedAt
            );
        }
    }
}
