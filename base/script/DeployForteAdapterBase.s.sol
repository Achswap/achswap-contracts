// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchForteAdapterBase} from "../src/adapters/AchForteAdapterBase.sol";

interface IForteLPTokenPreflight {
    function factoryAddress() external view returns (address);
}

interface IForteFactoryPreflight {
    function isByteCodeImmutable() external view returns (bool);
}

/// @title DeployForteAdapterBase
/// @notice Deploys `AchForteAdapterBase` (Adapter ID 27) for Forte Dynamic AMM on Base Mainnet (8453)
///         and atomically calls `AchRouteExecutorBase.scheduleAdapter(27, adapter)` in the same
///         broadcast to start the 48-hour Safe activation timelock (unless `SKIP_SCHEDULE=true`).
/// @dev Dry-run:
///        forge script script/DeployForteAdapterBase.s.sol --rpc-url https://base-rpc.publicnode.com \
///          --sender 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11
///      Broadcast + verify (from Base Operator EOA `0x5820...DC11` or Safe):
///        forge script script/DeployForteAdapterBase.s.sol --rpc-url https://base-rpc.publicnode.com \
///          --private-key <BASE_OPERATOR_PRIVATE_KEY> --broadcast \
///          --verify --verifier etherscan --etherscan-api-key $ETHERSCAN_API_KEY
contract DeployForteAdapterBase is Script {
    uint256 public constant BASE_CHAIN_ID = 8453;
    uint16 public constant ADAPTER_ID_FORTE = 27;

    address public constant BASE_EXECUTOR = 0x57F8C5C1950E70162778EE9643A9455D830407e1;
    address public constant FORTE_LP_TOKEN = 0x245d352067e2A06Fcdc8F8b63a0c330B2A713c70;
    address public constant FORTE_ALTBC_FACTORY = 0xd5a8965C648f0d0f0Dd5B15f042de5F32b3ff238;

    function run() external returns (AchForteAdapterBase adapter) {
        require(block.chainid == BASE_CHAIN_ID, "DeployForteAdapterBase: wrong chainId (expected 8453)");
        require(BASE_EXECUTOR.code.length > 0, "DeployForteAdapterBase: executor missing");
        require(FORTE_LP_TOKEN.code.length > 0, "DeployForteAdapterBase: Forte LPToken missing");
        require(
            IForteLPTokenPreflight(FORTE_LP_TOKEN).factoryAddress() == FORTE_ALTBC_FACTORY,
            "DeployForteAdapterBase: unexpected Forte factory"
        );
        require(
            IForteFactoryPreflight(FORTE_ALTBC_FACTORY).isByteCodeImmutable(),
            "DeployForteAdapterBase: Forte factory bytecode mutable"
        );

        AchRouteExecutorBase exec = AchRouteExecutorBase(payable(BASE_EXECUTOR));
        (address existingImpl, bool existingActive) = exec.adapters(ADAPTER_ID_FORTE);
        require(existingImpl == address(0) && !existingActive, "DeployForteAdapterBase: adapter 27 already registered");

        bool skipSchedule = vm.envOr("SKIP_SCHEDULE", false);
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));

        if (pk != 0) {
            vm.startBroadcast(pk);
        } else {
            vm.startBroadcast();
        }
        adapter = new AchForteAdapterBase(BASE_EXECUTOR, FORTE_LP_TOKEN);
        if (!skipSchedule) {
            // Reverts loudly on-chain (Unauthorized) if broadcast by an account other than owner/operator,
            // so the script never silently deploys without starting the 48-hour timelock.
            exec.scheduleAdapter(ADAPTER_ID_FORTE, address(adapter));
        }
        vm.stopBroadcast();

        require(adapter.executor() == BASE_EXECUTOR, "DeployForteAdapterBase: bad executor");
        require(address(adapter.lpToken()) == FORTE_LP_TOKEN, "DeployForteAdapterBase: bad lpToken");

        console2.log("=== AchForteAdapterBase (Adapter 27) ===");
        console2.log("Adapter:", address(adapter));
        console2.log("Executor:", BASE_EXECUTOR);
        console2.log("Forte LPToken:", FORTE_LP_TOKEN);

        if (!skipSchedule) {
            (address pendingImpl, uint48 validAt) = exec.pendingAdapters(ADAPTER_ID_FORTE);
            require(pendingImpl == address(adapter) && validAt > block.timestamp, "DeployForteAdapterBase: schedule failed");
            console2.log("Scheduled adapter 27:", pendingImpl);
            console2.log("Timelock unlocks at unix timestamp:", uint256(validAt));
        } else {
            console2.log("SKIP_SCHEDULE=true: schedule calldata (to BASE_EXECUTOR):");
            console2.logBytes(abi.encodeCall(AchRouteExecutorBase.scheduleAdapter, (ADAPTER_ID_FORTE, address(adapter))));
        }

        console2.log("Safe activate calldata after 48h (to BASE_EXECUTOR):");
        console2.logBytes(abi.encodeCall(AchRouteExecutorBase.activateAdapter, (ADAPTER_ID_FORTE)));
    }
}
