const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const RWA_SCHEMA_VERSION = 1;
const RWA_RELEASE = "2026-07-rwa-hardened-v1";

const DEFAULTS = {
  V2_ROUTER: "0xB92428D440c335546b69138F7fAF689F5ba8D436",
  V2_FACTORY: "0x7cC023C7184810B84657D55c1943eBfF8603B72B",
  V3_ROUTER: "0x8ceD4213F72dEB449a9e2D9855bDF4b9e2e913B6",
  V3_FACTORY: "0x65fa500712D451b521bA114a4D3962565969F06a",
  V3_QUOTER: "0xcC3d26f4811B6861cD8fD2BC547629D6701c6F5F",
  WUSDC: "0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA",
};

// Keep these IDs and ordering synchronized with rwa-oracle/PAIR_IDS.
const PAIRS = [
  ["Apple Inc.", "AAPL", 0, "https://query1.finance.yahoo.com/v8/finance/chart/AAPL", "Apple Inc. stock price in USD", 120, 2500],
  ["Alphabet Inc.", "GOOGL", 0, "https://query1.finance.yahoo.com/v8/finance/chart/GOOGL", "Alphabet Inc. stock price in USD", 120, 2500],
  ["Crude Oil WTI", "WTI", 1, "https://query1.finance.yahoo.com/v8/finance/chart/CL=F", "Crude oil WTI futures price in USD", 180, 3500],
  ["Gold", "GOLD", 1, "https://query1.finance.yahoo.com/v8/finance/chart/GC=F", "Gold futures price in USD", 180, 3500],
  ["Silver", "SILVER", 1, "https://query1.finance.yahoo.com/v8/finance/chart/SI=F", "Silver futures price in USD", 180, 3500],
  ["Microsoft Corp.", "MSFT", 0, "https://query1.finance.yahoo.com/v8/finance/chart/MSFT", "Microsoft Corporation stock price in USD", 120, 2500],
  ["Tesla Inc.", "TSLA", 0, "https://query1.finance.yahoo.com/v8/finance/chart/TSLA", "Tesla Inc. stock price in USD", 120, 5000],
  ["Natural Gas", "NATGAS", 1, "https://query1.finance.yahoo.com/v8/finance/chart/NG=F", "Natural gas futures price in USD", 180, 5000],
  ["NVIDIA Corp.", "NVDA", 0, "https://query1.finance.yahoo.com/v8/finance/chart/NVDA", "NVIDIA Corporation stock price in USD", 120, 5000],
  ["GBP/USD", "GBPUSD", 2, "https://query1.finance.yahoo.com/v8/finance/chart/GBPUSD=X", "British Pound to US Dollar exchange rate", 60, 500],
];

function addressEnv(name) {
  const value = process.env[name] || DEFAULTS[name];
  if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return hre.ethers.getAddress(value);
}

function addressListEnv(name) {
  const values = (process.env[name] || "").split(",").map((value) => value.trim()).filter(Boolean);
  if (values.length === 0) throw new Error(`${name} must contain at least one oracle submitter`);
  const unique = new Set();
  for (const value of values) {
    if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) {
      throw new Error(`${name} contains an invalid address: ${value}`);
    }
    unique.add(hre.ethers.getAddress(value));
  }
  return [...unique];
}

async function requireCode(address, label) {
  if (await hre.ethers.provider.getCode(address) === "0x") {
    throw new Error(`${label} has no contract code at ${address}`);
  }
}

async function deploy(name, args = []) {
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

async function main() {
  if (hre.network.name !== "hardhat" && process.env.DEPLOY_RWA_CONFIRM !== "DEPLOY_RWA_TESTNET") {
    throw new Error("Set DEPLOY_RWA_CONFIRM=DEPLOY_RWA_TESTNET for an intentional live deployment");
  }

  const [deployer] = await hre.ethers.getSigners();
  if (!deployer) throw new Error("No deployer account configured");
  const network = await hre.ethers.provider.getNetwork();
  if (hre.network.name !== "hardhat" && network.chainId !== 5042002n) {
    throw new Error(`Refusing RWA deployment on unexpected chain ${network.chainId}`);
  }

  const dependencies = {
    v2Factory: addressEnv("V2_FACTORY"),
    v2Router: addressEnv("V2_ROUTER"),
    v3Factory: addressEnv("V3_FACTORY"),
    v3Quoter: addressEnv("V3_QUOTER"),
    v3Router: addressEnv("V3_ROUTER"),
    wusdc: addressEnv("WUSDC"),
  };
  const submitters = addressListEnv("RWA_SUBMITTERS");
  const minUpdateInterval = Number(process.env.RWA_MIN_UPDATE_INTERVAL || "45");
  if (!Number.isSafeInteger(minUpdateInterval) || minUpdateInterval < 0 || minUpdateInterval >= 60) {
    throw new Error("RWA_MIN_UPDATE_INTERVAL must be an integer from 0 through 59 seconds");
  }

  if (hre.network.name !== "hardhat") {
    for (const [label, address] of Object.entries(dependencies)) await requireCode(address, label);
  }

  console.log(`Network: ${hre.network.name}`);
  console.log(`Deployer: ${deployer.address}`);
  const oracle = await deploy("AchRWAOracle");
  const vault = await deploy("RWAVault", [await oracle.getAddress()]);
  const adapter = await deploy("AchSwapAdapter", [
    dependencies.v2Factory,
    dependencies.v2Router,
    dependencies.v3Factory,
    dependencies.v3Quoter,
    dependencies.v3Router,
    dependencies.wusdc,
  ]);

  await waitTx(oracle.setVault(await vault.getAddress()), "Oracle.setVault");
  for (const submitter of submitters) {
    await waitTx(oracle.addSubmitter(submitter), `Oracle.addSubmitter(${submitter})`);
  }

  const pairs = [];
  for (let i = 0; i < PAIRS.length; i++) {
    const [name, symbol, category, priceSource, description, maxStaleness, maxDeviation] = PAIRS[i];
    await waitTx(
      oracle.createPair(name, symbol, category, priceSource, description, maxStaleness, maxDeviation),
      `Oracle.createPair(${symbol})`,
    );
    if (minUpdateInterval > 0) {
      await waitTx(oracle.setMinUpdateInterval(i + 1, minUpdateInterval), `Oracle.setMinUpdateInterval(${symbol})`);
    }
    const pair = await oracle.getPair(i + 1);
    pairs.push({
      pairId: i + 1,
      name,
      symbol,
      category,
      synth: pair.synth,
      maxStaleness,
      maxDeviation,
      minUpdateInterval,
    });
  }

  const deployment = {
    schemaVersion: RWA_SCHEMA_VERSION,
    contractsRelease: RWA_RELEASE,
    network: hre.network.name,
    chainId: Number(network.chainId),
    deployer: deployer.address,
    contracts: {
      oracle: await oracle.getAddress(),
      vault: await vault.getAddress(),
      adapter: await adapter.getAddress(),
    },
    dependencies,
    submitters,
    pairs,
    timestamp: new Date().toISOString(),
  };

  console.log("RWA deployment complete");
  console.log(JSON.stringify(deployment.contracts, null, 2));
  if (hre.network.name === "hardhat") return;
  const deploymentsDir = path.join(__dirname, "..", "deployments");
  fs.mkdirSync(deploymentsDir, { recursive: true });
  const outputPath = path.join(deploymentsDir, `${hre.network.name}-rwa.json`);
  fs.writeFileSync(outputPath, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(`Saved: ${outputPath}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
