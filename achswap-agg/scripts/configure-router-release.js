/**
 * Post-deployment configuration for the indexed-router release (idempotent):
 *
 *  1. Gasless: AchSponsoredExecutorV3 may call AchRouteExecutor and approve it the exact input
 *     (addTarget + addApprovalTarget), so router plans can be relayed with one signature.
 *  2. Aggregator fees to the Safe: AchFeeController.transferFeeRecipient(Safe). The Safe must
 *     then call acceptFeeRecipient() itself (two-step by design). AchRouteExecutor already pays
 *     its protocol fee to the Safe; this only checks it.
 *
 * Dry run (default) prints what would change. Live:
 *   LIVE=YES npx hardhat run scripts/configure-router-release.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const SAFE = "0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0";
const ROUTE_EXECUTOR = "0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8";
const SPONSORED_V3 = "0x5D5B486D032Da0B9d02651375CEe1107D40bef0b";
const FEE_CONTROLLER = "0x98a90461f0D4E442914A0848faC7c1fd1630D189";
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-router-release-config.json");

async function main() {
  const live = process.env.LIVE === "YES";
  const [signer] = await hre.ethers.getSigners();
  const sponsored = new hre.ethers.Contract(SPONSORED_V3, [
    "function owner() view returns (address)",
    "function isExecutionTarget(address) view returns (bool)",
    "function isApprovalTarget(address) view returns (bool)",
    "function addTarget(address)",
    "function addApprovalTarget(address)",
  ], signer);
  const feeController = new hre.ethers.Contract(FEE_CONTROLLER, [
    "function owner() view returns (address)",
    "function feeRecipient() view returns (address)",
    "function pendingFeeRecipient() view returns (address)",
    "function transferFeeRecipient(address)",
  ], signer);
  const executor = new hre.ethers.Contract(ROUTE_EXECUTOR, [
    "function feeConfig() view returns (address protocolFeeRecipient,uint16 protocolFeeBps,uint64 version)",
  ], signer);

  const state = {
    signer: signer.address,
    sponsoredOwner: await sponsored.owner(),
    routeExecutorIsTarget: await sponsored.isExecutionTarget(ROUTE_EXECUTOR),
    routeExecutorIsSpender: await sponsored.isApprovalTarget(ROUTE_EXECUTOR),
    feeControllerOwner: await feeController.owner(),
    feeControllerRecipient: await feeController.feeRecipient(),
    feeControllerPending: await feeController.pendingFeeRecipient(),
    routeExecutorFee: (await executor.feeConfig()).map(String),
  };
  console.log(JSON.stringify(state, null, 2));
  if (state.routeExecutorFee[0].toLowerCase() !== SAFE.toLowerCase()) throw new Error("route executor fee recipient is not the Safe");

  const plan = [];
  if (!state.routeExecutorIsTarget) plan.push(["sponsored.addTarget(routeExecutor)", () => sponsored.addTarget(ROUTE_EXECUTOR)]);
  if (!state.routeExecutorIsSpender) plan.push(["sponsored.addApprovalTarget(routeExecutor)", () => sponsored.addApprovalTarget(ROUTE_EXECUTOR)]);
  if (state.feeControllerRecipient.toLowerCase() !== SAFE.toLowerCase() && state.feeControllerPending.toLowerCase() !== SAFE.toLowerCase()) {
    plan.push(["feeController.transferFeeRecipient(Safe)", () => feeController.transferFeeRecipient(SAFE)]);
  }
  if (!plan.length) { console.log("nothing to change"); return; }
  for (const [label] of plan) console.log(`${live ? "SEND" : "WOULD SEND"}: ${label}`);
  if (!live) return;
  if (state.sponsoredOwner !== signer.address || state.feeControllerOwner !== signer.address) {
    throw new Error("signer does not own the contracts being configured");
  }
  const record = fs.existsSync(RECORD) ? JSON.parse(fs.readFileSync(RECORD, "utf8")) : { chainId: 5042, txs: [] };
  for (const [label, send] of plan) {
    const rc = await (await send()).wait();
    record.txs.push({ label, hash: rc.hash, block: rc.blockNumber, at: new Date().toISOString() });
    console.log(`${label}: ${rc.hash}`);
    fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n");
  }
  record.after = {
    routeExecutorIsTarget: await sponsored.isExecutionTarget(ROUTE_EXECUTOR),
    routeExecutorIsSpender: await sponsored.isApprovalTarget(ROUTE_EXECUTOR),
    feeControllerRecipient: await feeController.feeRecipient(),
    feeControllerPending: await feeController.pendingFeeRecipient(),
  };
  fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n");
  console.log(JSON.stringify(record.after, null, 2));
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
