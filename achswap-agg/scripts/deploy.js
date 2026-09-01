const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 3;
const CONTRACTS_RELEASE = "2026-07-production-aggregator-v3";
const deploymentProofs = [];
const configurationTransactions = [];

const DEFAULTS = {
  V2_ROUTER: "0xB92428D440c335546b69138F7fAF689F5ba8D436",
  V2_FACTORY: "0x7cC023C7184810B84657D55c1943eBfF8603B72B",
  V3_ROUTER: "0x8ceD4213F72dEB449a9e2D9855bDF4b9e2e913B6",
  V3_FACTORY: "0x65fa500712D451b521bA114a4D3962565969F06a",
  V3_QUOTER: "0xcC3d26f4811B6861cD8fD2BC547629D6701c6F5F",
  WUSDC: "0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA",
  ARC_USDC: "0x3600000000000000000000000000000000000000",
  POOL_MANAGER: "0xa45Cfe5eAc143De3Df3f028AA3799C2f24420619",
  V4_ROUTER: "0x80E9cB575Ceb00081af61cCe40f09B8063f187f9",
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

function enumEnv(name, allowed, fallback) {
  const value = String(process.env[name] || fallback).trim().toLowerCase();
  if (!allowed.includes(value)) throw new Error(`${name} must be one of: ${allowed.join(", ")}`);
  return value;
}

function liquidityDomain(chainId, protocol, anchor) {
  return hre.ethers.solidityPackedKeccak256(
    ["string", "uint256", "uint8", "address"],
    ["ACHSWAP_LIQUIDITY_DOMAIN_V1", chainId, protocol, anchor],
  );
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
  const deploymentTx = contract.deploymentTransaction();
  const receipt = await deploymentTx.wait();
  const runtimeCode = await hre.ethers.provider.getCode(deployedAddress);
  deploymentProofs.push({
    contractName: name,
    address: deployedAddress,
    transactionHash: receipt.hash,
    blockNumber: receipt.blockNumber,
    gasUsed: receipt.gasUsed.toString(),
    creationBytecodeHash: hre.ethers.keccak256(factory.bytecode),
    runtimeCodeHash: hre.ethers.keccak256(runtimeCode),
    runtimeCodeBytes: (runtimeCode.length - 2) / 2,
  });
  console.log(`${name}: ${deployedAddress}`);
  return contract;
}

async function waitTx(txPromise, label) {
  const tx = await txPromise;
  const receipt = await tx.wait();
  configurationTransactions.push({
    label,
    transactionHash: receipt.hash,
    blockNumber: receipt.blockNumber,
    gasUsed: receipt.gasUsed.toString(),
  });
  console.log(`${label}: ${receipt.hash}`);
  return receipt;
}

/// Arc's gas currency is USDC with 18-decimal EVM units, so total spend is
/// directly readable as USDC. Printed on every run because the Arc Mainnet
/// deployment budget is small.
function gasSummary(gasPriceWei) {
  const deployGas = deploymentProofs.reduce((sum, p) => sum + BigInt(p.gasUsed), 0n);
  const configGas = configurationTransactions.reduce((sum, t) => sum + BigInt(t.gasUsed || 0), 0n);
  const totalGas = deployGas + configGas;
  return {
    deploymentGas: deployGas.toString(),
    configurationGas: configGas.toString(),
    totalGas: totalGas.toString(),
    gasPriceWei: gasPriceWei ? gasPriceWei.toString() : null,
    totalCostNative: gasPriceWei ? hre.ethers.formatEther(totalGas * gasPriceWei) : null,
  };
}

function sourceRevision() {
  const cwd = path.join(__dirname, "..", "..");
  try {
    const commit = execFileSync("git", ["rev-parse", "HEAD"], { cwd, encoding: "utf8" }).trim();
    const dirty = execFileSync("git", ["status", "--porcelain", "--untracked-files=normal"], {
      cwd,
      encoding: "utf8",
    }).trim().length > 0;
    return { commit, dirty };
  } catch {
    return { commit: null, dirty: null };
  }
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
  if (config.nativeProfile === "arc-native") {
    const canonical = new hre.ethers.Contract(config.nativeAsset, [
      "function decimals() view returns (uint8)",
    ], hre.ethers.provider);
    const decimals = Number(await canonical.decimals());
    if (decimals !== 6) throw new Error(`ARC_USDC must expose 6 decimals, got ${decimals}`);
    if (config.nativeScale !== 1000000000000) {
      throw new Error("Arc canonical native conversion requires NATIVE_SCALE=1000000000000");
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
  const v2RouterModel = enumEnv("V2_ROUTER_MODEL", ["fee-on-transfer", "standard"], "fee-on-transfer");
  const v3RouterModel = enumEnv("V3_ROUTER_MODEL", ["legacy", "router02"], "legacy");
  const deployGasless = boolEnv("DEPLOY_GASLESS", nativeProfile === "wrapped");
  if (deployGasless && nativeProfile !== "wrapped") {
    throw new Error("Deploy gasless with the wrapped profile; Arc-canonical sources remain available through aggregator-kind routes");
  }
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
    v2RouterModel,
    v3RouterModel,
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
    // parts,candidates,extraSegmentBps,probeBps — see QuoteEngine.setSearchParams.
    // Left empty, the engine keeps the defaults it ships with.
    quoteSearchParams: uintListEnv("QUOTE_SEARCH_PARAMS"),
    v4Pools: v4PoolsEnv(),
  };
  if (!Number.isSafeInteger(config.nativeScale) || config.nativeScale <= 0) {
    throw new Error("NATIVE_SCALE must be a positive safe integer");
  }

  console.log(`Network: ${hre.network.name}`);
  console.log(`Deployer: ${deployer.address}`);
  console.log(`Native profile: ${config.nativeProfile}`);
  console.log(`V2 router model: ${config.v2RouterModel}`);
  console.log(`V3 router model: ${config.v3RouterModel}`);
  await validateDependencyCode(config);

  const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
  let outputPath = null;
  if (hre.network.name !== "hardhat") {
    const deploymentsDir = path.join(__dirname, "..", "deployments");
    outputPath = process.env.DEPLOYMENT_FILE
      || path.join(deploymentsDir, `${hre.network.name}-aggregator-v3.json`);
    if (fs.existsSync(outputPath) && !boolEnv("OVERWRITE_DEPLOYMENT", false)) {
      throw new Error(`Refusing to overwrite existing deployment: ${outputPath}. Set OVERWRITE_DEPLOYMENT=true only after archiving it.`);
    }
  }
  const feeRecipient = addressEnvOr("FEE_RECIPIENT", deployer.address);
  const admin = addressEnvOr("ADMIN", deployer.address);
  const feeController = await deploy("AchFeeController", [feeRecipient]);
  const vault = await deploy("AchVault");
  const v2Contract = config.v2RouterModel === "standard"
    ? (config.nativeProfile === "wrapped" ? "AchV2StandardAdapter" : "AchV2StandardNativeTokenAdapter")
    : (config.nativeProfile === "wrapped" ? "AchV2Adapter" : "AchV2NativeTokenAdapter");
  const v3Contract = config.v3RouterModel === "router02"
    ? (config.nativeProfile === "wrapped" ? "AchV3Router02Adapter" : "AchV3Router02NativeTokenAdapter")
    : (config.nativeProfile === "wrapped" ? "AchV3Adapter" : "AchV3NativeTokenAdapter");
  const v2Args = config.nativeProfile === "wrapped"
    ? [config.v2Router, config.v2Factory, config.v2NativeAsset]
    : [config.v2Router, config.v2Factory, config.v2NativeAsset, config.nativeScale];
  const v3Args = config.nativeProfile === "wrapped"
    ? [config.v3Router, config.v3Factory, config.v3Quoter, config.v3NativeAsset]
    : [config.v3Router, config.v3Factory, config.v3Quoter, config.v3NativeAsset, config.nativeScale];
  const v2Adapter = await deploy(v2Contract, v2Args);
  const v3Adapter = await deploy(v3Contract, v3Args);
  const v4Adapter = await deploy("AchV4Adapter", [config.poolManager]);
  const quoteEngine = await deploy("AchQuoteEngine", [await feeController.getAddress()]);

  const domains = {
    v2: liquidityDomain(chainId, 1, config.v2Factory),
    v3: liquidityDomain(chainId, 2, config.v3Factory),
    v4: liquidityDomain(chainId, 3, config.poolManager),
  };

  await waitTx(
    quoteEngine.addAdapterWithMetadata(
      await v2Adapter.getAddress(),
      1,
      sourceId(process.env.V2_SOURCE_ID || "ACHSWAP_V2"),
      domains.v2,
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
      domains.v3,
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
      domains.v4,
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
    await feeController.getAddress(),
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
      config.v2RouterModel === "standard" ? 1 : 0,
      config.v3RouterModel === "router02" ? 1 : 0,
    ])
    : null;

  if (gasless) {
    await waitTx(vault.setGaslessCollector(await gasless.getAddress()), "Vault.setGaslessCollector");
  }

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

  if (config.quoteSearchParams.length === 4) {
    await waitTx(
      quoteEngine.setSearchParams(...config.quoteSearchParams),
      "QuoteEngine.setSearchParams",
    );
  }

  for (const pool of config.v4Pools) {
    await waitTx(v4Adapter.registerPool(pool), `V4.registerPool(${pool.currency0}/${pool.currency1})`);
  }

  if (admin !== deployer.address) {
    await waitTx(feeController.transferOwnership(admin), "FeeController.transferOwnership");
    await waitTx(vault.transferOwnership(admin), "Vault.transferOwnership");
    await waitTx(quoteEngine.transferOwnership(admin), "QuoteEngine.transferOwnership");
    await waitTx(executionRouter.transferOwnership(admin), "ExecutionRouter.transferOwnership");
    await waitTx(v2Adapter.transferOwnership(admin), "V2.transferOwnership");
    await waitTx(v3Adapter.transferOwnership(admin), "V3.transferOwnership");
    await waitTx(v4Adapter.transferOwnership(admin), "V4.transferOwnership");
    if (gasless) await waitTx(gasless.transferOwnership(admin), "Gasless.transferOwnership");
  }

  const deployment = {
    schemaVersion: DEPLOYMENT_SCHEMA_VERSION,
    contractsRelease: CONTRACTS_RELEASE,
    network: hre.network.name,
    chainId,
    deployer: deployer.address,
    admin,
    adminHandoffPendingAcceptance: admin !== deployer.address,
    contracts: {
      feeController: await feeController.getAddress(),
      vault: await vault.getAddress(),
      v2Adapter: await v2Adapter.getAddress(),
      v3Adapter: await v3Adapter.getAddress(),
      v4Adapter: await v4Adapter.getAddress(),
      quoteEngine: await quoteEngine.getAddress(),
      executionRouter: await executionRouter.getAddress(),
      gasless: gasless ? await gasless.getAddress() : null,
    },
    fee: {
      initialFeeBps: Number(await feeController.feeBps()),
      maximumFeeBps: Number(await feeController.MAX_FEE_BPS()),
      increaseDelaySeconds: Number(await feeController.FEE_INCREASE_DELAY()),
      feeRecipient,
    },
    liquidityDomains: domains,
    adapterContracts: { v2: v2Contract, v3: v3Contract, v4: "AchV4Adapter" },
    dependencies: config,
    build: {
      sourceRevision: sourceRevision(),
      solcVersion: hre.config.solidity.compilers[0].version,
      compilerSettings: hre.config.solidity.compilers[0].settings,
    },
    deploymentProofs,
    configurationTransactions,
    timestamp: new Date().toISOString(),
  };

  const gasPriceWei = hre.network.config.gasPrice && hre.network.config.gasPrice !== "auto"
    ? BigInt(hre.network.config.gasPrice)
    : (await hre.ethers.provider.getFeeData()).gasPrice;
  deployment.gas = gasSummary(gasPriceWei);

  console.log("\nDeployment complete");
  console.log(JSON.stringify(deployment.contracts, null, 2));
  console.log(`\nGas: ${deployment.gas.totalGas} total `
    + `(${deployment.gas.deploymentGas} deploy + ${deployment.gas.configurationGas} config)`
    + `${deployment.gas.totalCostNative ? ` = ${deployment.gas.totalCostNative} USDC` : ""}`);
  if (hre.network.name === "hardhat") {
    console.log("Skipped saving deployment for in-memory Hardhat network");
  } else {
    const deploymentsDir = path.dirname(outputPath);
    fs.mkdirSync(deploymentsDir, { recursive: true });
    fs.writeFileSync(outputPath, `${JSON.stringify(deployment, null, 2)}\n`);
    console.log(`Saved: ${outputPath}`);
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
