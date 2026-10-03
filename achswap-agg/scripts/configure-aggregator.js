/**
 * Wires the 2026-10 aggregator release into the gasless executor and retires what it replaces.
 *
 * CONNECT (safe at any time, additive): the gasless executor may call and approve the new
 * route executor.
 *   LIVE=YES npx hardhat run scripts/configure-aggregator.js --network arcMainnet
 *
 * RETIRE (only once the app in production quotes and executes through the new executor):
 * the gasless executor stops calling the old executor and the legacy execution router, and
 * the old swap contracts are paused (the owner can unpause; none of them holds user funds).
 *   STEP=RETIRE LIVE=YES npx hardhat run scripts/configure-aggregator.js --network arcMainnet
 *
 * Without LIVE=YES both steps only print what they would send.
 *
 * Rehearsal on an Arc fork (no --network; sends as the owner, writes no record):
 *   FORK_ARC=1 ARC_RPC_URL=https://rpc.mainnet.arc.io STEP=RETIRE npx hardhat run scripts/configure-aggregator.js
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const { ethers } = hre;
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-aggregator.json");
const OWNER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";
const SPONSORED_V3 = "0x5D5B486D032Da0B9d02651375CEe1107D40bef0b";
const OLD_ROUTE_EXECUTOR = "0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8";
const LEGACY_EXECUTION_ROUTER = "0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA";
const OLD_SPONSORED = [
  ["sponsored executor v2", "0x114FFB915eF00173D1c986c6FF5d445175622442"],
  ["sponsored executor v1", "0x1bC5c96ce21bc721e97DcBeABe787B9d83Dc8b1d"],
];
const SPONSORED_ABI = [
  "function owner() view returns (address)",
  "function isExecutionTarget(address) view returns (bool)",
  "function isApprovalTarget(address) view returns (bool)",
  "function addTarget(address)", "function removeTarget(address)",
  "function addApprovalTarget(address)", "function removeApprovalTarget(address)",
];
const PAUSABLE_ABI = ["function owner() view returns (address)", "function paused() view returns (bool)", "function pause()"];

async function main() {
  const live = process.env.LIVE === "YES";
  const step = (process.env.STEP || "CONNECT").toUpperCase();
  if (!["CONNECT", "RETIRE"].includes(step)) throw new Error("STEP must be CONNECT or RETIRE");
  const isFork = hre.network.name === "hardhat";
  let [signer] = await ethers.getSigners();
  if (isFork) {
    await hre.network.provider.send("evm_mine", []); // a fork of Arc needs a local block before any call
    await hre.network.provider.send("hardhat_impersonateAccount", [OWNER]);
    await hre.network.provider.send("hardhat_setBalance", [OWNER, "0x3635C9ADC5DEA00000"]);
    signer = await ethers.getSigner(OWNER);
  }
  if ((await ethers.provider.getNetwork()).chainId !== 5042n) throw new Error("expected Arc mainnet (5042) or an Arc fork");
  const record = JSON.parse(fs.readFileSync(RECORD, "utf8"));
  const executor = record.contracts.executor.address;
  const sponsored = new ethers.Contract(SPONSORED_V3, SPONSORED_ABI, signer);
  if ((await sponsored.owner()) !== signer.address) throw new Error("signer does not own the gasless executor");
  record.configuration ??= {};
  const log = (record.configuration[step.toLowerCase()] ??= []);
  const send = async (label, contract, fn, args) => {
    if (!live && !isFork) { console.log(`would send: ${label}`); return; }
    const receipt = await (await contract[fn](...args)).wait();
    console.log(`${label}: ${receipt.hash}${isFork ? " (fork)" : ""}`);
    if (isFork) return;
    log.push({ action: label, tx: receipt.hash, block: receipt.blockNumber });
    fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n");
  };

  if (step === "CONNECT") {
    if (!(await sponsored.isExecutionTarget(executor))) await send(`gasless addTarget(${executor})`, sponsored, "addTarget", [executor]);
    else console.log("gasless executor already targets the new executor");
    if (!(await sponsored.isApprovalTarget(executor))) await send(`gasless addApprovalTarget(${executor})`, sponsored, "addApprovalTarget", [executor]);
    else console.log("gasless executor already approves the new executor");
    return;
  }

  // RETIRE
  for (const old of [OLD_ROUTE_EXECUTOR, LEGACY_EXECUTION_ROUTER]) {
    if (await sponsored.isExecutionTarget(old)) await send(`gasless removeTarget(${old})`, sponsored, "removeTarget", [old]);
    if (await sponsored.isApprovalTarget(old)) await send(`gasless removeApprovalTarget(${old})`, sponsored, "removeApprovalTarget", [old]);
  }
  for (const [label, address] of [["old route executor", OLD_ROUTE_EXECUTOR], ["legacy execution router", LEGACY_EXECUTION_ROUTER], ...OLD_SPONSORED]) {
    const c = new ethers.Contract(address, PAUSABLE_ABI, signer);
    if ((await c.owner()) !== signer.address) { console.log(`${label}: not owned by the signer, skipped`); continue; }
    if (await c.paused()) { console.log(`${label}: already paused`); continue; }
    await send(`pause ${label} (${address})`, c, "pause", []);
  }
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
