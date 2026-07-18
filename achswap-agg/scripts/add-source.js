const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 2;
const CONTRACTS_RELEASE = "2026-07-native-tax-v2";

function deploymentPath() {
  return process.env.DEPLOYMENT_FILE || path.join(__dirname, "..", "deployments", `${hre.network.name}.json`);
}

function readDeployment() {
  const file = deploymentPath();
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function writeDeployment(deployment) {
  fs.writeFileSync(deploymentPath(), `${JSON.stringify(deployment, null, 2)}\n`);
}

function requiredAddress(name) {
  const value = process.env[name];
  if (!hre.ethers.isAddress(value || "") || value === hre.ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return hre.ethers.getAddress(value);
}

function optionalAddress(name) {
  const value = process.env[name];
  if (!value) return hre.ethers.ZeroAddress;
  if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) throw new Error(`${name} invalid address`);
  return hre.ethers.getAddress(value);
}

function sourceNativeAddress(profile) {
  const explicit = process.env.NATIVE_ASSET
    || (profile === "wrapped" ? process.env.WUSDC : process.env.ARC_USDC);
  if (!explicit) throw new Error("NATIVE_ASSET is required for every added V2/V3 source");
  const raw = explicit;
  if (!hre.ethers.isAddress(raw || "") || raw === hre.ethers.ZeroAddress) {
    throw new Error("NATIVE_ASSET must be a non-zero address for V2/V3 sources");
  }
  return hre.ethers.getAddress(raw);
}

function uintListEnv(name) {
  return (process.env[name] || "")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean)
    .map((value) => {
      const parsed = Number(value);
      if (!Number.isSafeInteger(parsed) || parsed <= 0) throw new Error(`${name} invalid number: ${value}`);
      return parsed;
    });
}

function sourceId() {
  return hre.ethers.encodeBytes32String((process.env.SOURCE_ID || `${process.env.SOURCE_KIND || "SOURCE"}`).slice(0, 31));
}

function v4PoolsEnv() {
  const parsed = JSON.parse(process.env.V4_POOLS_JSON || "[]");
  if (!Array.isArray(parsed)) throw new Error("V4_POOLS_JSON must be an array");
  return parsed.map((pool, index) => {
    const hooks = pool.hooks || hre.ethers.ZeroAddress;
    if (!hre.ethers.isAddress(pool.currency0) || !hre.ethers.isAddress(pool.currency1) || !hre.ethers.isAddress(hooks)) {
      throw new Error(`V4_POOLS_JSON[${index}] invalid address`);
    }
    return {
      currency0: hre.ethers.getAddress(pool.currency0),
      currency1: hre.ethers.getAddress(pool.currency1),
      fee: Number(pool.fee),
      tickSpacing: Number(pool.tickSpacing),
      hooks: hre.ethers.getAddress(hooks),
    };
  });
}

async function deploy(name, args) {
  const factory = await hre.ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  console.log(`${name}: ${await contract.getAddress()}`);
  return contract;
}

async function waitTx(txPromise, label) {
  const tx = await txPromise;
  const receipt = await tx.wait();
  console.log(`${label}: ${receipt.hash}`);
}

async function requireCode(address, label) {
  if (await hre.ethers.provider.getCode(address) === "0x") {
    throw new Error(`${label} has no contract code at ${address}`);
  }
}

async function validateDeployment(deployment) {
  if (
    deployment.schemaVersion !== DEPLOYMENT_SCHEMA_VERSION
    || deployment.contractsRelease !== CONTRACTS_RELEASE
  ) {
    throw new Error("Deployment file predates the July 2026 contracts; deploy a fresh release before adding sources");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId does not match provider");

  const c = deployment.contracts;
  await requireCode(c.quoteEngine, "QuoteEngine");
  await requireCode(c.executionRouter, "ExecutionRouter");
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", c.quoteEngine);
  const executionRouter = await hre.ethers.getContractAt("AchExecutionRouter", c.executionRouter);
  if ((await quoteEngine.router()) !== c.executionRouter) throw new Error("QuoteEngine router mismatch");
  if ((await executionRouter.quoteEngine()) !== c.quoteEngine) throw new Error("ExecutionRouter quote engine mismatch");

  for (const [name, contractName] of [
    ["v2Adapter", "AchV2Adapter"],
    ["v3Adapter", "AchV3Adapter"],
    ["v4Adapter", "AchV4Adapter"],
  ]) {
    await requireCode(c[name], name);
    const adapter = await hre.ethers.getContractAt(contractName, c[name]);
    if ((await adapter.executor()) !== c.executionRouter) throw new Error(`${name} executor mismatch`);
  }
}

async function main() {
  const deployment = readDeployment();
  await validateDeployment(deployment);
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const kind = String(process.env.SOURCE_KIND || "").toLowerCase();
  const nativeProfile = String(
    process.env.NATIVE_PROFILE || deployment.dependencies.nativeProfile || "wrapped",
  ).toLowerCase();
  if (nativeProfile !== "wrapped" && nativeProfile !== "arc-native") {
    throw new Error("NATIVE_PROFILE must be wrapped or arc-native");
  }

  let adapter;
  let protocol;
  let router = hre.ethers.ZeroAddress;
  let factory = hre.ethers.ZeroAddress;
  let quoter = hre.ethers.ZeroAddress;
  let nativeAsset = hre.ethers.ZeroAddress;
  let nativeScale = 0;
  let poolManager = hre.ethers.ZeroAddress;
  let registeredPools = [];
  let v2MaxHops = null;
  let v3FeeTiers = [];
  let v3FeeSplits = [];

  if (kind === "v2") {
    protocol = 1;
    router = requiredAddress("V2_ROUTER");
    factory = requiredAddress("V2_FACTORY");
    nativeAsset = sourceNativeAddress(nativeProfile);
    await requireCode(router, "V2_ROUTER");
    await requireCode(factory, "V2_FACTORY");
    await requireCode(nativeAsset, "NATIVE_ASSET");
    nativeScale = Number(process.env.NATIVE_SCALE || deployment.dependencies.nativeScale || "1000000000000");
    if (!Number.isSafeInteger(nativeScale) || nativeScale <= 0) throw new Error("NATIVE_SCALE invalid");
    adapter = nativeProfile === "wrapped"
      ? await deploy("AchV2Adapter", [router, factory, nativeAsset])
      : await deploy("AchV2NativeTokenAdapter", [router, factory, nativeAsset, nativeScale]);
    v2MaxHops = Number(process.env.V2_MAX_HOPS || "0");
    if (v2MaxHops > 0) await waitTx(adapter.setMaxHops(v2MaxHops), "V2.setMaxHops");
  } else if (kind === "v3") {
    protocol = 2;
    router = requiredAddress("V3_ROUTER");
    factory = requiredAddress("V3_FACTORY");
    quoter = requiredAddress("V3_QUOTER");
    nativeAsset = sourceNativeAddress(nativeProfile);
    await requireCode(router, "V3_ROUTER");
    await requireCode(factory, "V3_FACTORY");
    await requireCode(quoter, "V3_QUOTER");
    await requireCode(nativeAsset, "NATIVE_ASSET");
    nativeScale = Number(process.env.NATIVE_SCALE || deployment.dependencies.nativeScale || "1000000000000");
    if (!Number.isSafeInteger(nativeScale) || nativeScale <= 0) throw new Error("NATIVE_SCALE invalid");
    adapter = nativeProfile === "wrapped"
      ? await deploy("AchV3Adapter", [router, factory, quoter, nativeAsset])
      : await deploy("AchV3NativeTokenAdapter", [router, factory, quoter, nativeAsset, nativeScale]);
    v3FeeTiers = uintListEnv("V3_FEE_TIERS");
    if (v3FeeTiers.length > 0) await waitTx(adapter.setFeeTiers(v3FeeTiers), "V3.setFeeTiers");
    v3FeeSplits = uintListEnv("V3_FEE_SPLIT_BPS");
    if (v3FeeSplits.length > 0) await waitTx(adapter.setFeeSplitBps(v3FeeSplits), "V3.setFeeSplitBps");
  } else if (kind === "v4") {
    protocol = 3;
    poolManager = requiredAddress("POOL_MANAGER");
    await requireCode(poolManager, "POOL_MANAGER");
    adapter = await deploy("AchV4Adapter", [poolManager]);
    registeredPools = v4PoolsEnv();
    for (const pool of registeredPools) await waitTx(adapter.registerPool(pool), `V4.registerPool(${pool.currency0}/${pool.currency1})`);
  } else {
    throw new Error("SOURCE_KIND must be v2, v3, or v4");
  }

  const adapterAddress = await adapter.getAddress();
  const sourceIdBytes32 = sourceId();
  await waitTx(adapter.setExecutor(deployment.contracts.executionRouter), "Adapter.setExecutor");
  await waitTx(
    quoteEngine.addAdapterWithMetadata(adapterAddress, protocol, sourceIdBytes32, router, factory, quoter, nativeAsset),
    "QuoteEngine.addAdapterWithMetadata",
  );
  const adapterIndex = Number((await quoteEngine.adapterCount()) - 1n);

  deployment.extraSources = deployment.extraSources || [];
  deployment.extraSources.push({
    kind,
    adapter: adapterAddress,
    protocol,
    sourceId: process.env.SOURCE_ID || kind,
    sourceIdBytes32,
    adapterIndex,
    adapterMask: (1n << BigInt(adapterIndex)).toString(),
    router,
    factory,
    quoter,
    poolManager,
    nativeProfile,
    nativeAsset,
    nativeScale,
    v2MaxHops,
    v3FeeTiers,
    v3FeeSplits,
    v4Pools: registeredPools,
    timestamp: new Date().toISOString(),
  });
  writeDeployment(deployment);
  console.log(`Saved: ${deploymentPath()}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
