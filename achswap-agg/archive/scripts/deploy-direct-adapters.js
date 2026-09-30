/**
 * Deploy the direct-pool execution adapters and schedule them on AchRouteExecutor v1.
 *
 *   id 14  AchV2PairExecutionAdapter   Uniswap-V2-style pairs, no router
 *   id 15  AchV3PoolExecutionAdapter   Uniswap-V3-style + Slipstream pools, no router
 *   id 16  AchV4HookExecutionAdapter   V4 pools with or without hooks (owner deny-list)
 *
 * Factories, fees, key modes and callback selectors were fingerprinted against live Arc
 * pools before this release (reports/direct-adapter-fingerprints.json): every entry below
 * reproduced its pool's own exact quote through the adapter inside an eth_call.
 *
 * Registration on the executor is timelocked (CONFIG_DELAY = 2 days). This script only
 * schedules; `activateAdapter(id)` is permissionless once the delay passes:
 *   ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-direct-adapters.js --network arcMainnet
 *
 * Dry run (default): preflight + gas estimate, sends nothing.
 *   npx hardhat run scripts/deploy-direct-adapters.js --network arcMainnet
 * Fork rehearsal:
 *   FORK_ARC=1 ARC_RPC_URL=https://rpc.mainnet.arc.io LIVE=YES npx hardhat run scripts/deploy-direct-adapters.js
 * Live:
 *   LIVE=YES npx hardhat run scripts/deploy-direct-adapters.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const EXECUTOR = "0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8";
const POOL_MANAGER = "0x8366a39CC670B4001A1121B8F6A443A643e40951";
const { V2_FACTORIES, CL_FACTORIES } = require("./direct-adapter-config");
const IDS = { v2: 14, cl: 15, v4: 16 };

const EXECUTOR_ABI = [
  "function owner() view returns (address)",
  "function adapters(uint16) view returns (address implementation, bool active)",
  "function pendingAdapters(uint16) view returns (address implementation, uint48 validAt)",
  "function registeredAdapter(address) view returns (bool)",
  "function scheduleAdapter(uint16 id, address implementation)",
  "function activateAdapter(uint16 id)",
  "function CONFIG_DELAY() view returns (uint256)",
];

const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-direct-adapters.json");

/** On-chain runtime equals the artifact once each immutable range is masked; immutables are read back separately. */
function sameRuntime(onchain, artifactName, buildInfo) {
  const source = Object.keys(buildInfo.output.contracts).find((s) => buildInfo.output.contracts[s][artifactName]);
  const evm = buildInfo.output.contracts[source][artifactName].evm;
  const expected = Buffer.from(evm.deployedBytecode.object, "hex");
  const actual = Buffer.from(onchain.slice(2), "hex");
  if (expected.length !== actual.length) return false;
  for (const refs of Object.values(evm.deployedBytecode.immutableReferences || {})) {
    for (const { start, length } of refs) actual.fill(0, start, start + length);
  }
  return expected.equals(actual);
}

async function buildInfoFor(name) {
  const fqn = (await hre.artifacts.getAllFullyQualifiedNames()).find((n) => n.endsWith(`:${name}`) && !n.includes("/test/"));
  return { fqn, buildInfo: await hre.artifacts.getBuildInfo(fqn) };
}

async function main() {
  const live = process.env.LIVE === "YES";
  const activate = process.env.ACTIVATE === "YES";
  const isFork = hre.network.name === "hardhat";
  let [deployer] = await hre.ethers.getSigners();
  if (isFork) {
    // Execute on a fresh local block and act as the real executor owner.
    await hre.network.provider.send("evm_mine", []);
    const realOwner = await new hre.ethers.Contract(EXECUTOR, EXECUTOR_ABI, hre.ethers.provider).owner();
    await hre.network.provider.send("hardhat_impersonateAccount", [realOwner]);
    await hre.network.provider.send("hardhat_setBalance", [realOwner, "0x56BC75E2D63100000"]);
    deployer = await hre.ethers.getSigner(realOwner);
  }
  const net = await hre.ethers.provider.getNetwork();
  if (net.chainId !== 5042n) throw new Error("expected Arc mainnet (5042) or an Arc fork");
  const executor = new hre.ethers.Contract(EXECUTOR, EXECUTOR_ABI, deployer);
  console.log(`network=${hre.network.name} deployer=${deployer.address} live=${live} activate=${activate}`);

  if (activate) {
    const record = JSON.parse(fs.readFileSync(RECORD, "utf8"));
    const now = BigInt((await hre.ethers.provider.getBlock("latest")).timestamp);
    for (const [key, id] of Object.entries(IDS)) {
      const current = await executor.adapters(id);
      if (current.active) { console.log(`id ${id} already active: ${current.implementation}`); continue; }
      const pending = await executor.pendingAdapters(id);
      if (pending.implementation !== record.contracts[key].address) throw new Error(`id ${id} pending ${pending.implementation} != recorded ${record.contracts[key].address}`);
      if (now < pending.validAt) { console.log(`id ${id}: timelocked until ${new Date(Number(pending.validAt) * 1000).toISOString()}`); continue; }
      if (!live) { console.log(`id ${id}: ready (dry run)`); continue; }
      const rc = await (await executor.activateAdapter(id)).wait();
      record.contracts[key].activation = { tx: rc.hash, block: rc.blockNumber };
      console.log(`activated id ${id}: ${rc.hash}`);
    }
    if (live && !isFork) fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n");
    return;
  }

  // Preflight: ownership, free IDs, dependencies with code.
  const owner = await executor.owner();
  if (owner !== deployer.address) throw new Error(`executor owner ${owner} is not the deployer`);
  for (const id of Object.values(IDS)) {
    const current = await executor.adapters(id);
    const pending = await executor.pendingAdapters(id);
    if (current.implementation !== hre.ethers.ZeroAddress || pending.implementation !== hre.ethers.ZeroAddress) {
      throw new Error(`adapter id ${id} is already used`);
    }
  }
  for (const [label, address] of [...V2_FACTORIES, ...CL_FACTORIES, ["PoolManager", POOL_MANAGER]]) {
    if ((await hre.ethers.provider.getCode(address)) === "0x") throw new Error(`${label} has no code`);
  }

  const v2Args = [EXECUTOR, V2_FACTORIES.map((f) => hre.ethers.getAddress(f[1])), V2_FACTORIES.map((f) => f[2]), V2_FACTORIES.map((f) => f[3])];
  const clArgs = [EXECUTOR, CL_FACTORIES.map((f) => hre.ethers.getAddress(f[1])), CL_FACTORIES.map((f) => f[2]), CL_FACTORIES.map((f) => f[3])];
  const v4Args = [EXECUTOR, POOL_MANAGER, deployer.address];
  const plan = [
    ["v2", "AchV2PairExecutionAdapter", v2Args],
    ["cl", "AchV3PoolExecutionAdapter", clArgs],
    ["v4", "AchV4HookExecutionAdapter", v4Args],
  ];
  const fee = await hre.ethers.provider.getFeeData();
  const price = fee.gasPrice ?? fee.maxFeePerGas ?? 0n;
  let totalGas = 0n;
  for (const [, name, args] of plan) {
    const f = await hre.ethers.getContractFactory(name);
    const gas = await hre.ethers.provider.estimateGas({ ...(await f.getDeployTransaction(...args)), from: deployer.address });
    totalGas += gas;
    console.log(`${name}: deploy gas ${gas}`);
  }
  console.log(`total deploy gas ${totalGas} (~${hre.ethers.formatUnits(totalGas * price, 18)} USDC), balance ${hre.ethers.formatUnits(await hre.ethers.provider.getBalance(deployer.address), 18)}`);
  if (!live) { console.log("DRY RUN: set LIVE=YES to broadcast. Nothing sent."); return; }

  const record = {
    schemaVersion: 1,
    release: "direct-pool-adapters-v1",
    chainId: 5042,
    executor: EXECUTOR,
    deployer: deployer.address,
    configDelaySeconds: String(await executor.CONFIG_DELAY()),
    v2Factories: V2_FACTORIES.map(([label, factory, m, d]) => ({ label, factory, multiplier: m, denominator: d })),
    clFactories: CL_FACTORIES.map(([label, factory, mode, selector]) => ({ label, factory, keyMode: mode === 1 ? "FEE" : "TICK_SPACING", callbackSelector: selector })),
    contracts: {},
  };
  const save = () => { if (!isFork) fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n"); };

  for (const [key, name, args] of plan) {
    const f = await hre.ethers.getContractFactory(name);
    const c = await f.deploy(...args);
    await c.waitForDeployment();
    const rc = await c.deploymentTransaction().wait();
    const code = await hre.ethers.provider.getCode(c.target);
    const { fqn, buildInfo } = await buildInfoFor(name);
    const runtimeMatches = sameRuntime(code, name, buildInfo);
    const boundExecutor = await c.executor();
    if (!runtimeMatches || boundExecutor !== EXECUTOR) throw new Error(`${name}: bytecode or executor mismatch`);
    record.contracts[key] = {
      id: IDS[key], contractName: name, fullyQualifiedName: fqn, address: c.target, args: args.map((a) => (Array.isArray(a) ? a.map(String) : String(a))),
      transactionHash: rc.hash, blockNumber: rc.blockNumber, gasUsed: String(rc.gasUsed),
      runtimeCodeHash: hre.ethers.keccak256(code), runtimeMatchesArtifact: runtimeMatches, solcLongVersion: buildInfo.solcLongVersion,
    };
    console.log(`${name} -> ${c.target} tx=${rc.hash} block=${rc.blockNumber}`);
    save();
  }
  const manager = await (await hre.ethers.getContractAt("AchV4HookExecutionAdapter", record.contracts.v4.address)).poolManager();
  if (manager !== POOL_MANAGER) throw new Error("V4 manager mismatch");

  for (const [key, id] of Object.entries(IDS)) {
    const rc = await (await executor.scheduleAdapter(id, record.contracts[key].address)).wait();
    const pending = await executor.pendingAdapters(id);
    if (pending.implementation !== record.contracts[key].address) throw new Error(`schedule ${id} mismatch`);
    record.contracts[key].schedule = { tx: rc.hash, block: rc.blockNumber, validAt: Number(pending.validAt), validAtIso: new Date(Number(pending.validAt) * 1000).toISOString() };
    console.log(`scheduled id ${id}: ${rc.hash} (activates after ${record.contracts[key].schedule.validAtIso})`);
    save();
  }
  console.log(isFork ? "FORK REHEARSAL: no record written." : `deployment record: ${RECORD}`);
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
