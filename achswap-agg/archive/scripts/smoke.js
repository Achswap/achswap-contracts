const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 3;
const CONTRACTS_RELEASE = "2026-07-production-aggregator-v3";

function sameAddress(a, b) {
  return String(a).toLowerCase() === String(b).toLowerCase();
}

function readDeployment() {
  const deploymentPath = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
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
    throw new Error("Deployment file is not the production aggregator v3 release");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId mismatch");

  const expectedContractAddresses = Object.values(c).filter(Boolean).map((address) => String(address).toLowerCase());
  if (!Array.isArray(deployment.deploymentProofs) || deployment.deploymentProofs.length < expectedContractAddresses.length) {
    throw new Error("Deployment file is missing per-contract creation proofs");
  }
  for (const address of expectedContractAddresses) {
    const proof = deployment.deploymentProofs.find((entry) => sameAddress(entry.address, address));
    if (!proof) throw new Error(`Missing deployment proof for ${address}`);
    const code = await hre.ethers.provider.getCode(address);
    if (hre.ethers.keccak256(code) !== proof.runtimeCodeHash) throw new Error(`Runtime code hash mismatch for ${address}`);
    const receipt = await hre.ethers.provider.getTransactionReceipt(proof.transactionHash);
    if (!receipt || !sameAddress(receipt.contractAddress, address) || receipt.blockNumber !== proof.blockNumber) {
      throw new Error(`Creation transaction proof mismatch for ${address}`);
    }
  }

  await requireCode(c.feeController, "AchFeeController");
  await requireCode(c.vault, "AchVault");
  await requireCode(c.v2Adapter, "AchV2Adapter");
  await requireCode(c.v3Adapter, "AchV3Adapter");
  await requireCode(c.v4Adapter, "AchV4Adapter");
  await requireCode(c.quoteEngine, "AchQuoteEngine");
  await requireCode(c.executionRouter, "AchExecutionRouter");
  if (c.gasless) await requireCode(c.gasless, "AchSwapGasless");

  const feeController = await hre.ethers.getContractAt("AchFeeController", c.feeController);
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
  const expectedAdapterCount = 3n + BigInt((deployment.extraSources || []).length + (deployment.retiredSources || []).length);
  if (adapterCount !== expectedAdapterCount) {
    throw new Error(`Expected ${expectedAdapterCount} adapters, got ${adapterCount}`);
  }

  const v3Index = deployment.v3QuoteGasUpgrade?.index ?? 1;
  for (const [index, expectedAddress] of [[0,c.v2Adapter],[v3Index,c.v3Adapter],[2,c.v4Adapter]]) {
    const info = await quoteEngine.adapters(index);
    if (!sameAddress(info.adapter, expectedAddress) || !info.active) {
      throw new Error(`Primary adapter ${index} registry mismatch or inactive`);
    }
  }

  const metadata0 = await quoteEngine.adapterMetadata(0);
  for (const retired of deployment.retiredSources || []) {
    const info = await quoteEngine.adapters(retired.index);
    if (info.active || !sameAddress(info.adapter, retired.adapter)) throw new Error('Retired adapter registry mismatch');
  }
  const metadata1 = await quoteEngine.adapterMetadata(v3Index);
  const metadata2 = await quoteEngine.adapterMetadata(2);
  if (metadata0.protocol !== 1n || metadata1.protocol !== 2n || metadata2.protocol !== 3n) {
    throw new Error("Adapter protocols are not V2/V3/V4 in order");
  }
  if (
    metadata0.liquidityDomain !== deployment.liquidityDomains.v2
    || metadata1.liquidityDomain !== deployment.liquidityDomains.v3
    || metadata2.liquidityDomain !== deployment.liquidityDomains.v4
  ) throw new Error("Primary liquidity-domain metadata mismatch");

  if (!sameAddress(await vault.router(), c.executionRouter)) throw new Error("Vault router mismatch");
  if (!sameAddress(await quoteEngine.router(), c.executionRouter)) throw new Error("QuoteEngine router mismatch");
  if (!sameAddress(await router.quoteEngine(), c.quoteEngine)) throw new Error("ExecutionRouter quoteEngine mismatch");
  if (!sameAddress(await router.vault(), c.vault)) throw new Error("ExecutionRouter vault mismatch");
  if (!sameAddress(await quoteEngine.feeController(), c.feeController)) throw new Error("QuoteEngine feeController mismatch");
  if (!sameAddress(await router.feeController(), c.feeController)) throw new Error("ExecutionRouter feeController mismatch");
  // Read the bounds off the contract rather than repeating them here. These checks
  // were written against a 5/15 bps policy and kept asserting it after the policy
  // moved to 30 bps, which made them assertions about a number that no longer
  // existed instead of about the deployment being sane.
  const currentFeeBps = await feeController.feeBps();
  const maxFeeBps = await feeController.MAX_FEE_BPS();
  const minFeeBps = await feeController.MIN_FEE_BPS();
  const initialFeeBps = await feeController.INITIAL_FEE_BPS();
  if (currentFeeBps > maxFeeBps || currentFeeBps < minFeeBps) {
    throw new Error(`Protocol fee ${currentFeeBps} is outside the ${minFeeBps}-${maxFeeBps} bps bounds`);
  }
  if (/^(1|true|yes)$/i.test(process.env.REQUIRE_INITIAL_FEE || "") && currentFeeBps !== initialFeeBps) {
    throw new Error(`Protocol fee is no longer the initial ${initialFeeBps} bps`);
  }
  if (await feeController.FEE_INCREASE_DELAY() !== 172800n) throw new Error("Fee increase delay is not two days");
  if (!sameAddress(await feeController.feeRecipient(), deployment.fee.feeRecipient)) {
    throw new Error("Fee recipient mismatch");
  }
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
  if (Number(await v2Adapter.routerModel()) !== (d.v2RouterModel === "standard" ? 2 : 1)) {
    throw new Error("V2 adapter router model mismatch");
  }
  if (Number(await v3Adapter.routerModel()) !== (d.v3RouterModel === "router02" ? 2 : 1)) {
    throw new Error("V3 adapter router model mismatch");
  }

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
    if (!sameAddress(await gasless.FEE_CONTROLLER(), c.feeController)) throw new Error("Gasless fee controller mismatch");
    if (!sameAddress(await gasless.VAULT(), c.vault)) throw new Error("Gasless vault mismatch");
    if (!sameAddress(await vault.gaslessCollector(), c.gasless)) throw new Error("Vault gasless collector mismatch");
    if (Number(await gasless.V2_ROUTER_MODEL()) !== (d.v2RouterModel === "standard" ? 1 : 0)) {
      throw new Error("Gasless V2 router model mismatch");
    }
    if (Number(await gasless.V3_ROUTER_MODEL()) !== (d.v3RouterModel === "router02" ? 1 : 0)) {
      throw new Error("Gasless V3 router model mismatch");
    }
    await requireCode(d.permit2, "Permit2");
    await requireCode(d.v4Router, "V4 router");
  }

  for (const source of deployment.extraSources || []) {
    await requireCode(source.adapter, `extra adapter ${source.adapterIndex}`);
    if (!source.deploymentProof || !sameAddress(source.deploymentProof.address, source.adapter)) {
      throw new Error(`Extra adapter ${source.adapterIndex} is missing its deployment proof`);
    }
    const extraCode = await hre.ethers.provider.getCode(source.adapter);
    if (hre.ethers.keccak256(extraCode) !== source.deploymentProof.runtimeCodeHash) {
      throw new Error(`Extra adapter ${source.adapterIndex} code hash mismatch`);
    }
    const info = await quoteEngine.adapters(source.adapterIndex);
    if (!sameAddress(info.adapter, source.adapter) || !info.active) throw new Error("Extra adapter registry mismatch");
    const metadata = await quoteEngine.adapterMetadata(source.adapterIndex);
    if (metadata.protocol !== BigInt(source.protocol) || metadata.sourceId !== source.sourceIdBytes32) {
      throw new Error("Extra adapter metadata mismatch");
    }
    if (metadata.liquidityDomain !== source.liquidityDomain) throw new Error("Extra adapter domain mismatch");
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
