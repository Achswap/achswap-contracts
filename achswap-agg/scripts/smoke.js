const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 2;
const CONTRACTS_RELEASE = "2026-07-native-tax-v2";

function sameAddress(a, b) {
  return String(a).toLowerCase() === String(b).toLowerCase();
}

function readDeployment() {
  const deploymentPath = process.env.DEPLOYMENT_FILE || path.join(__dirname, "..", "deployments", `${hre.network.name}.json`);
  if (!fs.existsSync(deploymentPath)) throw new Error(`Deployment file not found: ${deploymentPath}`);
  return JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
}

async function requireCode(address, label) {
  const code = await hre.ethers.provider.getCode(address);
  if (code === "0x") throw new Error(`${label} has no code at ${address}`);
  console.log(`${label}: ${address}`);
}

async function main() {
  const deployment = readDeployment();
  const c = deployment.contracts;
  const d = deployment.dependencies;
  if (
    deployment.schemaVersion !== DEPLOYMENT_SCHEMA_VERSION
    || deployment.contractsRelease !== CONTRACTS_RELEASE
  ) {
    throw new Error("Deployment file is not the July 2026 contracts release");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId mismatch");

  await requireCode(c.vault, "AchVault");
  await requireCode(c.v2Adapter, "AchV2Adapter");
  await requireCode(c.v3Adapter, "AchV3Adapter");
  await requireCode(c.v4Adapter, "AchV4Adapter");
  await requireCode(c.quoteEngine, "AchQuoteEngine");
  await requireCode(c.executionRouter, "AchExecutionRouter");
  if (c.gasless) await requireCode(c.gasless, "AchSwapGasless");

  const vault = await hre.ethers.getContractAt("AchVault", c.vault);
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", c.quoteEngine);
  const router = await hre.ethers.getContractAt("AchExecutionRouter", c.executionRouter);
  const gasless = c.gasless ? await hre.ethers.getContractAt("AchSwapGasless", c.gasless) : null;
  const arcNative = d.nativeProfile === "arc-native";
  const v2Adapter = await hre.ethers.getContractAt(
    arcNative ? "AchV2NativeTokenAdapter" : "AchV2Adapter",
    c.v2Adapter,
  );
  const v3Adapter = await hre.ethers.getContractAt(
    arcNative ? "AchV3NativeTokenAdapter" : "AchV3Adapter",
    c.v3Adapter,
  );
  const v4Adapter = await hre.ethers.getContractAt("AchV4Adapter", c.v4Adapter);

  const adapterCount = await quoteEngine.adapterCount();
  const expectedAdapterCount = 3n + BigInt((deployment.extraSources || []).length);
  if (adapterCount !== expectedAdapterCount) {
    throw new Error(`Expected ${expectedAdapterCount} adapters, got ${adapterCount}`);
  }

  for (const [index, expectedAddress] of [c.v2Adapter, c.v3Adapter, c.v4Adapter].entries()) {
    const info = await quoteEngine.adapters(index);
    if (!sameAddress(info.adapter, expectedAddress) || !info.active) {
      throw new Error(`Primary adapter ${index} registry mismatch or inactive`);
    }
  }

  const metadata0 = await quoteEngine.adapterMetadata(0);
  const metadata1 = await quoteEngine.adapterMetadata(1);
  const metadata2 = await quoteEngine.adapterMetadata(2);
  if (metadata0.protocol !== 1n || metadata1.protocol !== 2n || metadata2.protocol !== 3n) {
    throw new Error("Adapter protocols are not V2/V3/V4 in order");
  }

  if (!sameAddress(await vault.router(), c.executionRouter)) throw new Error("Vault router mismatch");
  if (!sameAddress(await quoteEngine.router(), c.executionRouter)) throw new Error("QuoteEngine router mismatch");
  if (!sameAddress(await router.quoteEngine(), c.quoteEngine)) throw new Error("ExecutionRouter quoteEngine mismatch");
  if (!sameAddress(await router.vault(), c.vault)) throw new Error("ExecutionRouter vault mismatch");
  if (gasless && !sameAddress(await gasless.AGGREGATOR(), c.executionRouter)) throw new Error("Gasless aggregator mismatch");
  if (!sameAddress(await v2Adapter.executor(), c.executionRouter)) throw new Error("V2 executor mismatch");
  if (!sameAddress(await v3Adapter.executor(), c.executionRouter)) throw new Error("V3 executor mismatch");
  if (!sameAddress(await v4Adapter.executor(), c.executionRouter)) throw new Error("V4 executor mismatch");

  const expectedV2Native = d.v2NativeAsset || d.nativeAsset || d.wusdc;
  const expectedV3Native = d.v3NativeAsset || d.nativeAsset || d.wusdc;
  if (
    !sameAddress(metadata0.router, d.v2Router)
    || !sameAddress(metadata0.factory, d.v2Factory)
    || !sameAddress(metadata0.wrappedNative, expectedV2Native)
  ) throw new Error("V2 metadata mismatch");
  if (
    !sameAddress(metadata1.router, d.v3Router)
    || !sameAddress(metadata1.factory, d.v3Factory)
    || !sameAddress(metadata1.quoter, d.v3Quoter)
    || !sameAddress(metadata1.wrappedNative, expectedV3Native)
  ) throw new Error("V3 metadata mismatch");
  if (!sameAddress(metadata2.wrappedNative, hre.ethers.ZeroAddress)) throw new Error("V4 metadata mismatch");
  if (expectedV2Native && !sameAddress(await v2Adapter.wusdc(), expectedV2Native)) {
    throw new Error("V2 native asset mismatch");
  }
  if (expectedV3Native && !sameAddress(await v3Adapter.wusdc(), expectedV3Native)) {
    throw new Error("V3 native asset mismatch");
  }

  if (!sameAddress(await v2Adapter.router(), d.v2Router) || !sameAddress(await v2Adapter.factory(), d.v2Factory)) {
    throw new Error("V2 immutable dependency mismatch");
  }
  if (
    !sameAddress(await v3Adapter.router(), d.v3Router)
    || !sameAddress(await v3Adapter.factory(), d.v3Factory)
    || !sameAddress(await v3Adapter.quoter(), d.v3Quoter)
  ) {
    throw new Error("V3 immutable dependency mismatch");
  }
  if (!sameAddress(await v4Adapter.poolManager(), d.poolManager)) throw new Error("V4 PoolManager mismatch");

  const [v2Mode, v2Asset] = await v2Adapter.nativeConfig();
  const [v3Mode, v3Asset] = await v3Adapter.nativeConfig();
  const [v4Mode, v4Asset] = await v4Adapter.nativeConfig();
  const expectedMode = d.nativeProfile === "arc-native" ? 2n : 1n;
  if (v2Mode !== expectedMode || !sameAddress(v2Asset, expectedV2Native)) throw new Error("V2 native mode mismatch");
  if (v3Mode !== expectedMode || !sameAddress(v3Asset, expectedV3Native)) throw new Error("V3 native mode mismatch");
  if (v4Mode !== 2n || !sameAddress(v4Asset, hre.ethers.ZeroAddress)) throw new Error("V4 native mode mismatch");
  if (d.nativeProfile === "arc-native") {
    if (Number(await v2Adapter.nativeScale()) !== d.nativeScale) throw new Error("V2 native scale mismatch");
    if (Number(await v3Adapter.nativeScale()) !== d.nativeScale) throw new Error("V3 native scale mismatch");
  }

  for (const [address, label] of [
    [d.v2Router, "V2 router"], [d.v2Factory, "V2 factory"],
    [d.v3Router, "V3 router"], [d.v3Factory, "V3 factory"], [d.v3Quoter, "V3 quoter"],
    [d.poolManager, "PoolManager"], [expectedV2Native, "V2 native asset"], [expectedV3Native, "V3 native asset"],
  ]) await requireCode(address, label);

  if (gasless) {
    if (!sameAddress(await gasless.V2_ROUTER(), d.v2Router)) throw new Error("Gasless V2 router mismatch");
    if (!sameAddress(await gasless.V3_ROUTER(), d.v3Router)) throw new Error("Gasless V3 router mismatch");
    if (!sameAddress(await gasless.WUSDC(), d.wusdc)) throw new Error("Gasless WUSDC mismatch");
    if (!sameAddress(await gasless.PERMIT2(), d.permit2)) throw new Error("Gasless Permit2 mismatch");
    if (!sameAddress(await gasless.V4_ROUTER(), d.v4Router)) throw new Error("Gasless V4 router mismatch");
    await requireCode(d.permit2, "Permit2");
    await requireCode(d.v4Router, "V4 router");
  }

  for (const source of deployment.extraSources || []) {
    await requireCode(source.adapter, `extra adapter ${source.adapterIndex}`);
    const info = await quoteEngine.adapters(source.adapterIndex);
    if (!sameAddress(info.adapter, source.adapter) || !info.active) throw new Error("Extra adapter registry mismatch");
    const metadata = await quoteEngine.adapterMetadata(source.adapterIndex);
    if (metadata.protocol !== BigInt(source.protocol) || metadata.sourceId !== source.sourceIdBytes32) {
      throw new Error("Extra adapter metadata mismatch");
    }
    const extra = await hre.ethers.getContractAt("AchV2Adapter", source.adapter);
    if (!sameAddress(await extra.executor(), c.executionRouter)) throw new Error("Extra adapter executor mismatch");
  }

  const feeTierCount = await v3Adapter.feeTierCount();
  if (feeTierCount === 0n) throw new Error("V3 fee tiers not configured");

  console.log("Smoke check passed");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
