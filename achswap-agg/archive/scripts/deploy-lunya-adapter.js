/**
 * Deploy the Lunya execution adapter and schedule it on AchRouteExecutor v1 as id 17.
 *
 *   id 17  AchLunyaPoolExecutionAdapter   Lunya pools (Arc), factory getPool(tokenA, tokenB, poolType)
 *
 * Before this release the adapter was created inside eth_call against both live Lunya pools
 * (src/execution/test/LiveLunyaHarness.sol): 16 of 16 swaps, both pools, both directions,
 * paid exactly the pool's own quote.
 *
 * Registration on the executor is timelocked (CONFIG_DELAY = 2 days). This script only
 * schedules; `activateAdapter(17)` is permissionless once the delay passes:
 *   ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-lunya-adapter.js --network arcMainnet
 *
 * Dry run (default): preflight + gas estimate, sends nothing.
 *   npx hardhat run scripts/deploy-lunya-adapter.js --network arcMainnet
 * Fork rehearsal:
 *   FORK_ARC=1 ARC_RPC_URL=<rpc> LIVE=YES npx hardhat run scripts/deploy-lunya-adapter.js
 * Live:
 *   LIVE=YES npx hardhat run scripts/deploy-lunya-adapter.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const EXECUTOR = "0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8";
const LUNYA_FACTORY = "0x711492DF23F320745de6fD7f0ab9564FDBfeA016";
const LUNYA_CALLBACK = "0xd9c40d3a";
const ID = 17;
const NAME = "AchLunyaPoolExecutionAdapter";
// Pools the factory must resolve (sorted pair, pool type 0) for the release to proceed.
const KNOWN_POOLS = [
  ["0x3600000000000000000000000000000000000000", "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1", "0x97b08860eda601754a5f09cc440a30a854169e8c"],
  ["0x171A4217b86A807A64eB94757Db6849fb4bDbAA0", "0x3600000000000000000000000000000000000000", "0xf098c81c0bb583da23d30b3372f1c505499e1746"],
];

const EXECUTOR_ABI = [
  "function owner() view returns (address)",
  "function adapters(uint16) view returns (address implementation, bool active)",
  "function pendingAdapters(uint16) view returns (address implementation, uint48 validAt)",
  "function scheduleAdapter(uint16 id, address implementation)",
  "function activateAdapter(uint16 id)",
  "function CONFIG_DELAY() view returns (uint256)",
];
const FACTORY_ABI = ["function getPool(address tokenA, address tokenB, uint8 poolType) view returns (address)"];
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-lunya-adapter.json");

/** On-chain runtime equals the artifact once each immutable range is masked; immutables are read back separately. */
function sameRuntime(onchain, buildInfo) {
  const source = Object.keys(buildInfo.output.contracts).find((s) => buildInfo.output.contracts[s][NAME]);
  const evm = buildInfo.output.contracts[source][NAME].evm;
  const expected = Buffer.from(evm.deployedBytecode.object, "hex");
  const actual = Buffer.from(onchain.slice(2), "hex");
  if (expected.length !== actual.length) return false;
  for (const refs of Object.values(evm.deployedBytecode.immutableReferences || {})) {
    for (const { start, length } of refs) actual.fill(0, start, start + length);
  }
  return expected.equals(actual);
}

async function main() {
  const live = process.env.LIVE === "YES";
  const activate = process.env.ACTIVATE === "YES";
  const isFork = hre.network.name === "hardhat";
  let [deployer] = await hre.ethers.getSigners();
  if (isFork) {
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
    const current = await executor.adapters(ID);
    if (current.active) { console.log(`id ${ID} already active: ${current.implementation}`); return; }
    const pending = await executor.pendingAdapters(ID);
    if (pending.implementation !== record.contract.address) throw new Error(`id ${ID} pending ${pending.implementation} != recorded ${record.contract.address}`);
    const now = BigInt((await hre.ethers.provider.getBlock("latest")).timestamp);
    if (now < pending.validAt) { console.log(`id ${ID}: timelocked until ${new Date(Number(pending.validAt) * 1000).toISOString()}`); return; }
    if (!live) { console.log(`id ${ID}: ready (dry run)`); return; }
    const rc = await (await executor.activateAdapter(ID)).wait();
    record.contract.activation = { tx: rc.hash, block: rc.blockNumber };
    console.log(`activated id ${ID}: ${rc.hash}`);
    if (!isFork) fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n");
    return;
  }

  // Preflight: ownership, a free id, the factory resolving the live pools.
  const owner = await executor.owner();
  if (owner !== deployer.address) throw new Error(`executor owner ${owner} is not the deployer`);
  const current = await executor.adapters(ID);
  const pending = await executor.pendingAdapters(ID);
  if (current.implementation !== hre.ethers.ZeroAddress || pending.implementation !== hre.ethers.ZeroAddress) throw new Error(`adapter id ${ID} is already used`);
  if ((await hre.ethers.provider.getCode(LUNYA_FACTORY)) === "0x") throw new Error("Lunya factory has no code");
  const factory = new hre.ethers.Contract(LUNYA_FACTORY, FACTORY_ABI, hre.ethers.provider);
  for (const [a, b, pool] of KNOWN_POOLS) {
    const got = (await factory.getPool(a, b, 0)).toLowerCase();
    if (got !== pool) throw new Error(`factory resolves ${a}/${b} to ${got}, expected ${pool}`);
  }

  const args = [EXECUTOR, LUNYA_FACTORY, LUNYA_CALLBACK];
  const f = await hre.ethers.getContractFactory(NAME);
  const gas = await hre.ethers.provider.estimateGas({ ...(await f.getDeployTransaction(...args)), from: deployer.address });
  const fee = await hre.ethers.provider.getFeeData();
  const price = fee.gasPrice ?? fee.maxFeePerGas ?? 0n;
  console.log(`${NAME}: deploy gas ${gas} (~${hre.ethers.formatUnits(gas * price, 18)} USDC), balance ${hre.ethers.formatUnits(await hre.ethers.provider.getBalance(deployer.address), 18)}`);
  if (!live) { console.log("DRY RUN: set LIVE=YES to broadcast. Nothing sent."); return; }

  const c = await f.deploy(...args);
  await c.waitForDeployment();
  const rc = await c.deploymentTransaction().wait();
  const code = await hre.ethers.provider.getCode(c.target);
  const fqn = (await hre.artifacts.getAllFullyQualifiedNames()).find((n) => n.endsWith(`:${NAME}`) && !n.includes("/test/"));
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  const runtimeMatches = sameRuntime(code, buildInfo);
  const [boundExecutor, boundFactory, boundSelector] = await Promise.all([c.executor(), c.factory(), c.callbackSelector()]);
  if (!runtimeMatches || boundExecutor !== EXECUTOR || boundFactory !== LUNYA_FACTORY || boundSelector !== LUNYA_CALLBACK) {
    throw new Error(`${NAME}: bytecode or immutables mismatch`);
  }
  const record = {
    schemaVersion: 1,
    release: "lunya-adapter-v1",
    chainId: 5042,
    executor: EXECUTOR,
    deployer: deployer.address,
    configDelaySeconds: String(await executor.CONFIG_DELAY()),
    lunya: { factory: LUNYA_FACTORY, callbackSelector: LUNYA_CALLBACK, pools: KNOWN_POOLS.map(([a, b, pool]) => ({ token0: a, token1: b, poolType: 0, pool })) },
    contract: {
      id: ID, contractName: NAME, fullyQualifiedName: fqn, address: c.target, args,
      transactionHash: rc.hash, blockNumber: rc.blockNumber, gasUsed: String(rc.gasUsed),
      runtimeCodeHash: hre.ethers.keccak256(code), runtimeMatchesArtifact: runtimeMatches, solcLongVersion: buildInfo.solcLongVersion,
    },
  };
  const save = () => { if (!isFork) fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n"); };
  console.log(`${NAME} -> ${c.target} tx=${rc.hash} block=${rc.blockNumber}`);
  save();

  const src = await (await executor.scheduleAdapter(ID, c.target)).wait();
  const scheduled = await executor.pendingAdapters(ID);
  if (scheduled.implementation !== c.target) throw new Error(`schedule ${ID} mismatch`);
  record.contract.schedule = { tx: src.hash, block: src.blockNumber, validAt: Number(scheduled.validAt), validAtIso: new Date(Number(scheduled.validAt) * 1000).toISOString() };
  console.log(`scheduled id ${ID}: ${src.hash} (activates after ${record.contract.schedule.validAtIso})`);
  save();
  console.log(isFork ? "FORK REHEARSAL: no record written." : `deployment record: ${RECORD}`);
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
