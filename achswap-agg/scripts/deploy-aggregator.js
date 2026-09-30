/**
 * AchSwap aggregator release (2026-10): one route executor and its five execution adapters,
 * all active from deployment. Protocol fee 25 bps (0.25%) of the output, paid on every swap
 * straight to the treasury Safe; there is no fee vault. Owner: the deployer.
 *
 *   id 1  AchNativeAliasAdapter          native USDC <-> 0x3600 ERC-20 (one balance on Arc)
 *   id 2  AchV2PairExecutionAdapter      V2 pairs (factories in direct-adapter-config.js)
 *   id 3  AchV3PoolExecutionAdapter      V3 and Slipstream pools (same config)
 *   id 4  AchV4HookExecutionAdapter      Uniswap V4 pools, with or without hooks
 *   id 5  AchLunyaPoolExecutionAdapter   Lunya pools
 *
 * The executor accepts adapters without a timelock only before its first activation, so the
 * whole set is registered and then activated in one run; later additions wait 2 days.
 *
 * Dry run (default): preflight and gas estimate, sends nothing.
 *   npx hardhat run scripts/deploy-aggregator.js --network arcMainnet
 * Fork rehearsal (everything on a local Arc fork, as the real deployer; no record written):
 *   FORK_ARC=1 ARC_RPC_URL=<rpc> LIVE=YES npx hardhat run scripts/deploy-aggregator.js
 * Live (resumable: a re-run continues from deployments/arcMainnet-aggregator.json):
 *   LIVE=YES npx hardhat run scripts/deploy-aggregator.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");
const { V2_FACTORIES, CL_FACTORIES } = require("./direct-adapter-config");

const { ethers } = hre;
const SAFE = ethers.getAddress("0x0dbd33291b0bc85e75465d0d7f261b4cf758bcf0");
const FEE_BPS = 25;
const ALIAS = "0x3600000000000000000000000000000000000000";
const SCALE = 1_000_000_000_000n;
const POOL_MANAGER = "0x8366a39CC670B4001A1121B8F6A443A643e40951";
const LUNYA_FACTORY = "0x711492DF23F320745de6fD7f0ab9564FDBfeA016";
const LUNYA_CALLBACK = "0xd9c40d3a";
// Pools the Lunya factory must resolve (sorted pair, pool type 0) for the release to proceed.
const LUNYA_POOLS = [
  ["0x3600000000000000000000000000000000000000", "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1", "0x97b08860eda601754a5f09cc440a30a854169e8c"],
  ["0x171A4217b86A807A64eB94757Db6849fb4bDbAA0", "0x3600000000000000000000000000000000000000", "0xf098c81c0bb583da23d30b3372f1c505499e1746"],
];
const DEPLOYER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";
const GAS_PRICE_CAP = 50_000_000_000n;
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-aggregator.json");

const EXECUTOR = "AchRouteExecutor";
const ADAPTERS = [
  { id: 1, name: "AchNativeAliasAdapter", args: (executor) => [executor, ALIAS, SCALE] },
  { id: 2, name: "AchV2PairExecutionAdapter", args: (executor) => [executor, V2_FACTORIES.map((f) => f[1]), V2_FACTORIES.map((f) => f[2]), V2_FACTORIES.map((f) => f[3])] },
  { id: 3, name: "AchV3PoolExecutionAdapter", args: (executor) => [executor, CL_FACTORIES.map((f) => f[1]), CL_FACTORIES.map((f) => f[2]), CL_FACTORIES.map((f) => f[3])] },
  { id: 4, name: "AchV4HookExecutionAdapter", args: (executor, owner) => [executor, POOL_MANAGER, owner] },
  { id: 5, name: "AchLunyaPoolExecutionAdapter", args: (executor) => [executor, LUNYA_FACTORY, LUNYA_CALLBACK] },
];

const jsonable = (value) => JSON.parse(JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v)));

async function fullyQualifiedName(name) {
  const fqn = (await hre.artifacts.getAllFullyQualifiedNames()).find((n) => n.endsWith(`:${name}`) && !n.includes("/test/"));
  if (!fqn) throw new Error(`no artifact for ${name}`);
  return fqn;
}

/** On-chain runtime equals the artifact once each immutable range is masked. */
async function runtimeMatches(name, address) {
  const fqn = await fullyQualifiedName(name);
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  const [source] = fqn.split(":");
  const evm = buildInfo.output.contracts[source][name].evm;
  const expected = Buffer.from(evm.deployedBytecode.object, "hex");
  const actual = Buffer.from((await ethers.provider.getCode(address)).slice(2), "hex");
  if (expected.length !== actual.length) return { ok: false, fqn, buildInfo };
  for (const refs of Object.values(evm.deployedBytecode.immutableReferences || {})) {
    for (const { start, length } of refs) actual.fill(0, start, start + length);
  }
  return { ok: expected.equals(actual), fqn, buildInfo };
}

async function preflight(signer) {
  const provider = ethers.provider;
  const net = await provider.getNetwork();
  if (net.chainId !== 5042n) throw new Error("expected Arc mainnet (5042) or an Arc fork");
  const safe = new ethers.Contract(SAFE, ["function getThreshold() view returns (uint256)", "function getOwners() view returns (address[])"], provider);
  const [threshold, owners] = await Promise.all([safe.getThreshold(), safe.getOwners()]);
  if (threshold < 2n || owners.length < 2) throw new Error("fee recipient is not a multi-owner Safe");
  const usdc = new ethers.Contract(ALIAS, ["function decimals() view returns (uint8)", "function balanceOf(address) view returns (uint256)"], provider);
  const block = await provider.getBlockNumber();
  const native = await provider.getBalance(signer.address, block);
  if ((await usdc.decimals()) !== 6n || (await usdc.balanceOf(signer.address, { blockTag: block })) !== native / SCALE) {
    throw new Error("native alias check failed");
  }
  for (const [label, address] of [...V2_FACTORIES, ...CL_FACTORIES, ["PoolManager", POOL_MANAGER], ["Lunya factory", LUNYA_FACTORY]]) {
    if ((await provider.getCode(address)) === "0x") throw new Error(`${label} ${address} has no code`);
  }
  const lunya = new ethers.Contract(LUNYA_FACTORY, ["function getPool(address,address,uint8) view returns (address)"], provider);
  for (const [a, b, pool] of LUNYA_POOLS) {
    if ((await lunya.getPool(a, b, 0)).toLowerCase() !== pool) throw new Error(`Lunya factory does not resolve ${pool}`);
  }
  const price = (await provider.getFeeData()).gasPrice ?? 0n;
  if (price > GAS_PRICE_CAP) throw new Error(`gas price ${price} above the ${GAS_PRICE_CAP} cap`);
  console.log(`preflight ok: Safe ${threshold}-of-${owners.length}, alias ok, ${V2_FACTORIES.length} V2 + ${CL_FACTORIES.length} CL factories, PoolManager, Lunya; gas price ${ethers.formatUnits(price, "gwei")} gwei`);
  return price;
}

async function estimate(signer, price) {
  let total = 0n;
  const placeholder = signer.address; // constructors only require a nonzero executor
  const executorFactory = await ethers.getContractFactory(EXECUTOR);
  total += await ethers.provider.estimateGas({ ...(await executorFactory.getDeployTransaction(SAFE, FEE_BPS, ALIAS, SCALE)), from: signer.address });
  for (const spec of ADAPTERS) {
    const f = await ethers.getContractFactory(spec.name);
    total += await ethers.provider.estimateGas({ ...(await f.getDeployTransaction(...spec.args(placeholder, signer.address))), from: signer.address });
  }
  total += BigInt(ADAPTERS.length) * 120_000n + 60_000n; // registrations and activation
  const balance = await ethers.provider.getBalance(signer.address);
  console.log(`estimated gas ${total} (~${ethers.formatUnits(total * price, 18)} USDC), deployer balance ${ethers.formatUnits(balance, 18)} USDC`);
  if (balance < (total * price * 3n) / 2n) throw new Error("deployer balance below 1.5x the estimated cost");
}

async function main() {
  const live = process.env.LIVE === "YES";
  const isFork = hre.network.name === "hardhat";
  let [signer] = await ethers.getSigners();
  if (isFork) {
    await hre.network.provider.send("evm_mine", []);
    await hre.network.provider.send("hardhat_impersonateAccount", [DEPLOYER]);
    signer = await ethers.getSigner(DEPLOYER);
  }
  if (!signer) throw new Error("no signer (PRIVATE_KEY)");
  if (!isFork && signer.address !== DEPLOYER) throw new Error(`signer ${signer.address} is not the release deployer`);
  console.log(`network=${hre.network.name} deployer=${signer.address} live=${live}`);
  const price = await preflight(signer);
  await estimate(signer, price);
  if (!live) { console.log("DRY RUN: set LIVE=YES to broadcast. Nothing sent."); return; }

  const record = !isFork && fs.existsSync(RECORD) ? JSON.parse(fs.readFileSync(RECORD, "utf8")) : {
    schemaVersion: 1,
    release: "aggregator-2026-10",
    chainId: 5042,
    deployer: signer.address,
    owner: signer.address,
    protocolFee: { recipient: SAFE, bps: FEE_BPS },
    nativeAlias: ALIAS,
    nativeScale: SCALE.toString(),
    sources: {
      v2Factories: V2_FACTORIES.map(([label, factory, m, d]) => ({ label, factory, fee: `${d - m}/${d}` })),
      clFactories: CL_FACTORIES.map(([label, factory, keyMode, selector]) => ({ label, factory, key: keyMode === 1 ? "fee" : "tickSpacing", callbackSelector: selector })),
      poolManager: POOL_MANAGER,
      lunya: { factory: LUNYA_FACTORY, callbackSelector: LUNYA_CALLBACK },
    },
    contracts: {},
  };
  const save = () => { if (!isFork) fs.writeFileSync(RECORD, JSON.stringify(jsonable(record), null, 2) + "\n"); };

  async function deploy(key, name, args) {
    if (record.contracts[key]?.address) {
      console.log(`${name}: already deployed at ${record.contracts[key].address}`);
      return record.contracts[key].address;
    }
    const factory = await ethers.getContractFactory(name, signer);
    const contract = await factory.deploy(...args);
    await contract.waitForDeployment();
    const receipt = await contract.deploymentTransaction().wait();
    const check = await runtimeMatches(name, contract.target);
    if (!check.ok) throw new Error(`${name}: runtime bytecode differs from the artifact`);
    record.contracts[key] = {
      contractName: name, fullyQualifiedName: check.fqn, address: contract.target, args: jsonable(args),
      transactionHash: receipt.hash, blockNumber: receipt.blockNumber, gasUsed: receipt.gasUsed.toString(),
      runtimeCodeHash: ethers.keccak256(await ethers.provider.getCode(contract.target)), solcLongVersion: check.buildInfo.solcLongVersion,
    };
    console.log(`${name} -> ${contract.target} (tx ${receipt.hash}, block ${receipt.blockNumber}, gas ${receipt.gasUsed})`);
    save();
    return contract.target;
  }

  const executorAddress = await deploy("executor", EXECUTOR, [SAFE, FEE_BPS, ALIAS, SCALE]);
  const executor = await ethers.getContractAt(EXECUTOR, executorAddress, signer);
  if ((await executor.owner()) !== signer.address) throw new Error("executor owner is not the deployer");
  const adapterAddresses = {};
  for (const spec of ADAPTERS) {
    adapterAddresses[spec.id] = await deploy(`adapter${spec.id}`, spec.name, spec.args(executorAddress, signer.address));
    record.contracts[`adapter${spec.id}`].adapterId = spec.id;
  }

  // Read back what the constructors fixed.
  const at = (name, address) => ethers.getContractAt(name, address);
  for (const spec of ADAPTERS) {
    const adapter = await at(spec.name, adapterAddresses[spec.id]);
    if ((await adapter.executor()) !== executorAddress) throw new Error(`${spec.name}: executor mismatch`);
  }
  const v2 = await at("AchV2PairExecutionAdapter", adapterAddresses[2]);
  for (const [label, factory, m, d] of V2_FACTORIES) {
    const fee = await v2.feeConfig(factory);
    if (Number(fee.multiplier) !== m || Number(fee.denominator) !== d) throw new Error(`V2 fee mismatch for ${label}`);
  }
  const cl = await at("AchV3PoolExecutionAdapter", adapterAddresses[3]);
  for (const [label, factory, keyMode, selector] of CL_FACTORIES) {
    const config = await cl.factoryConfig(factory);
    if (Number(config.keyMode) !== keyMode || config.callbackSelector !== selector) throw new Error(`CL config mismatch for ${label}`);
  }
  const v4 = await at("AchV4HookExecutionAdapter", adapterAddresses[4]);
  if ((await v4.poolManager()) !== POOL_MANAGER || (await v4.owner()) !== signer.address) throw new Error("V4 adapter config mismatch");
  const lunya = await at("AchLunyaPoolExecutionAdapter", adapterAddresses[5]);
  if ((await lunya.factory()) !== LUNYA_FACTORY || (await lunya.callbackSelector()) !== LUNYA_CALLBACK) throw new Error("Lunya adapter config mismatch");
  const alias = await at("AchNativeAliasAdapter", adapterAddresses[1]);
  if ((await alias.nativeAlias()) !== ALIAS || (await alias.nativeScale()) !== SCALE) throw new Error("alias adapter config mismatch");

  // Register the set, then activate (closes timelock-free registration for good).
  for (const spec of ADAPTERS) {
    const current = await executor.adapters(spec.id);
    if (current.implementation === adapterAddresses[spec.id] && current.active) continue;
    if (await executor.initialized()) throw new Error(`id ${spec.id} missing after activation`);
    const receipt = await (await executor.addInitialAdapter(spec.id, adapterAddresses[spec.id])).wait();
    record.contracts[`adapter${spec.id}`].registration = { tx: receipt.hash, block: receipt.blockNumber };
    console.log(`registered id ${spec.id} ${spec.name} (tx ${receipt.hash})`);
    save();
  }
  if (!(await executor.initialized())) {
    const receipt = await (await executor.activate()).wait();
    record.activation = { tx: receipt.hash, block: receipt.blockNumber };
    console.log(`activated (tx ${receipt.hash})`);
    save();
  }

  // Final state.
  const fee = await executor.feeConfig();
  if (fee.protocolFeeRecipient !== SAFE || Number(fee.protocolFeeBps) !== FEE_BPS || fee.version !== 1n) throw new Error("fee config mismatch");
  if (await executor.paused()) throw new Error("executor paused after activation");
  if ((await executor.nativeAlias()) !== ALIAS || (await executor.nativeScale()) !== SCALE) throw new Error("executor native config mismatch");
  for (const spec of ADAPTERS) {
    const a = await executor.adapters(spec.id);
    if (a.implementation !== adapterAddresses[spec.id] || !a.active) throw new Error(`id ${spec.id} not active`);
  }
  record.verifiedState = { at: new Date().toISOString(), feeRecipient: SAFE, feeBps: FEE_BPS, feeConfigVersion: 1, paused: false,
    adapters: ADAPTERS.map((s) => ({ id: s.id, name: s.name, address: adapterAddresses[s.id], active: true })) };
  save();
  console.log(`executor ${executorAddress}: fee ${FEE_BPS} bps to ${SAFE}, adapters ${ADAPTERS.map((s) => s.id).join(",")} active`);
  console.log(isFork ? "FORK REHEARSAL: no record written." : `record: ${RECORD}`);
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
