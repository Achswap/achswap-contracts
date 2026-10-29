/**
 * AchV3PoolAdapterV2 as AchRouteExecutorV2 adapter 7: adapter 3's twelve concentrated-liquidity factories, plus the
 * Aero CL (Dromos) factory deployed on Arc 2026-10-21, where Aerodrome moved its main pools (cirBTC/USDC, WETH/USDC,
 * WETH/cirBTC, USDC/EURC, USDC/GBPA). Adapter 3's factories are fixed at construction and the executor never repoints
 * an id, so the factory needs a new adapter. Same contract, same code; only the factory list grows by one.
 *
 *   Dry run (reads only):          npx hardhat run scripts/deploy-aero-cl-adapter.js --network arcMainnet
 *   Rehearsal on a fork:           FORK_ARC=1 npx hardhat run scripts/deploy-aero-cl-adapter.js
 *   Live (owner key, two txs):     LIVE=YES npx hardhat run scripts/deploy-aero-cl-adapter.js --network arcMainnet
 *   After the two-day delay:       ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-aero-cl-adapter.js --network arcMainnet
 *     (activateAdapter is not owner-only: any key can send it once the delay has passed)
 *
 * Preflight, before anything is sent:
 *   - the live adapter 3 answers exactly CL_FACTORIES (scripts/direct-adapter-config.js): factories, key modes and
 *     callback selectors, in order; the new adapter is that list plus the new factory;
 *   - the new factory is Aerodrome's: the same owner, voter and factory registry as the Aero CL factory adapter 3
 *     already trusts (0xb89d), not behind a proxy, and its getPool returns each of its pools, every one an EIP-1167
 *     clone of its fixed pool implementation that names it as factory;
 *   - slot 7 is empty and not pending, the executor is not paused, the signer is its owner.
 * After the deployment: the runtime bytecode equals the build (immutables masked) and is byte-identical to adapter 3's
 * (same code, same executor immutable), and the deployed adapter answers the expected factory list.
 * The record goes to deployments/arcMainnet-aero-cl-adapter.json. Source verification (the owner's key):
 *   RECORD=deployments/arcMainnet-aero-cl-adapter.json ETHERSCAN_API_KEY=<key> node scripts/verify-aggregator.js
 * The app routes the new factory's pools through adapter 7 (router/config.js) only while adapter 7 is active on chain
 * with this implementation: routes start within a minute of the activation, with no release.
 */

const fs = require("fs");
const path = require("path");
const hre = require("hardhat");
const { CL_FACTORIES, UNI_CALLBACK } = require("./direct-adapter-config");

const { ethers } = hre;
const EXECUTOR = ethers.getAddress("0xF69036De0e32566CfF7C79c29229D441cdE3e48E");
const OWNER = ethers.getAddress("0x5820cdcEE868F395eB26fA9b00123f4b7530DC11");
const ADAPTER3 = ethers.getAddress("0x0a32f1222B1142fEEBEda1AD3576F062f68b701c");
const AERO_CL_OLD = ethers.getAddress("0xb89df768af2cfe637ceb352c587fe8edaf491d03");
const AERO_CL_NEW = ethers.getAddress("0x7f83235643181e440433400a027618cd50879751");
const NEW_ENTRY = ["Aero CL (Dromos) 0x7f83, 2026-10-21", AERO_CL_NEW, 2, UNI_CALLBACK];
const ADAPTER_ID = 7;
const NAME = "AchV3PoolAdapterV2";
const GAS_PRICE_CAP = 50_000_000_000n;
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-aero-cl-adapter.json");
const PROXY_SLOTS = {
  "EIP-1967 implementation": "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc",
  "EIP-1967 admin": "0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103",
  "EIP-1967 beacon": "0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50",
};

const EXECUTOR_ABI = [
  "function owner() view returns (address)",
  "function paused() view returns (bool)",
  "function adapters(uint16) view returns (address implementation, bool active)",
  "function pendingAdapters(uint16) view returns (address implementation, uint48 validAt)",
  "function scheduleAdapter(uint16 id, address implementation)",
  "function activateAdapter(uint16 id)",
];
const ADAPTER_ABI = [
  "function executor() view returns (address)",
  "function factories() view returns (address[])",
  "function factoryConfig(address) view returns (uint8 keyMode, bytes4 callbackSelector)",
  "function poolFor(address tokenA, address tokenB, address factory, int24 key) view returns (address)",
];
const FACTORY_ABI = [
  "function owner() view returns (address)",
  "function voter() view returns (address)",
  "function factoryRegistry() view returns (address)",
  "function poolImplementation() view returns (address)",
  "function allPoolsLength() view returns (uint256)",
  "function allPools(uint256) view returns (address)",
  "function getPool(address tokenA, address tokenB, int24 tickSpacing) view returns (address)",
];
const POOL_ABI = [
  "function factory() view returns (address)",
  "function token0() view returns (address)",
  "function token1() view returns (address)",
  "function tickSpacing() view returns (int24)",
];
const jsonable = (value) => JSON.parse(JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v)));
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();

async function runtimeMatches(address) {
  const fqn = (await hre.artifacts.getAllFullyQualifiedNames()).find((n) => n.endsWith(`:${NAME}`));
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  const [source] = fqn.split(":");
  const evm = buildInfo.output.contracts[source][NAME].evm;
  const expected = Buffer.from(evm.deployedBytecode.object, "hex");
  const actual = Buffer.from((await ethers.provider.getCode(address)).slice(2), "hex");
  if (expected.length !== actual.length) return { ok: false, fqn };
  for (const refs of Object.values(evm.deployedBytecode.immutableReferences || {})) {
    for (const { start, length } of refs) actual.fill(0, start, start + length);
  }
  return { ok: expected.equals(actual), fqn, solc: buildInfo.solcLongVersion };
}

/** The factory list adapter 3 holds, read from the chain, checked equal to CL_FACTORIES. */
async function adapter3Config(provider) {
  const a3 = new ethers.Contract(ADAPTER3, ADAPTER_ABI, provider);
  if (!same(await a3.executor(), EXECUTOR)) throw new Error("adapter 3 belongs to another executor");
  const live = await a3.factories();
  if (live.length !== CL_FACTORIES.length) throw new Error(`adapter 3 has ${live.length} factories, CL_FACTORIES ${CL_FACTORIES.length}`);
  for (const [i, [label, factory, keyMode, selector]] of CL_FACTORIES.entries()) {
    const config = await a3.factoryConfig(live[i]);
    if (!same(live[i], factory) || Number(config.keyMode) !== keyMode || !same(config.callbackSelector, selector)) {
      throw new Error(`adapter 3 factory ${i} (${label}) differs from CL_FACTORIES`);
    }
  }
  if (live.some((f) => same(f, AERO_CL_NEW))) throw new Error("adapter 3 already knows the new factory");
  return live;
}

/** The new factory is Aerodrome's own and every pool it lists is a clone of its fixed implementation. */
async function checkNewFactory(provider) {
  const fresh = new ethers.Contract(AERO_CL_NEW, FACTORY_ABI, provider);
  const known = new ethers.Contract(AERO_CL_OLD, FACTORY_ABI, provider);
  for (const fn of ["owner", "voter", "factoryRegistry"]) {
    const [a, b] = [await fresh[fn](), await known[fn]()];
    if (!same(a, b)) throw new Error(`new factory ${fn} ${a} differs from the Aero CL factory adapter 3 trusts (${b})`);
  }
  for (const [label, slot] of Object.entries(PROXY_SLOTS)) {
    if (BigInt(await provider.getStorage(AERO_CL_NEW, slot)) !== 0n) throw new Error(`new factory has an ${label} slot set`);
  }
  const implementation = await fresh.poolImplementation();
  if ((await provider.getCode(implementation)) === "0x") throw new Error("pool implementation has no code");
  const clone = `0x363d3d373d3d3d363d73${implementation.slice(2).toLowerCase()}5af43d82803e903d91602b57fd5bf3`;
  const count = Number(await fresh.allPoolsLength());
  const pools = [];
  for (let i = 0; i < count; i++) {
    const pool = await fresh.allPools(i);
    const p = new ethers.Contract(pool, POOL_ABI, provider);
    const [factory, token0, token1, tickSpacing] = await Promise.all([p.factory(), p.token0(), p.token1(), p.tickSpacing()]);
    if (!same(factory, AERO_CL_NEW)) throw new Error(`pool ${pool} names factory ${factory}`);
    if ((await provider.getCode(pool)).toLowerCase() !== clone) throw new Error(`pool ${pool} is not a clone of ${implementation}`);
    if (!same(await fresh.getPool(token0, token1, tickSpacing), pool)) throw new Error(`getPool does not return ${pool}`);
    pools.push({ pool, token0, token1, tickSpacing: Number(tickSpacing) });
  }
  if (!pools.length) throw new Error("the new factory lists no pools");
  return { implementation, pools };
}

async function preflight({ scheduling }) {
  const provider = ethers.provider;
  if ((await provider.getNetwork()).chainId !== 5042n) throw new Error("expected Arc mainnet (5042) or an Arc fork");
  const live3 = await adapter3Config(provider);
  const aero = await checkNewFactory(provider);
  const executor = new ethers.Contract(EXECUTOR, EXECUTOR_ABI, provider);
  if (await executor.paused()) throw new Error("executor is paused");
  if (scheduling && !same(await executor.owner(), OWNER)) throw new Error("executor owner changed: review before scheduling");
  const price = (await provider.getFeeData()).gasPrice ?? 0n;
  if (price > GAS_PRICE_CAP) throw new Error(`gas price ${price} above the cap`);
  console.log(`preflight ok: adapter 3 = CL_FACTORIES (${live3.length}); new factory shares owner/voter/registry with 0xb89d, no proxy, `
    + `${aero.pools.length} pools, each a clone of ${aero.implementation} found by getPool; gas price ${ethers.formatUnits(price, "gwei")} gwei`);
  return { executor, aero };
}

async function main() {
  const live = process.env.LIVE === "YES";
  const activate = process.env.ACTIVATE === "YES";
  const isFork = hre.network.name === "hardhat";
  let [signer] = await ethers.getSigners();
  if (isFork) {
    await hre.network.provider.send("evm_mine", []);
    await hre.network.provider.send("hardhat_impersonateAccount", [OWNER]);
    await hre.network.provider.send("hardhat_setBalance", [OWNER, "0x3635C9ADC5DEA00000"]);
    signer = await ethers.getSigner(OWNER);
  }
  if (!signer) throw new Error("no signer (PRIVATE_KEY)");
  const { executor: reader, aero } = await preflight({ scheduling: !activate });
  const executor = reader.connect(signer);
  const [current, active] = await executor.adapters(ADAPTER_ID);
  const record = fs.existsSync(RECORD) && !isFork ? JSON.parse(fs.readFileSync(RECORD, "utf8")) : null;

  if (activate) {
    const address = record?.contract?.address;
    if (!address) throw new Error(`no deployment record at ${RECORD}`);
    if (same(current, address) && active) { console.log(`adapter ${ADAPTER_ID} is already active: ${address}`); return; }
    const pending = await executor.pendingAdapters(ADAPTER_ID);
    if (!same(pending.implementation, address)) throw new Error(`pending adapter ${pending.implementation} is not the recorded ${address}`);
    if (!live) { console.log(`DRY RUN: would activate adapter ${ADAPTER_ID} (${address}), valid from ${new Date(Number(pending.validAt) * 1000).toISOString()}. Set LIVE=YES.`); return; }
    const receipt = await (await executor.activateAdapter(ADAPTER_ID)).wait();
    record.activation = { transactionHash: receipt.hash, blockNumber: receipt.blockNumber };
    fs.writeFileSync(RECORD, JSON.stringify(jsonable(record), null, 2) + "\n");
    console.log(`adapter ${ADAPTER_ID} active (tx ${receipt.hash}): the app's router routes the new Aero CL pools within a minute.`);
    return;
  }

  if (current !== ethers.ZeroAddress) throw new Error(`adapter slot ${ADAPTER_ID} is taken by ${current}: slots are never reused`);
  const pendingBefore = await executor.pendingAdapters(ADAPTER_ID);
  if (pendingBefore.implementation !== ethers.ZeroAddress) throw new Error(`adapter ${ADAPTER_ID} is already pending: ${pendingBefore.implementation}`);
  if (!isFork && signer.address !== OWNER) throw new Error(`signer ${signer.address} is not the executor owner ${OWNER}`);
  const list = [...CL_FACTORIES, NEW_ENTRY];
  const args = [EXECUTOR, list.map((f) => ethers.getAddress(f[1])), list.map((f) => f[2]), list.map((f) => f[3])];
  const factory = await ethers.getContractFactory(NAME, signer);
  const gas = await ethers.provider.estimateGas({ ...(await factory.getDeployTransaction(...args)), from: signer.address });
  console.log(`deploy estimate ${gas} gas; signer ${signer.address} holds ${ethers.formatUnits(await ethers.provider.getBalance(signer.address), 18)} USDC`);
  if (!live && !isFork) { console.log("DRY RUN: set LIVE=YES to deploy and schedule. Nothing sent."); return; }

  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  const receipt = await contract.deploymentTransaction().wait();
  const check = await runtimeMatches(contract.target);
  if (!check.ok) throw new Error("runtime bytecode differs from the artifact");
  const code = await ethers.provider.getCode(contract.target);
  if (code !== (await ethers.provider.getCode(ADAPTER3))) throw new Error("runtime bytecode differs from adapter 3's");
  const deployed = new ethers.Contract(contract.target, ADAPTER_ABI, ethers.provider);
  const answered = await deployed.factories();
  if (answered.length !== list.length || answered.some((f, i) => !same(f, list[i][1]))) throw new Error("deployed adapter answers another factory list");
  for (const p of aero.pools) {
    if (!same(await deployed.poolFor(p.token0, p.token1, AERO_CL_NEW, p.tickSpacing), p.pool)) throw new Error(`poolFor does not resolve ${p.pool}`);
  }
  console.log(`${NAME} -> ${contract.target} (tx ${receipt.hash}, gas ${receipt.gasUsed}); code identical to adapter 3; resolves all ${aero.pools.length} new pools`);
  const scheduled = await (await executor.scheduleAdapter(ADAPTER_ID, contract.target)).wait();
  const pending = await executor.pendingAdapters(ADAPTER_ID);
  if (!same(pending.implementation, contract.target)) throw new Error("schedule did not record the adapter");
  const out = {
    schemaVersion: 1,
    release: "aero-cl-adapter-7",
    chainId: 5042,
    executor: EXECUTOR,
    adapterId: ADAPTER_ID,
    replacesFactoryListOf: { adapterId: 3, address: ADAPTER3 },
    factories: list.map(([label, address, keyMode, callbackSelector]) => ({ label, address: ethers.getAddress(address), keyMode, callbackSelector })),
    newFactory: { address: AERO_CL_NEW, poolImplementation: aero.implementation, pools: aero.pools },
    contract: {
      contractName: NAME, fullyQualifiedName: check.fqn, address: contract.target, args,
      transactionHash: receipt.hash, blockNumber: receipt.blockNumber, gasUsed: receipt.gasUsed,
      runtimeCodeHash: ethers.keccak256(code), runtimeMatchesArtifact: true, runtimeEqualsAdapter3: true, solcLongVersion: check.solc,
    },
    schedule: { transactionHash: scheduled.hash, blockNumber: scheduled.blockNumber, validAt: pending.validAt },
  };
  if (isFork) {
    // The rest of the release on the fork: the two days pass, anyone activates, the slot holds the adapter.
    await hre.network.provider.send("evm_increaseTime", [2 * 86_400 + 60]);
    await hre.network.provider.send("evm_mine", []);
    await (await executor.activateAdapter(ADAPTER_ID)).wait();
    const [impl, on] = await executor.adapters(ADAPTER_ID);
    if (!same(impl, contract.target) || !on) throw new Error("fork: activation did not register the adapter");
    console.log(`fork: activated after the delay; adapter ${ADAPTER_ID} = ${impl}, active ${on}`);
    return;
  }
  fs.writeFileSync(RECORD, JSON.stringify(jsonable(out), null, 2) + "\n");
  console.log(`scheduled as adapter ${ADAPTER_ID} (tx ${scheduled.hash}); activate after ${new Date(Number(pending.validAt) * 1000).toISOString()} with ACTIVATE=YES LIVE=YES`);
  console.log("verify the source: RECORD=deployments/arcMainnet-aero-cl-adapter.json ETHERSCAN_API_KEY=<key> node scripts/verify-aggregator.js");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
