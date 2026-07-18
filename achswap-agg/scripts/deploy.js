const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 2;
const CONTRACTS_RELEASE = "2026-07-native-tax-v2";

const DEFAULTS = {
  V2_ROUTER: "0xB92428D440c335546b69138F7fAF689F5ba8D436",
  V2_FACTORY: "0x7cC023C7184810B84657D55c1943eBfF8603B72B",
  V3_ROUTER: "0x8ceD4213F72dEB449a9e2D9855bDF4b9e2e913B6",
  V3_FACTORY: "0x65fa500712D451b521bA114a4D3962565969F06a",
  V3_QUOTER: "0xcC3d26f4811B6861cD8fD2BC547629D6701c6F5F",
  WUSDC: "0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA",
  ARC_USDC: "0x3600000000000000000000000000000000000000",
  POOL_MANAGER: "0x016E91490d58dbea85ff91f4b941A9f39057bebb",
  V4_ROUTER: "0x5813890f6aFc1f2dAc3C753442E3F2D49e9cE4d2",
  PERMIT2: "0x000000000022D473030F116dDEE9F6B43aC78BA3",
};

function addressEnv(name) {
  const value = process.env[name] || DEFAULTS[name];
  if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return hre.ethers.getAddress(value);
}

function addressEnvOr(name, fallback) {
  const value = process.env[name] || fallback;
  if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return hre.ethers.getAddress(value);
}

function addressListEnv(name) {
  return (process.env[name] || "")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean)
    .map((value) => {
      if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) {
        throw new Error(`${name} contains an invalid address: ${value}`);
      }
      return hre.ethers.getAddress(value);
    });
}

function uintListEnv(name) {
  return (process.env[name] || "")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean)
    .map((value) => {
      const parsed = Number(value);
      if (!Number.isSafeInteger(parsed) || parsed <= 0) throw new Error(`${name} contains an invalid number: ${value}`);
      return parsed;
    });
}

function sourceId(label) {
  return hre.ethers.encodeBytes32String(label.slice(0, 31));
}

function boolEnv(name, fallback) {
  const raw = process.env[name];
  if (raw === undefined) return fallback;
  if (/^(1|true|yes)$/i.test(raw)) return true;
  if (/^(0|false|no)$/i.test(raw)) return false;
  throw new Error(`${name} must be true or false`);
}

function v4PoolsEnv() {
  const raw = process.env.V4_POOLS_JSON || "[]";
  const parsed = JSON.parse(raw);
  if (!Array.isArray(parsed)) throw new Error("V4_POOLS_JSON must be a JSON array");
  return parsed.map((pool, index) => {
    const hooks = pool.hooks || hre.ethers.ZeroAddress;
    if (!hre.ethers.isAddress(pool.currency0) || !hre.ethers.isAddress(pool.currency1) || !hre.ethers.isAddress(hooks)) {
      throw new Error(`V4_POOLS_JSON[${index}] contains an invalid address`);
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

async function deploy(name, args = []) {
  const factory = await hre.ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  const deployedAddress = await contract.getAddress();
  console.log(`${name}: ${deployedAddress}`);
  return contract;
}

async function waitTx(txPromise, label) {
  const tx = await txPromise;
  const receipt = await tx.wait();
  console.log(`${label}: ${receipt.hash}`);
  return receipt;
}

async function validateDependencyCode(config) {
  if (hre.network.name === "hardhat") return;
  const dependencies = [
    [config.v2Router, "V2_ROUTER"],
    [config.v2Factory, "V2_FACTORY"],
    [config.v3Router, "V3_ROUTER"],
    [config.v3Factory, "V3_FACTORY"],
    [config.v3Quoter, "V3_QUOTER"],
    [config.v2NativeAsset, "V2_NATIVE_ASSET"],
    [config.v3NativeAsset, "V3_NATIVE_ASSET"],
    [config.poolManager, "POOL_MANAGER"],
  ];
  if (config.deployGasless) {
    dependencies.push(
      [config.wusdc, "WUSDC"],
      [config.v4Router, "V4_ROUTER"],
      [config.permit2, "PERMIT2"],
    );
  }
  for (const [address, label] of dependencies) {
    if (await hre.ethers.provider.getCode(address) === "0x") {
      throw new Error(`${label} has no contract code at ${address}`);
    }
  }
}

async function main() {
  const [deployer] = await hre.ethers.getSigners();
  if (!deployer) throw new Error("No deployer account. Set PRIVATE_KEY in ../v4/.env or achswap-agg/.env.");

  const nativeProfile = String(process.env.NATIVE_PROFILE || "wrapped").toLowerCase();
  if (nativeProfile !== "wrapped" && nativeProfile !== "arc-native") {
    throw new Error("NATIVE_PROFILE must be wrapped or arc-native");
  }
  const deployGasless = boolEnv("DEPLOY_GASLESS", nativeProfile === "wrapped");
  const wusdc = nativeProfile === "wrapped" || deployGasless ? addressEnv("WUSDC") : hre.ethers.ZeroAddress;
  const canonicalNative = nativeProfile === "arc-native" ? addressEnv("ARC_USDC") : hre.ethers.ZeroAddress;
  const v2NativeAsset = nativeProfile === "wrapped"
    ? addressEnvOr("V2_NATIVE_ASSET", wusdc)
    : canonicalNative;
  const v3NativeAsset = nativeProfile === "wrapped"
    ? addressEnvOr("V3_NATIVE_ASSET", wusdc)
    : canonicalNative;
  if (
    deployGasless
    && nativeProfile === "wrapped"
    && (v2NativeAsset !== wusdc || v3NativeAsset !== wusdc)
  ) {
    throw new Error(
      "AchSwapGasless direct V2/V3 paths use one WUSDC; set DEPLOY_GASLESS=false when V2_NATIVE_ASSET or V3_NATIVE_ASSET differs",
    );
  }

  const config = {
    nativeProfile,
    v2Router: addressEnv("V2_ROUTER"),
    v2Factory: addressEnv("V2_FACTORY"),
    v3Router: addressEnv("V3_ROUTER"),
    v3Factory: addressEnv("V3_FACTORY"),
    v3Quoter: addressEnv("V3_QUOTER"),
    wusdc,
    nativeAsset: nativeProfile === "wrapped" ? wusdc : canonicalNative,
    v2NativeAsset,
    v3NativeAsset,
    nativeScale: Number(process.env.NATIVE_SCALE || "1000000000000"),
    deployGasless,
    poolManager: addressEnv("POOL_MANAGER"),
    v4Router: addressEnv("V4_ROUTER"),
    permit2: addressEnv("PERMIT2"),
    intermediates: addressListEnv("INTERMEDIATE_TOKENS"),
    v2MaxHops: Number(process.env.V2_MAX_HOPS || "0"),
    v3FeeTiers: uintListEnv("V3_FEE_TIERS"),
    v3FeeSplitBps: uintListEnv("V3_FEE_SPLIT_BPS"),
    quoteSplits2: uintListEnv("QUOTE_SPLITS2_BPS"),
    quoteSplits3A: uintListEnv("QUOTE_SPLITS3_A_BPS"),
    quoteSplits3B: uintListEnv("QUOTE_SPLITS3_B_BPS"),
    v4Pools: v4PoolsEnv(),
  };
  if (!Number.isSafeInteger(config.nativeScale) || config.nativeScale <= 0) {
    throw new Error("NATIVE_SCALE must be a positive safe integer");
  }

  console.log(`Network: ${hre.network.name}`);
  console.log(`Deployer: ${deployer.address}`);
  console.log(`Native profile: ${config.nativeProfile}`);
  await validateDependencyCode(config);

  const vault = await deploy("AchVault");
  const v2Adapter = config.nativeProfile === "wrapped"
    ? await deploy("AchV2Adapter", [config.v2Router, config.v2Factory, config.v2NativeAsset])
    : await deploy("AchV2NativeTokenAdapter", [
      config.v2Router, config.v2Factory, config.v2NativeAsset, config.nativeScale,
    ]);
  const v3Adapter = config.nativeProfile === "wrapped"
    ? await deploy("AchV3Adapter", [config.v3Router, config.v3Factory, config.v3Quoter, config.v3NativeAsset])
    : await deploy("AchV3NativeTokenAdapter", [
      config.v3Router, config.v3Factory, config.v3Quoter, config.v3NativeAsset, config.nativeScale,
    ]);
  const v4Adapter = await deploy("AchV4Adapter", [config.poolManager]);
  const quoteEngine = await deploy("AchQuoteEngine");

  await waitTx(
    quoteEngine.addAdapterWithMetadata(
      await v2Adapter.getAddress(),
      1,
      sourceId(process.env.V2_SOURCE_ID || "ACHSWAP_V2"),
      config.v2Router,
      config.v2Factory,
      hre.ethers.ZeroAddress,
      config.v2NativeAsset,
    ),
    "QuoteEngine.addAdapter(V2)",
  );
  await waitTx(
    quoteEngine.addAdapterWithMetadata(
      await v3Adapter.getAddress(),
      2,
      sourceId(process.env.V3_SOURCE_ID || "ACHSWAP_V3"),
      config.v3Router,
      config.v3Factory,
      config.v3Quoter,
      config.v3NativeAsset,
    ),
    "QuoteEngine.addAdapter(V3)",
  );
  await waitTx(
    quoteEngine.addAdapterWithMetadata(
      await v4Adapter.getAddress(),
      3,
      sourceId(process.env.V4_SOURCE_ID || "ACHSWAP_V4"),
      hre.ethers.ZeroAddress,
      hre.ethers.ZeroAddress,
      hre.ethers.ZeroAddress,
      hre.ethers.ZeroAddress,
    ),
    "QuoteEngine.addAdapter(V4)",
  );

  const executionRouter = await deploy("AchExecutionRouter", [
    await quoteEngine.getAddress(),
    await vault.getAddress(),
  ]);

  await waitTx(vault.setRouter(await executionRouter.getAddress()), "Vault.setRouter");
  await waitTx(quoteEngine.setRouter(await executionRouter.getAddress()), "QuoteEngine.setRouter");
  await waitTx(v2Adapter.setExecutor(await executionRouter.getAddress()), "V2.setExecutor");
  await waitTx(v3Adapter.setExecutor(await executionRouter.getAddress()), "V3.setExecutor");
  await waitTx(v4Adapter.setExecutor(await executionRouter.getAddress()), "V4.setExecutor");

  const gasless = config.deployGasless
    ? await deploy("AchSwapGasless", [
      config.v2Router,
      config.v3Router,
      config.wusdc,
      config.permit2,
      await executionRouter.getAddress(),
      config.v4Router,
    ])
    : null;

  for (const token of config.intermediates) {
    await waitTx(v2Adapter.addIntermediate(token), `V2.addIntermediate(${token})`);
    await waitTx(v3Adapter.addIntermediate(token), `V3.addIntermediate(${token})`);
  }

  if (config.v2MaxHops > 0) {
    await waitTx(v2Adapter.setMaxHops(config.v2MaxHops), "V2.setMaxHops");
  }

  if (config.v3FeeTiers.length > 0) {
    await waitTx(v3Adapter.setFeeTiers(config.v3FeeTiers), "V3.setFeeTiers");
  }

  if (config.v3FeeSplitBps.length > 0) {
    await waitTx(v3Adapter.setFeeSplitBps(config.v3FeeSplitBps), "V3.setFeeSplitBps");
  }

  if (config.quoteSplits2.length > 0 || config.quoteSplits3A.length > 0 || config.quoteSplits3B.length > 0) {
    await waitTx(
      quoteEngine.setSplitRatios(config.quoteSplits2, config.quoteSplits3A, config.quoteSplits3B),
      "QuoteEngine.setSplitRatios",
    );
  }

  for (const pool of config.v4Pools) {
    await waitTx(v4Adapter.registerPool(pool), `V4.registerPool(${pool.currency0}/${pool.currency1})`);
  }

  const deployment = {
    schemaVersion: DEPLOYMENT_SCHEMA_VERSION,
    contractsRelease: CONTRACTS_RELEASE,
    network: hre.network.name,
    chainId: Number((await hre.ethers.provider.getNetwork()).chainId),
    deployer: deployer.address,
    contracts: {
      vault: await vault.getAddress(),
      v2Adapter: await v2Adapter.getAddress(),
      v3Adapter: await v3Adapter.getAddress(),
      v4Adapter: await v4Adapter.getAddress(),
      quoteEngine: await quoteEngine.getAddress(),
      executionRouter: await executionRouter.getAddress(),
      gasless: gasless ? await gasless.getAddress() : null,
    },
    dependencies: config,
    timestamp: new Date().toISOString(),
  };

  console.log("\nDeployment complete");
  console.log(JSON.stringify(deployment.contracts, null, 2));
  if (hre.network.name === "hardhat") {
    console.log("Skipped saving deployment for in-memory Hardhat network");
  } else {
    const deploymentsDir = path.join(__dirname, "..", "deployments");
    fs.mkdirSync(deploymentsDir, { recursive: true });
    const outputPath = path.join(deploymentsDir, `${hre.network.name}.json`);
    fs.writeFileSync(outputPath, `${JSON.stringify(deployment, null, 2)}\n`);
    console.log(`Saved: ${outputPath}`);
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
