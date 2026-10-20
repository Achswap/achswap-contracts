/**
 * AchRouteExecutorV2 release (2026-10-20): the route executor with ~22% less gas per swap and its five adapters, all
 * active from deployment (registered before activation: no two-day delay). Same fee (25 bps of the output, straight to
 * the treasury Safe), same sources, same owner (the deployer). Native USDC needs no adapter any more (it is the 0x3600
 * ERC20 balance), so the ids are the old ones without 1:
 *
 *   id 2  AchV2PairAdapterV2           V2 pairs (factories in direct-adapter-config.js)
 *   id 3  AchV3PoolAdapterV2           V3 and Slipstream pools (same config)
 *   id 4  AchV4HookAdapterV2           Uniswap V4 pools, with or without hooks (the live adapter's denied hooks copied)
 *   id 5  AchLunyaPoolAdapterV2        Lunya pools
 *   id 6  AchVirtualsBondingAdapterV2  Virtuals launch curves
 *
 * Preflight also proves the new adapters are configured exactly like the live ones (AchRouteExecutor's adapters 2-6),
 * so the new executor routes what the old one routes. Before/after gas: reports/gas/route-executor-v2-before-after.md.
 *
 * Dry run (default): preflight and gas estimate, sends nothing.
 *   npx hardhat run scripts/deploy-route-executor-v2.js --network arcMainnet
 * Live (resumable: a re-run continues from deployments/arcMainnet-route-executor-v2.json):
 *   LIVE=YES npx hardhat run scripts/deploy-route-executor-v2.js --network arcMainnet
 * Then the gasless executor's targets (immediate, owner only):
 *   EXECUTOR=<sponsored v3> COMMAND=add-target ADDRESS=<executor v2> CONFIRM=YES npx hardhat run scripts/manage-sponsored-executor.js --network arcMainnet
 *   EXECUTOR=<sponsored v3> COMMAND=add-spender ADDRESS=<executor v2> CONFIRM=YES npx hardhat run scripts/manage-sponsored-executor.js --network arcMainnet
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
const BONDING = ethers.getAddress("0xe026b7f0fac92f611495fc482c6493b9955ecafa");
const FROUTER = ethers.getAddress("0xb0cae8fe86ad8b852bf93825bb878ea5c5af1c89");
const FFACTORY = ethers.getAddress("0x7841c01489be445dc038201f8d5d21b6052a955e");
const VIRTUAL = ethers.getAddress("0x8c4252c87081c88c6ad57d6dd97e1cafebf842b7");
const DEPLOYER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";
// AchRouteExecutor and its adapters (deployments/arcMainnet-aggregator.json, Virtuals from arcMainnet-virtuals-adapter.json).
const V1 = {
  executor: "0x1B844738455b8060D12839331b35893526E9d314",
  2: "0x5Bb3251A2d803751d179f717e2df1739a3e01fD1", 3: "0xb9b9Ab2daee19b4DD2aB3194ae578605A5F4bffD", 4: "0x74A60d5aAA7515b199Ce4aAd4E6D2eB7f25F0E16",
  5: "0x4383d30E2EFb44aDB8Af8f05754963df93388c88", 6: "0x416660F95772Eb502E1B3E18025477EAF551c106",
};
const GAS_PRICE_CAP = 50_000_000_000n;
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-route-executor-v2.json");

const EXECUTOR = "AchRouteExecutorV2";
const ADAPTERS = [
  { id: 2, name: "AchV2PairAdapterV2", args: (executor) => [executor, V2_FACTORIES.map((f) => f[1]), V2_FACTORIES.map((f) => f[2]), V2_FACTORIES.map((f) => f[3])] },
  { id: 3, name: "AchV3PoolAdapterV2", args: (executor) => [executor, CL_FACTORIES.map((f) => f[1]), CL_FACTORIES.map((f) => f[2]), CL_FACTORIES.map((f) => f[3])] },
  { id: 4, name: "AchV4HookAdapterV2", args: (executor, owner) => [executor, POOL_MANAGER, ALIAS, SCALE, owner] },
  { id: 5, name: "AchLunyaPoolAdapterV2", args: (executor) => [executor, LUNYA_FACTORY, LUNYA_CALLBACK] },
  { id: 6, name: "AchVirtualsBondingAdapterV2", args: (executor) => [executor, BONDING, FROUTER, FFACTORY, VIRTUAL] },
];

const jsonable = (value) => JSON.parse(JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v)));
const read = (address, sig) => new ethers.Contract(address, [sig], ethers.provider);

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

// The live V4 adapter's deployment block (the router scans its HookDenied events from here too).
const V1_HOOK_ADAPTER_BLOCK = 23_596_902;
// Logs come from Arc's public RPC: keyed plans can cap eth_getLogs ranges (Alchemy's free tier: 10 blocks).
const LOGS_RPC = process.env.LOGS_RPC_URL || "https://rpc.mainnet.arc.io";

/** Hooks the live V4 adapter denies now: every hook its HookDenied events name, kept if deniedHook() is still true. */
async function deniedHooks() {
  const logsProvider = new ethers.JsonRpcProvider(LOGS_RPC, 5042, { staticNetwork: true });
  const adapter = new ethers.Contract(V1[4], ["event HookDenied(address indexed hook, bool denied)", "function deniedHook(address) view returns (bool)"], ethers.provider);
  const topic = adapter.interface.getEvent("HookDenied").topicHash;
  const latest = await logsProvider.getBlockNumber();
  const seen = new Set();
  for (let start = V1_HOOK_ADAPTER_BLOCK; start <= latest; start += 10_000) {
    const logs = await logsProvider.getLogs({ address: V1[4], topics: [topic], fromBlock: start, toBlock: Math.min(latest, start + 9_999) });
    for (const log of logs) seen.add(ethers.getAddress("0x" + log.topics[1].slice(26)));
  }
  const denied = [];
  for (const hook of seen) if (await adapter.deniedHook(hook)) denied.push(hook);
  return denied;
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
  if ((await usdc.decimals()) !== 6n || (await usdc.balanceOf(signer.address, { blockTag: block })) !== native / SCALE) throw new Error("native alias check failed");
  // The new set routes exactly what the live one does.
  const v1Fee = await read(V1.executor, "function feeConfig() view returns (address,uint16,uint64)").feeConfig();
  if (v1Fee[0] !== SAFE || Number(v1Fee[1]) !== FEE_BPS) throw new Error(`live fee ${v1Fee[1]} bps to ${v1Fee[0]} differs from ${FEE_BPS} to ${SAFE}`);
  const v2Live = [...(await read(V1[2], "function factories() view returns (address[])").factories())].map((a) => a.toLowerCase());
  if (JSON.stringify(v2Live) !== JSON.stringify(V2_FACTORIES.map((f) => f[1].toLowerCase()))) throw new Error("V2 factories differ from the live adapter");
  for (const [label, factory, m, d] of V2_FACTORIES) {
    const fee = await read(V1[2], "function feeConfig(address) view returns (uint32 multiplier,uint32 denominator)").feeConfig(factory);
    if (Number(fee.multiplier) !== m || Number(fee.denominator) !== d) throw new Error(`V2 fee for ${label} differs from the live adapter`);
  }
  const clLive = [...(await read(V1[3], "function factories() view returns (address[])").factories())].map((a) => a.toLowerCase());
  if (JSON.stringify(clLive) !== JSON.stringify(CL_FACTORIES.map((f) => f[1].toLowerCase()))) throw new Error("CL factories differ from the live adapter");
  for (const [label, factory, keyMode, selector] of CL_FACTORIES) {
    const c = await read(V1[3], "function factoryConfig(address) view returns (uint8 keyMode,bytes4 callbackSelector)").factoryConfig(factory);
    if (Number(c.keyMode) !== keyMode || c.callbackSelector !== selector) throw new Error(`CL config for ${label} differs from the live adapter`);
  }
  if ((await read(V1[4], "function poolManager() view returns (address)").poolManager()) !== POOL_MANAGER) throw new Error("PoolManager differs from the live adapter");
  if ((await read(V1[5], "function factory() view returns (address)").factory()) !== LUNYA_FACTORY
    || (await read(V1[5], "function callbackSelector() view returns (bytes4)").callbackSelector()) !== LUNYA_CALLBACK) throw new Error("Lunya config differs from the live adapter");
  for (const [fn, expected] of [["bonding", BONDING], ["fRouter", FROUTER], ["fFactory", FFACTORY], ["assetToken", VIRTUAL]]) {
    if ((await read(V1[6], `function ${fn}() view returns (address)`)[fn]()) !== expected) throw new Error(`Virtuals ${fn} differs from the live adapter`);
  }
  for (const [label, address] of [...V2_FACTORIES, ...CL_FACTORIES, ["PoolManager", POOL_MANAGER], ["Lunya factory", LUNYA_FACTORY],
    ["Bonding", BONDING], ["FRouter", FROUTER], ["FFactory", FFACTORY], ["VIRTUAL", VIRTUAL]]) {
    if ((await provider.getCode(address)) === "0x") throw new Error(`${label} ${address} has no code`);
  }
  const price = (await provider.getFeeData()).gasPrice ?? 0n;
  if (price > GAS_PRICE_CAP) throw new Error(`gas price ${price} above the ${GAS_PRICE_CAP} cap`);
  const denied = await deniedHooks();
  console.log(`preflight ok: Safe ${threshold}-of-${owners.length}, alias ok, config equal to the live adapters (${V2_FACTORIES.length} V2 + ${CL_FACTORIES.length} CL factories,`
    + ` PoolManager, Lunya, Virtuals), ${denied.length} denied hook(s) to copy; gas price ${ethers.formatUnits(price, "gwei")} gwei`);
  return { price, denied };
}

async function estimate(signer, price, denied) {
  let total = 0n;
  const placeholder = signer.address; // constructors only require a nonzero executor
  const executorFactory = await ethers.getContractFactory(EXECUTOR);
  total += await ethers.provider.estimateGas({ ...(await executorFactory.getDeployTransaction(SAFE, FEE_BPS, ALIAS, SCALE)), from: signer.address });
  for (const spec of ADAPTERS) {
    const f = await ethers.getContractFactory(spec.name);
    total += await ethers.provider.estimateGas({ ...(await f.getDeployTransaction(...spec.args(placeholder, signer.address))), from: signer.address });
  }
  total += BigInt(ADAPTERS.length) * 120_000n + 60_000n + BigInt(denied.length) * 60_000n; // registrations, activation, hook denials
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
  const { price, denied } = await preflight(signer);
  await estimate(signer, price, denied);
  if (!live) { console.log("DRY RUN: set LIVE=YES to broadcast. Nothing sent."); return; }

  const record = !isFork && fs.existsSync(RECORD) ? JSON.parse(fs.readFileSync(RECORD, "utf8")) : {
    schemaVersion: 1,
    release: "route-executor-v2-2026-10",
    chainId: 5042,
    deployer: signer.address,
    owner: signer.address,
    replaces: V1.executor,
    protocolFee: { recipient: SAFE, bps: FEE_BPS },
    nativeAlias: ALIAS,
    nativeScale: SCALE.toString(),
    routeFormat: "v2 packed: uint8 version(2) | uint8 branches | per branch uint128 amountIn | uint8 steps | per step uint16 adapterId | address tokenOut | uint16 dataLength | data",
    sources: {
      v2Factories: V2_FACTORIES.map(([label, factory, m, d]) => ({ label, factory, fee: `${d - m}/${d}` })),
      clFactories: CL_FACTORIES.map(([label, factory, keyMode, selector]) => ({ label, factory, key: keyMode === 1 ? "fee" : "tickSpacing", callbackSelector: selector })),
      poolManager: POOL_MANAGER,
      lunya: { factory: LUNYA_FACTORY, callbackSelector: LUNYA_CALLBACK },
      virtuals: { bonding: BONDING, fRouter: FROUTER, fFactory: FFACTORY, assetToken: VIRTUAL },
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
  const at = (name, address) => ethers.getContractAt(name, address, signer);
  for (const spec of ADAPTERS) {
    const adapter = await at(spec.name, adapterAddresses[spec.id]);
    if ((await adapter.executor()) !== executorAddress) throw new Error(`${spec.name}: executor mismatch`);
  }
  const v2 = await at("AchV2PairAdapterV2", adapterAddresses[2]);
  for (const [label, factory, m, d] of V2_FACTORIES) {
    const fee = await v2.feeConfig(factory);
    if (Number(fee.multiplier) !== m || Number(fee.denominator) !== d) throw new Error(`V2 fee mismatch for ${label}`);
  }
  const cl = await at("AchV3PoolAdapterV2", adapterAddresses[3]);
  for (const [label, factory, keyMode, selector] of CL_FACTORIES) {
    const config = await cl.factoryConfig(factory);
    if (Number(config.keyMode) !== keyMode || config.callbackSelector !== selector) throw new Error(`CL config mismatch for ${label}`);
  }
  const v4 = await at("AchV4HookAdapterV2", adapterAddresses[4]);
  if ((await v4.poolManager()) !== POOL_MANAGER || (await v4.owner()) !== signer.address
    || (await v4.nativeAlias()) !== ALIAS || (await v4.nativeScale()) !== SCALE) throw new Error("V4 adapter config mismatch");
  const lunya = await at("AchLunyaPoolAdapterV2", adapterAddresses[5]);
  if ((await lunya.factory()) !== LUNYA_FACTORY || (await lunya.callbackSelector()) !== LUNYA_CALLBACK) throw new Error("Lunya adapter config mismatch");
  const vfun = await at("AchVirtualsBondingAdapterV2", adapterAddresses[6]);
  if ((await vfun.bonding()) !== BONDING || (await vfun.fRouter()) !== FROUTER || (await vfun.fFactory()) !== FFACTORY
    || (await vfun.assetToken()) !== VIRTUAL) throw new Error("Virtuals adapter config mismatch");

  // The live V4 adapter's hook denials carry over before anything can route through the new one.
  record.deniedHooks = record.deniedHooks ?? [];
  for (const hook of denied) {
    if (await v4.deniedHook(hook)) continue;
    const receipt = await (await v4.setHookDenied(hook, true)).wait();
    record.deniedHooks.push({ hook, tx: receipt.hash, block: receipt.blockNumber });
    console.log(`denied hook ${hook} (tx ${receipt.hash})`);
    save();
  }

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
  for (const hook of denied) if (!(await v4.deniedHook(hook))) throw new Error(`hook ${hook} not denied`);
  record.verifiedState = { at: new Date().toISOString(), feeRecipient: SAFE, feeBps: FEE_BPS, feeConfigVersion: 1, paused: false,
    adapters: ADAPTERS.map((s) => ({ id: s.id, name: s.name, address: adapterAddresses[s.id], active: true })), deniedHooks: denied };
  save();
  console.log(`executor ${executorAddress}: fee ${FEE_BPS} bps to ${SAFE}, adapters ${ADAPTERS.map((s) => s.id).join(",")} active, ${denied.length} hook(s) denied`);
  console.log(isFork ? "FORK REHEARSAL: no record written." : `record: ${RECORD}`);
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
