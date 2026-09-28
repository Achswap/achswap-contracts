/**
 * Whitelist management for AchSponsoredExecutor (gasless sponsorship only).
 *
 * No deployment happens here. The owner (expected to be a Safe) runs these
 * calls to curate:
 *   - allowedGaslessTokens  (input tokens eligible for sponsorship)
 *   - allowedTargets        (execution targets, e.g. external routers)
 *   - allowedApprovalTargets (spenders that may receive a temporary approval)
 *   - allowedRelayers       (sponsor wallets allowed to submit when enforced)
 *
 * Usage (Hardhat):
 *   EXECUTOR=0x... COMMAND=status \
 *     npx hardhat run scripts/manage-sponsored-executor.js --network <net>
 *
 *   EXECUTOR=0x... COMMAND=add-token ADDRESS=0x... \
 *     npx hardhat run scripts/manage-sponsored-executor.js --network <net>
 *
 * Commands:
 *   status                  print all current configuration
 *   add-token               ADDRESS=<token>
 *   remove-token            ADDRESS=<token>
 *   add-target              ADDRESS=<target>
 *   remove-target           ADDRESS=<target>
 *   add-spender             ADDRESS=<spender>
 *   remove-spender          ADDRESS=<spender>
 *   add-relayer             ADDRESS=<relayer>
 *   remove-relayer          ADDRESS=<relayer>
 *   set-relay-enforcement   VALUE=true|false
 *   pause
 *   unpause
 *
 * Write commands broadcast from the connected signer (must be the owner).
 * `status` is read-only. Set CONFIRM=YES to broadcast writes; otherwise the
 * script prints what it WOULD do (dry run).
 */
const hre = require("hardhat");

const EXECUTOR_ABI = [
  "function addGaslessToken(address)",
  "function removeGaslessToken(address)",
  "function addTarget(address)",
  "function removeTarget(address)",
  "function addApprovalTarget(address)",
  "function removeApprovalTarget(address)",
  "function addRelayer(address)",
  "function removeRelayer(address)",
  "function setRelayerEnforcement(bool)",
  "function pause()",
  "function unpause()",
  "function owner() view returns (address)",
  "function paused() view returns (bool)",
  "function relayerEnforcement() view returns (bool)",
  "function getGaslessTokens() view returns (address[])",
  "function getExecutionTargets() view returns (address[])",
  "function getApprovalTargets() view returns (address[])",
  "function getRelayers() view returns (address[])",
];

async function main() {
  const executorAddr = process.env.EXECUTOR || process.env.EXECUTOR_ADDRESS || "";
  const command = String(process.env.COMMAND || "status").toLowerCase();
  const address = process.env.ADDRESS || "";
  if (!executorAddr) throw new Error("Set EXECUTOR=0x... (the AchSponsoredExecutor address)");

  const [signer] = await hre.ethers.getSigners().catch(() => []);
  const executor = new hre.ethers.Contract(executorAddr, EXECUTOR_ABI, signer || hre.ethers.provider);

  if (command === "status" || command === "print" || command === "read") {
    const [owner, paused, enforcement, tokens, targets, spenders, relayers] = await Promise.all([
      executor.owner(),
      executor.paused(),
      executor.relayerEnforcement(),
      executor.getGaslessTokens(),
      executor.getExecutionTargets(),
      executor.getApprovalTargets(),
      executor.getRelayers(),
    ]);
    console.log(JSON.stringify({
      executor: executorAddr,
      owner,
      paused,
      relayerEnforcement: enforcement,
      gaslessTokens: tokens,
      executionTargets: targets,
      approvalTargets: spenders,
      relayers,
    }, null, 2));
    return;
  }

  const needsAddress = new Set([
    "add-token", "remove-token", "addgaslesstoken(address)", "removegaslesstoken(address)",
    "add-target", "remove-target",
    "add-spender", "add-approval-target", "remove-spender", "remove-approval-target",
    "add-relayer", "remove-relayer",
  ]);
  const writeCalls = {
    "add-token": ["addGaslessToken", [address]],
    "remove-token": ["removeGaslessToken", [address]],
    "add-target": ["addTarget", [address]],
    "remove-target": ["removeTarget", [address]],
    "add-spender": ["addApprovalTarget", [address]],
    "add-approval-target": ["addApprovalTarget", [address]],
    "remove-spender": ["removeApprovalTarget", [address]],
    "remove-approval-target": ["removeApprovalTarget", [address]],
    "add-relayer": ["addRelayer", [address]],
    "remove-relayer": ["removeRelayer", [address]],
    pause: ["pause", []],
    unpause: ["unpause", []],
  };

  if (command === "set-relay-enforcement" || command === "set-relayer-enforcement") {
    const raw = String(process.env.VALUE || "").toLowerCase();
    if (raw !== "true" && raw !== "false") throw new Error("Set VALUE=true|false");
    const value = raw === "true";
    if (process.env.CONFIRM !== "YES") {
      console.log(`DRY RUN: setRelayerEnforcement(${value}) on ${executorAddr}. Set CONFIRM=YES to broadcast.`);
      return;
    }
    const tx = await executor.setRelayerEnforcement(value);
    console.log(`setRelayerEnforcement(${value}): ${tx.hash}`);
    await tx.wait();
    return;
  }

  const call = writeCalls[command];
  if (!call) throw new Error(`Unknown COMMAND=${command}`);
  if (needsAddress.has(command) && !address) throw new Error("Set ADDRESS=0x... for this command");
  if (process.env.CONFIRM !== "YES") {
    console.log(`DRY RUN: ${call[0]}(${call[1].join(", ")}) on ${executorAddr}. Set CONFIRM=YES to broadcast.`);
    return;
  }
  const tx = await executor[call[0]](...call[1]);
  console.log(`${call[0]}: ${tx.hash}`);
  await tx.wait();
  console.log("confirmed");
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
