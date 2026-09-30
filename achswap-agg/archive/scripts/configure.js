const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 3;
const CONTRACTS_RELEASE = "2026-07-production-aggregator-v3";

function deploymentPath() {
  return process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
}

function readDeployment() {
  const file = deploymentPath();
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function writeDeployment(deployment) {
  fs.writeFileSync(deploymentPath(), `${JSON.stringify(deployment, null, 2)}\n`);
}

function addressListEnv(name) {
  return (process.env[name] || "")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean)
    .map((value) => {
      if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) throw new Error(`${name} invalid address: ${value}`);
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
      if (!Number.isSafeInteger(parsed) || parsed <= 0) throw new Error(`${name} invalid number: ${value}`);
      return parsed;
    });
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

async function waitTx(txPromise, label, deployment) {
  const tx = await txPromise;
  const receipt = await tx.wait();
  console.log(`${label}: ${receipt.hash}`);
  deployment.configurationTransactions ||= [];
  if (!deployment.configurationTransactions.some((entry) => entry.transactionHash === receipt.hash)) {
    deployment.configurationTransactions.push({
      label,
      transactionHash: receipt.hash,
      blockNumber: receipt.blockNumber,
    });
    writeDeployment(deployment);
  }
}

async function validateDeployment(deployment) {
  if (
    deployment.schemaVersion !== DEPLOYMENT_SCHEMA_VERSION
    || deployment.contractsRelease !== CONTRACTS_RELEASE
  ) {
    throw new Error("Deployment file is not the production aggregator v3 release");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId does not match provider");
  const c = deployment.contracts;
  for (const [address, label] of [
    [c.quoteEngine, "QuoteEngine"], [c.executionRouter, "ExecutionRouter"],
    [c.feeController, "FeeController"],
    [c.v2Adapter, "V2Adapter"], [c.v3Adapter, "V3Adapter"], [c.v4Adapter, "V4Adapter"],
  ]) {
    if (await hre.ethers.provider.getCode(address) === "0x") throw new Error(`${label} has no contract code`);
  }
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", c.quoteEngine);
  const executionRouter = await hre.ethers.getContractAt("AchExecutionRouter", c.executionRouter);
  if ((await quoteEngine.router()) !== c.executionRouter) throw new Error("QuoteEngine router mismatch");
  if ((await executionRouter.quoteEngine()) !== c.quoteEngine) throw new Error("ExecutionRouter quote engine mismatch");
  if ((await quoteEngine.feeController()) !== c.feeController) throw new Error("QuoteEngine fee controller mismatch");
  if ((await executionRouter.feeController()) !== c.feeController) throw new Error("ExecutionRouter fee controller mismatch");
  for (const [address, contractName, label] of [
    [c.v2Adapter, "AchV2Adapter", "V2"],
    [c.v3Adapter, "AchV3Adapter", "V3"],
    [c.v4Adapter, "AchV4Adapter", "V4"],
  ]) {
    const adapter = await hre.ethers.getContractAt(contractName, address);
    if ((await adapter.executor()) !== c.executionRouter) throw new Error(`${label} executor mismatch`);
  }
}

async function readArray(countPromise, getter) {
  const count = Number(await countPromise);
  const values = [];
  for (let i = 0; i < count; i++) values.push(await getter(i));
  return values;
}

async function snapshotConfiguration(deployment, quoteEngine, v2Adapter, v3Adapter, v4Adapter) {
  const v2Intermediates = await readArray(v2Adapter.intermediateCount(), (i) => v2Adapter.intermediates(i));
  const v3Intermediates = await readArray(v3Adapter.intermediateCount(), (i) => v3Adapter.intermediates(i));
  const v3FeeTiers = await readArray(v3Adapter.feeTierCount(), async (i) => Number(await v3Adapter.feeTiers(i)));
  const v3FeeSplitBps = await readArray(v3Adapter.feeSplitCount(), async (i) => Number(await v3Adapter.feeSplitBps(i)));
  const searchParams = {
    splitParts: Number(await quoteEngine.splitParts()),
    splitCandidates: Number(await quoteEngine.splitCandidates()),
    extraSegmentBps: Number(await quoteEngine.extraSegmentBps()),
    probeBps: Number(await quoteEngine.probeBps()),
  };

  const v4Pools = [];
  const poolCount = Number(await v4Adapter.poolCount());
  for (let i = 0; i < poolCount; i++) {
    const poolId = await v4Adapter.poolIds(i);
    const key = await v4Adapter.pools(poolId);
    v4Pools.push({
      currency0: key.currency0,
      currency1: key.currency1,
      fee: Number(key.fee),
      tickSpacing: Number(key.tickSpacing),
      hooks: key.hooks,
    });
  }

  Object.assign(deployment.dependencies, {
    intermediates: v2Intermediates,
    v2Intermediates,
    v3Intermediates,
    v2MaxHops: Number(await v2Adapter.maxHops()),
    v3FeeTiers,
    v3FeeSplitBps,
    searchParams,
    v4Pools,
  });
  deployment.configurationUpdatedAt = new Date().toISOString();
  writeDeployment(deployment);
}

async function main() {
  const deployment = readDeployment();
  await validateDeployment(deployment);
  const contracts = deployment.contracts;

  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", contracts.quoteEngine);
  const v2Adapter = await hre.ethers.getContractAt("AchV2Adapter", contracts.v2Adapter);
  const v3Adapter = await hre.ethers.getContractAt("AchV3Adapter", contracts.v3Adapter);
  const v4Adapter = await hre.ethers.getContractAt("AchV4Adapter", contracts.v4Adapter);

  const intermediates = addressListEnv("INTERMEDIATE_TOKENS");
  for (const token of intermediates) {
    await waitTx(v2Adapter.addIntermediate(token), `V2.addIntermediate(${token})`, deployment);
    await waitTx(v3Adapter.addIntermediate(token), `V3.addIntermediate(${token})`, deployment);
  }

  const v2MaxHops = Number(process.env.V2_MAX_HOPS || "0");
  if (v2MaxHops > 0) await waitTx(v2Adapter.setMaxHops(v2MaxHops), "V2.setMaxHops", deployment);

  const v3FeeTiers = uintListEnv("V3_FEE_TIERS");
  if (v3FeeTiers.length > 0) await waitTx(v3Adapter.setFeeTiers(v3FeeTiers), "V3.setFeeTiers", deployment);

  const v3FeeSplitBps = uintListEnv("V3_FEE_SPLIT_BPS");
  if (v3FeeSplitBps.length > 0) {
    await waitTx(v3Adapter.setFeeSplitBps(v3FeeSplitBps), "V3.setFeeSplitBps", deployment);
  }

  // The split search is tuned by four numbers now rather than a table of ratios:
  // how finely the trade is divided, how many liquidity domains get sized, how much
  // extra output another segment must win to be worth its gas, and what fraction of
  // the trade a source is re-probed at when it cannot quote the whole thing. They
  // are set together because setSearchParams validates them as a set.
  const searchParams = uintListEnv("QUOTE_SEARCH_PARAMS");
  if (searchParams.length > 0) {
    if (searchParams.length !== 4) {
      throw new Error(
        "QUOTE_SEARCH_PARAMS must be parts,candidates,extraSegmentBps,probeBps"
      );
    }
    await waitTx(
      quoteEngine.setSearchParams(...searchParams),
      "QuoteEngine.setSearchParams",
      deployment
    );
  }

  for (const pool of v4PoolsEnv()) {
    await waitTx(
      v4Adapter.registerPool(pool),
      `V4.registerPool(${pool.currency0}/${pool.currency1})`,
      deployment
    );
  }

  await snapshotConfiguration(deployment, quoteEngine, v2Adapter, v3Adapter, v4Adapter);
  console.log(`Updated deployment snapshot: ${deploymentPath()}`);

  console.log("Configuration complete");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
