// Uses only public Arc RPC from hardhat.infinity.config.js. Dry run by default.
// LIVE=YES explicitly deploys/schedules adapter 8; ACTIVATE=YES uses the real timelock.
class ReleaseError extends Error {}
const fs = require("node:fs");
const path = require("node:path");
const cp = require("node:child_process");
const hre = require("hardhat");
const { ethers } = hre;
const ROOT = path.resolve(__dirname, "..");
const RECORD = path.join(ROOT, "deployments/arcMainnet-infinity-cl-adapter.json");
const EX = "0xF69036De0e32566CfF7C79c29229D441cdE3e48E";
const OWNER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";
const MANAGER = "0xa0ffb9c1ce1fe56963b0321b32e7a0302114058b";
const VAULT = "0x238a358808379702088667322f80ac48bad5e6c4";
const MANAGER_HASH = "0x3caf72836cb6603c6af03bba1578ec70ece8c3e5b1d0ef73667b5fbd74b02a0f";
const VAULT_HASH = "0x79d6412f6d93607104d7c2fa76d4e5f5d77c29002187d818f24f04e54127e90b";
const NAME = "AchInfinityCLAdapterV2";
const ID = 8;
let stage = "preflight";
const json = value => JSON.stringify(value, (_, v) => typeof v === "bigint" ? v.toString() : v, 2) + "\n";
const same = (a, b) => a.toLowerCase() === b.toLowerCase();
function save(record) {
  const temp = RECORD + ".tmp";
  const fd = fs.openSync(temp, "wx", 0o644);
  try { fs.writeFileSync(fd, json(record)); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
  fs.renameSync(temp, RECORD);
}
function localKey() {
  // Read only the existing deployment key, never print it or load RPC overrides.
  let key = "";
  for (const file of [path.join(ROOT, "../v4/.env"), path.join(ROOT, ".env")]) {
    if (fs.existsSync(file)) key = require("dotenv").parse(fs.readFileSync(file)).PRIVATE_KEY || key;
  }
  if (!/^(0x)?[a-fA-F0-9]{64}$/.test(key)) throw new ReleaseError("Existing local deployment key is unavailable");
  return key;
}
async function main() {
  if (hre.network.name !== "arcMainnet" || (await ethers.provider.getNetwork()).chainId !== 5042n) throw new ReleaseError("Use the dedicated Arc mainnet configuration");
  if (hre.network.config.url !== "https://rpc.mainnet.arc.io") throw new ReleaseError("Public RPC required");
  const provider = ethers.provider;
  const proof = JSON.parse(fs.readFileSync(path.join(ROOT, "reports/infinity-cl-arc-simulation-2026-11-07.json"), "utf8"));
  if (!proof.passed || !proof.publicRPCOnly || proof.nativeUSDCMocked || proof.blacklistPolicyMocked || proof.infinityContractsMocked
      || proof.executorCodeMocked || !proof.runs?.length) throw new ReleaseError("Real Arc simulation proof required");
  const ex = await ethers.getContractAt("AchRouteExecutorV2", EX);
  if (!same(await ex.owner(), OWNER) || await ex.paused() || !(await ex.initialized()) || await ex.CONFIG_DELAY() !== 172800n) throw new ReleaseError("Executor identity/configuration changed");
  if (ethers.keccak256(await provider.getCode(MANAGER)) !== MANAGER_HASH || ethers.keccak256(await provider.getCode(VAULT)) !== VAULT_HASH) throw new ReleaseError("Infinity code changed");
  const manager = new ethers.Contract(MANAGER, ["function vault() view returns(address)"], provider);
  if (!same(await manager.vault(), VAULT)) throw new ReleaseError("Infinity vault changed");
  const factory = await ethers.getContractFactory(NAME);
  const args = [EX, MANAGER, VAULT];
  const creation = await factory.getDeployTransaction(...args);
  const runtime = await provider.call({ from: OWNER, data: creation.data });
  if (ethers.keccak256(runtime) !== proof.adapterRuntimeHash) throw new ReleaseError("Current build differs from tested real-Arc bytecode");
  let record = fs.existsSync(RECORD) ? JSON.parse(fs.readFileSync(RECORD, "utf8")) : null;
  if (process.env.ACTIVATE === "YES" && !record?.contract) throw new ReleaseError("Activation requires an existing deployment record; nothing deployed");
  if (record && (record.chainId !== 5042 || record.adapterId !== ID || !same(record.executor, EX)
      || record.testedRuntimeHash !== proof.adapterRuntimeHash)) throw new ReleaseError("Existing deployment record differs");
  const current = await ex.adapters(ID), pending = await ex.pendingAdapters(ID);
  if (current.implementation !== ethers.ZeroAddress) {
    if (record?.contract && same(current.implementation, record.contract.address) && current.active) {
      console.log(json({ alreadyActive: true, adapterId: ID, address: current.implementation })); return;
    }
    throw new ReleaseError("Never replace an occupied adapter ID");
  }
  if (pending.implementation !== ethers.ZeroAddress && !same(pending.implementation, record?.contract?.address || ethers.ZeroAddress)) throw new ReleaseError("Never replace another pending adapter");
  const gasPrice = (await provider.getFeeData()).gasPrice;
  if (!gasPrice || gasPrice > 30_000_000_000n) throw new ReleaseError("Gas price exceeds 30 gwei cap");
  const estimated = await provider.estimateGas({ from: OWNER, data: creation.data });
  const gasLimit = estimated * 12n / 10n;
  if (gasLimit > 2_000_000n || gasLimit * gasPrice > 10n ** 17n) throw new ReleaseError("Deployment exceeds gas/cost budget");
  console.log(json({ preflightPassed: true, adapterId: ID, executor: EX, manager: MANAGER, vault: VAULT,
    estimatedGas: estimated, maximumDeploymentCostUSDC: ethers.formatEther(gasLimit * gasPrice),
    testedRuntimeHash: proof.adapterRuntimeHash, live: process.env.LIVE === "YES", activatesAfterSeconds: 172800 }));
  if (process.env.LIVE !== "YES") return;
  stage = "local-wallet";
  const signer = new ethers.Wallet(localKey(), provider);
  if (!same(signer.address, OWNER)) throw new ReleaseError("Local signer is not the executor owner");
  stage = "owner-balance";
  if (await provider.getBalance(OWNER) < gasLimit * gasPrice + 10n ** 17n) throw new ReleaseError("Insufficient owner gas balance/reserve");
  stage = "source-revision";
  record ??= { schemaVersion: 1, release: "infinity-cl-adapter-8", chainId: 5042, executor: EX, adapterId: ID,
    owner: OWNER, manager: MANAGER, vault: VAULT, testedRuntimeHash: proof.adapterRuntimeHash,
    sourceCommit: cp.execFileSync("git", ["rev-parse", "HEAD"], { cwd: ROOT, encoding: "utf8" }).trim(),
    scope: "hook-free fixed-fee ERC20 CL pools; native requests use the executor alias", intents: {} };
  async function send(kind, tx) {
    stage = kind + "-intent";
    const known = record.intents[kind];
    if (known) {
      const receipt = await provider.getTransactionReceipt(known.hash);
      if (!receipt || receipt.status !== 1) throw new ReleaseError("Existing transaction intent needs reconciliation; no duplicate broadcast");
      return receipt;
    }
    const nonce = await provider.getTransactionCount(OWNER, "pending");
    stage = kind + "-sign";
    const raw = await signer.signTransaction({ ...tx, nonce, chainId: 5042n, type: 0, gasPrice });
    const hash = ethers.keccak256(raw);
    record.intents[kind] = { nonce, hash, ...(kind === "deploy" ? { expectedAddress: ethers.getCreateAddress({ from: OWNER, nonce }) } : {}) };
    save(record); // Public hash/nonce only; never persist signed bytes or the key.
    stage = kind + "-broadcast";
    await provider.broadcastTransaction(raw);
    stage = kind + "-confirmation";
    // HardhatEthersProvider deliberately does not implement waitForTransaction.
    // Poll the public receipt/head instead; keep the durable intent on timeout.
    let receipt = null;
    const started = Date.now();
    while (Date.now() - started < 120000) {
      const candidate = await provider.getTransactionReceipt(hash);
      if (candidate && (await provider.getBlockNumber()) >= candidate.blockNumber + 1) { receipt = candidate; break; }
      await new Promise(resolve => setTimeout(resolve, 1000));
    }
    if (!receipt || receipt.status !== 1) throw new ReleaseError("Transaction did not confirm successfully");
    return receipt;
  }
  if (!record.contract) {
    const receipt = await send("deploy", { data: creation.data, gasLimit });
    const address = receipt.contractAddress;
    if (!address || !same(address, record.intents.deploy.expectedAddress)) throw new ReleaseError("Deployment address mismatch");
    record.contract = { contractName: NAME, fullyQualifiedName: "src/v2/AchInfinityCLAdapterV2.sol:" + NAME,
      address, args, transactionHash: receipt.hash, blockNumber: receipt.blockNumber, gasUsed: receipt.gasUsed.toString(),
      runtimeCodeHash: ethers.keccak256(await provider.getCode(address)) };
    save(record);
  }
  const address = record.contract.address;
  if (ethers.keccak256(await provider.getCode(address)) !== proof.adapterRuntimeHash) throw new ReleaseError("Deployed runtime mismatch");
  const adapter = await ethers.getContractAt(NAME, address);
  if (!same(await adapter.executor(), EX) || !same(await adapter.poolManager(), MANAGER) || !same(await adapter.vault(), VAULT)) throw new ReleaseError("Deployed immutable configuration mismatch");
  const nowPending = await ex.pendingAdapters(ID);
  if (process.env.ACTIVATE === "YES") {
    if (!same(nowPending.implementation, address)) throw new ReleaseError("Pending registry mismatch");
    if (BigInt((await provider.getBlock("latest")).timestamp) < nowPending.validAt) throw new ReleaseError("Real two-day timelock has not expired");
    await ex.connect(signer).activateAdapter.staticCall(ID);
    const gas = await ex.connect(signer).activateAdapter.estimateGas(ID);
    const receipt = await send("activate", { to: EX, data: ex.interface.encodeFunctionData("activateAdapter", [ID]), gasLimit: gas * 12n / 10n });
    record.activation = { transactionHash: receipt.hash, blockNumber: receipt.blockNumber }; save(record);
    console.log(json({ active: true, adapterId: ID, address })); return;
  }
  if (nowPending.implementation === ethers.ZeroAddress) {
    await ex.connect(signer).scheduleAdapter.staticCall(ID, address);
    const gas = await ex.connect(signer).scheduleAdapter.estimateGas(ID, address);
    if (gas > 500000n || gas * 12n / 10n * gasPrice > 10n ** 17n) throw new ReleaseError("Schedule exceeds gas/cost budget");
    const receipt = await send("schedule", { to: EX, data: ex.interface.encodeFunctionData("scheduleAdapter", [ID, address]), gasLimit: gas * 12n / 10n });
    const p = await ex.pendingAdapters(ID);
    if (!same(p.implementation, address)) throw new ReleaseError("Registry did not record the adapter");
    record.schedule = { transactionHash: receipt.hash, blockNumber: receipt.blockNumber, validAt: p.validAt.toString() }; save(record);
  } else if (!same(nowPending.implementation, address)) throw new ReleaseError("Another adapter became pending");
  else if (!record.schedule && record.intents.schedule) {
    const receipt = await provider.getTransactionReceipt(record.intents.schedule.hash);
    if (!receipt || receipt.status !== 1) throw new ReleaseError("Reconcile the existing schedule intent");
    record.schedule = { transactionHash: receipt.hash, blockNumber: receipt.blockNumber, validAt: nowPending.validAt.toString() }; save(record);
  }
  const p = await ex.pendingAdapters(ID);
  console.log(json({ deployedAndScheduled: true, adapterId: ID, address, validAt: p.validAt,
    validAtUTC: new Date(Number(p.validAt) * 1000).toISOString(), runtimeMatchesTestedBuild: true,
    routingEnabled: false, record: path.relative(ROOT, RECORD) }));
}
main().catch(error => {
  // Never serialize a Wallet, request body, raw signed transaction or environment.
  const message = String(error.shortMessage || error.message || error.name)
    .replace(/\b(?:0x)?[a-fA-F0-9]{64,}\b/g, "[redacted]").slice(0, 600);
  console.error(JSON.stringify({ deploymentStopped: true, stage, message, code: error.code ?? null }));
  process.exitCode = 1;
});
