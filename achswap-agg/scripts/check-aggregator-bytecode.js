/**
 * Read-only: the runtime bytecode of every contract in deployments/arcMainnet-aggregator.json
 * equals this checkout's compiled artifact once immutable ranges are masked, and the executor's
 * live configuration (fee, recipient, adapters, pause) is what the record says.
 *
 *   npx hardhat run scripts/check-aggregator-bytecode.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const { ethers } = hre;
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-aggregator.json");

async function matches(entry) {
  const buildInfo = await hre.artifacts.getBuildInfo(entry.fullyQualifiedName);
  const [source] = entry.fullyQualifiedName.split(":");
  const evm = buildInfo.output.contracts[source][entry.contractName].evm;
  const expected = Buffer.from(evm.deployedBytecode.object, "hex");
  const actual = Buffer.from((await ethers.provider.getCode(entry.address)).slice(2), "hex");
  if (expected.length !== actual.length) return false;
  for (const refs of Object.values(evm.deployedBytecode.immutableReferences || {})) {
    for (const { start, length } of refs) actual.fill(0, start, start + length);
  }
  return expected.equals(actual);
}

async function main() {
  if ((await ethers.provider.getNetwork()).chainId !== 5042n) throw new Error("expected Arc mainnet (5042)");
  const record = JSON.parse(fs.readFileSync(RECORD, "utf8"));
  let ok = true;
  for (const [slot, entry] of Object.entries(record.contracts)) {
    const same = await matches(entry);
    ok &&= same;
    console.log(`${slot.padEnd(9)} ${entry.contractName.padEnd(30)} ${entry.address} runtime ${same ? "matches" : "DIFFERS"}`);
  }
  const executor = await ethers.getContractAt("AchRouteExecutor", record.contracts.executor.address);
  const fee = await executor.feeConfig();
  const live = { recipient: fee.protocolFeeRecipient, bps: Number(fee.protocolFeeBps), version: Number(fee.version), paused: await executor.paused(), owner: await executor.owner() };
  console.log(`executor: fee ${live.bps} bps to ${live.recipient} (config v${live.version}), paused ${live.paused}, owner ${live.owner}`);
  ok &&= live.recipient === record.protocolFee.recipient && live.bps === record.protocolFee.bps && !live.paused;
  for (const [slot, entry] of Object.entries(record.contracts)) {
    if (entry.adapterId == null) continue;
    const a = await executor.adapters(entry.adapterId);
    const active = a.implementation === entry.address && a.active;
    ok &&= active;
    console.log(`adapter ${entry.adapterId}: ${active ? "active" : "NOT ACTIVE"} ${a.implementation}`);
  }
  if (!ok) process.exitCode = 1;
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
