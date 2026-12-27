// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console2} from "forge-std/Script.sol";
import {AchStopPrice} from "../src/AchStopPrice.sol";
import {AchStopPairs} from "./AchStopPairs.sol";

/**
 * @title VerifyAchStopPrice
 * @notice Checks the deployed `AchStopPrice` against this repository. Run it on both chains after the deployment and
 *         before anything uses the address: the address alone does not prove what code or which list is behind it.
 *
 * It deploys the same source with the same arguments inside the simulation and compares the code byte for byte, then the
 * owner and every pair. It sends nothing and needs no key. Only the compiler's metadata hash at the end of the code is
 * left out: it contains the folder of the build and the line endings, so it differs on every computer.
 */
contract VerifyAchStopPrice is Script {
    function run() external {
        (address sequencer, uint256 wait, AchStopPrice.Pair[] memory pairs) = AchStopPairs.forChain(block.chainid);
        AchStopPrice deployed = AchStopPrice(AchStopPairs.EXPECTED);
        require(address(deployed).code.length > 0, "Nothing is deployed at the planned address");
        AchStopPrice ours = new AchStopPrice(AchStopPairs.SAFE, sequencer, wait, pairs);
        // The immutables (sequencer feed and wait) are part of the code, so this covers them too.
        require(_programHash(address(deployed)) == _programHash(address(ours)), "The deployed code is not this source");
        require(deployed.owner() == AchStopPairs.SAFE, "The owner is not the Safe");
        require(deployed.pendingOwner() == address(0), "Somebody else is about to become the owner");

        uint256 count = deployed.pairCount();
        require(count >= pairs.length, "Pairs are missing");
        for (uint256 id = 1; id <= pairs.length; ++id) {
            require(
                keccak256(abi.encode(deployed.pair(id))) == keccak256(abi.encode(ours.pair(id))),
                string.concat("Pair ", vm.toString(id), " differs from the list")
            );
            AchStopPrice.Reference memory ref = deployed.referencePrice(id);
            if (ref.state != AchStopPrice.State.Ok) console2.log("Pair without a usable price right now:", id, uint256(ref.state));
            else console2.log("Pair, price x 1e6:", id, ref.sellAnswer * 1e6 / ref.buyAnswer);
        }
        if (count > pairs.length) console2.log("Pairs added since the deployment, check them by hand:", count - pairs.length);
        console2.log("AchStopPrice is this source, owned by the Safe, on chain", block.chainid);
    }

    /// @dev The hash of a contract's code without its metadata, whose length is in the last two bytes.
    function _programHash(address target) private view returns (bytes32) {
        bytes memory code = target.code;
        uint256 length = code.length;
        uint256 metadata = (uint256(uint8(code[length - 2])) << 8) + uint8(code[length - 1]) + 2;
        require(metadata < length, "No metadata at the end of the code");
        assembly ("memory-safe") {
            mstore(code, sub(length, metadata))
        }
        return keccak256(code);
    }
}
