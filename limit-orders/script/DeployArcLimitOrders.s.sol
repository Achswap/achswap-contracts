// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "@1inch/solidity-utils/contracts/interfaces/IWETH.sol";

import {AchLimitOrderProtocol} from "../src/AchLimitOrderProtocol.sol";
import {AchFeeTaker} from "../src/AchFeeTaker.sol";
import {AchLimitFiller} from "../src/AchLimitFiller.sol";

interface ICreateX {
    function deployCreate2(bytes32 salt, bytes memory initCode) external payable returns (address newContract);
    function computeCreate2Address(bytes32 salt, bytes32 initCodeHash) external view returns (address computedAddress);
}

/**
 * @title DeployArcLimitOrders
 * @notice Atomic deployment script for Arc Mainnet (chain 5042):
 *         1. `AchLimitOrderProtocol` ("AchSwap Limit Orders" v4) at mined 8-leading-zero
 *            (`0x00000000889E…`) CreateX guarded vanity address (`owner = Safe`).
 *         2. `AchFeeTaker` bound to the vanity LOP address (`owner = Safe`, `Ownable2Step`, 0.05% -> Safe).
 *         3. `AchLimitFiller` allowlisting ONLY `AchRouteExecutorV3` + `KyberSwap` (`owner = Safe`,
 *            containment `operator = 0x5820…DC11`, initial keepers = AchSwap relayers).
 *
 * Env vars:
 * - `ARC_LOP_CREATEX_SALT` (required): Mined 32-byte permissioned CreateX salt (`bytes20(deployer) ++ 0x00 ++ bytes11(nonce)`).
 * - `LIMIT_KEEPER_ADDRESS` (optional): Extra dedicated keeper EOA to include alongside default relayers.
 */
contract DeployArcLimitOrders is Script {
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant OPERATOR = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;
    address internal constant RELAYER_1 = 0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC;
    address internal constant RELAYER_2 = 0x6e0df2d65d309b55B217B5237657302386E75584;
    address internal constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;
    address internal constant ARC_EXECUTOR_V3 = 0xC78789b1c32DF7Dc2d92CE5795777AC5F3E0c1Cb;
    address internal constant KYBER_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;
    address internal constant ARC_UNSUPPORTED_WETH = 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f;

    function run() external {
        require(block.chainid == 5042, "Must run on Arc Mainnet (5042)");
        require(CREATEX.code.length > 0, "CreateX missing");
        require(ARC_EXECUTOR_V3.code.length > 0, "AchRouteExecutorV3 missing");
        require(KYBER_ROUTER.code.length > 0, "KyberSwap router missing");
        require(SAFE.code.length > 0, "Safe multisig missing");

        bytes32 salt = vm.envBytes32("ARC_LOP_CREATEX_SALT");
        address deployer = address(bytes20(salt));
        require(deployer != address(0), "Salt deployer prefix is zero");
        require(salt[20] == 0x00, "Salt byte 20 must be 0x00");

        address extraKeeper = vm.envOr("LIMIT_KEEPER_ADDRESS", address(0));
        address[] memory initialKeepers = new address[](extraKeeper != address(0) ? 3 : 2);
        initialKeepers[0] = RELAYER_1;
        initialKeepers[1] = RELAYER_2;
        if (extraKeeper != address(0)) initialKeepers[2] = extraKeeper;

        bytes memory initCode = abi.encodePacked(
            type(AchLimitOrderProtocol).creationCode,
            abi.encode(IWETH(ARC_UNSUPPORTED_WETH), SAFE)
        );
        bytes32 initCodeHash = keccak256(initCode);
        bytes32 guardedSalt = keccak256(abi.encode(deployer, salt));
        address predicted = ICreateX(CREATEX).computeCreate2Address(guardedSalt, initCodeHash);
        require((uint160(predicted) >> 128) == 0, "Predicted address must have >= 8 leading zeros");

        // Enforce that Foundry broadcasts using the exact deployer committed inside `salt`.
        vm.startBroadcast(deployer);
        address lopAddr = ICreateX(CREATEX).deployCreate2(salt, initCode);
        require(lopAddr == predicted, "CreateX deployed address mismatch");

        AchLimitOrderProtocol lop = AchLimitOrderProtocol(payable(lopAddr));
        require(lop.owner() == SAFE, "LOP owner != Safe");

        AchFeeTaker feeTaker = new AchFeeTaker(lopAddr, IERC20(address(0)), ARC_UNSUPPORTED_WETH, SAFE);
        require(feeTaker.owner() == SAFE, "FeeTaker owner != Safe");

        AchLimitFiller filler = new AchLimitFiller(
            lopAddr, ARC_EXECUTOR_V3, KYBER_ROUTER, initialKeepers, OPERATOR, SAFE
        );
        require(filler.owner() == SAFE, "Filler owner != Safe");
        require(filler.operator() == OPERATOR, "Filler operator mismatch");
        require(filler.isKeeper(RELAYER_1) && filler.isKeeper(RELAYER_2), "Filler relayer keepers missing");
        require(filler.ACH_ROUTE_EXECUTOR() == ARC_EXECUTOR_V3, "Filler executor mismatch");
        require(filler.KYBER_ROUTER() == KYBER_ROUTER, "Filler Kyber mismatch");
        vm.stopBroadcast();

        console2.log("=== Arc Mainnet (5042) Limit Orders Deployed ===");
        console2.log("AchLimitOrderProtocol:", lopAddr);
        console2.log("AchFeeTaker:          ", address(feeTaker));
        console2.log("AchLimitFiller:       ", address(filler));
        console2.log("Safe Owner:           ", SAFE);
        console2.log("Containment Operator: ", OPERATOR);
        console2.log("Keeper 1 (Relayer 1): ", RELAYER_1);
        console2.log("Keeper 2 (Relayer 2): ", RELAYER_2);
    }
}
