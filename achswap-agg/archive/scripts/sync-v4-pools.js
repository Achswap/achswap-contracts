/**
 * Discovers Arc V4 pools from the configured subgraph, verifies that each pool
 * is initialized on-chain, and deploys a fresh AchV4Adapter containing only
 * verified pools.
 *
 * Required environment:
 *   GRAPH_AUTH  Subgraph bearer token. Keep this value out of source control.
 *   V4_ALLOWED_TOKENS  Comma-separated reviewed token addresses (native zero is added).
 *   SYNC_V4_CONFIRM=DEPLOY_VERIFIED_POOLS  Explicit mutation confirmation.
 *
 * Usage:
 *   npx hardhat run scripts/sync-v4-pools.js --network arcTestnet
 */

const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 3;
const CONTRACTS_RELEASE = "2026-07-production-aggregator-v3";

const GRAPH_URL = process.env.GRAPH_URL
  || "https://api.studio.thegraph.com/query/1742338/v-4/version/latest";
const GRAPH_AUTH = process.env.GRAPH_AUTH;
const MAX_POOLS = Number(process.env.V4_MAX_POOLS || "32");
const MIN_LIQUIDITY = BigInt(process.env.V4_MIN_LIQUIDITY || "1");

const POOLS_QUERY = `{
  v4Pools(first: 1000) {
    id
    token0 { id symbol decimals }
    token1 { id symbol decimals }
    fee
    tickSpacing
    hooks
    liquidity
  }
}`;

// PoolManager exposes raw storage through extsload. The pools mapping is slot 6.
const POOLS_SLOT = 6;
const POOL_MANAGER_ABI = [
  "function extsload(bytes32 slot) view returns (bytes32 value)",
];
const NATIVE = hre.ethers.ZeroAddress;

function addressSet(name, defaultValues = []) {
  const raw = (process.env[name] || "").split(",").map((value) => value.trim()).filter(Boolean);
  const values = [...defaultValues, ...raw];
  const set = new Set();
  for (const value of values) {
    if (!hre.ethers.isAddress(value)) throw new Error(`${name} contains invalid address: ${value}`);
    set.add(hre.ethers.getAddress(value).toLowerCase());
  }
  return set;
}

function deploymentPath() {
  return process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
}

function readDeployment() {
  const file = deploymentPath();
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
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
    throw new Error("Deployment file predates the July 2026 contracts; deploy a fresh release before syncing V4");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId does not match provider");
  await requireCode(deployment.contracts.executionRouter, "ExecutionRouter");
  await requireCode(deployment.contracts.quoteEngine, "QuoteEngine");
  await requireCode(deployment.contracts.feeController, "FeeController");
  await requireCode(deployment.dependencies.poolManager, "PoolManager");
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  if ((await quoteEngine.router()) !== deployment.contracts.executionRouter) throw new Error("QuoteEngine router mismatch");
  if ((await quoteEngine.feeController()) !== deployment.contracts.feeController) throw new Error("QuoteEngine fee controller mismatch");
}

async function subgraphQuery(query) {
  if (!GRAPH_AUTH) {
    throw new Error("GRAPH_AUTH is required; provide the subgraph token through the environment");
  }
  const authorization = GRAPH_AUTH.startsWith("Bearer ") ? GRAPH_AUTH : `Bearer ${GRAPH_AUTH}`;
  const res = await fetch(GRAPH_URL, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: authorization },
    body: JSON.stringify({ query, variables: {} }),
  });
  if (!res.ok) throw new Error(`Subgraph HTTP ${res.status}`);
  const json = await res.json();
  if (json.errors) throw new Error(`Subgraph error: ${JSON.stringify(json.errors)}`);
  return json.data;
}

function normalizeAddress(addr) {
  return hre.ethers.getAddress(addr);
}

function makePoolKeyHash(currency0, currency1, fee, tickSpacing, hooks) {
  const encoded = hre.ethers.AbiCoder.defaultAbiCoder().encode(
    ["address", "address", "uint24", "int24", "address"],
    [currency0, currency1, fee, tickSpacing, hooks],
  );
  return hre.ethers.keccak256(encoded);
}

async function main() {
  const deployment = readDeployment();
  await validateDeployment(deployment);
  if (!deployment.liquidityDomains?.v4) throw new Error("Deployment is missing the V4 liquidity domain");
  const registry = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  if (await registry.adapterCount() >= 32n) throw new Error("QuoteEngine already has the maximum 32 adapters");
  if (!Number.isSafeInteger(MAX_POOLS) || MAX_POOLS < 1 || MAX_POOLS > 64) {
    throw new Error("V4_MAX_POOLS must be between 1 and 64");
  }
  const allowedTokens = addressSet("V4_ALLOWED_TOKENS", [NATIVE]);
  if (allowedTokens.size === 1) throw new Error("V4_ALLOWED_TOKENS must include at least one reviewed ERC20");
  const allowedHooks = addressSet("V4_ALLOWED_HOOKS", [NATIVE]);
  const provider = hre.ethers.provider;
  const [deployer] = await hre.ethers.getSigners();
  if (!deployer) throw new Error("No deployer account configured");
  const poolManagerAddress = deployment.dependencies.poolManager;

  console.log(`Deployer: ${deployer.address}`);
  console.log(`PoolManager: ${poolManagerAddress}`);

  const poolManager = new hre.ethers.Contract(poolManagerAddress, POOL_MANAGER_ABI, provider);

  console.log("\n[1/5] Fetching pools from subgraph...");
  const data = await subgraphQuery(POOLS_QUERY);
  const subgraphPools = data.v4Pools;
  console.log(`  Subgraph returned ${subgraphPools.length} pools`);

  console.log("\n[2/5] Verifying pools on-chain...");
  const verified = [];
  let skipped = 0;
  const seen = new Set();

  for (const pool of subgraphPools) {
    let c0 = normalizeAddress(pool.token0.id);
    let c1 = normalizeAddress(pool.token1.id);
    if (c0.toLowerCase() > c1.toLowerCase()) [c0, c1] = [c1, c0];

    const fee = Number(pool.fee);
    const tickSpacing = Number(pool.tickSpacing);
    const hooks = normalizeAddress(pool.hooks);
    const poolId = makePoolKeyHash(c0, c1, fee, tickSpacing, hooks);
    const label = `${pool.token0.symbol || c0.slice(0, 8)} / ${pool.token1.symbol || c1.slice(0, 8)} fee=${fee}`;

    if (!allowedTokens.has(c0.toLowerCase()) || !allowedTokens.has(c1.toLowerCase())) {
      console.log(`  [SKIP] ${label} — token not allowlisted`);
      skipped++;
      continue;
    }
    if (!allowedHooks.has(hooks.toLowerCase())) {
      console.log(`  [SKIP] ${label} — hook not allowlisted`);
      skipped++;
      continue;
    }
    if (BigInt(pool.liquidity || "0") < MIN_LIQUIDITY) {
      console.log(`  [SKIP] ${label} — liquidity below threshold`);
      skipped++;
      continue;
    }
    if (seen.has(poolId)) continue;
    if (verified.length >= MAX_POOLS) {
      console.log(`  [SKIP] ${label} — V4_MAX_POOLS reached`);
      skipped++;
      continue;
    }

    const stateSlot = hre.ethers.solidityPackedKeccak256(
      ["bytes32", "uint256"],
      [poolId, POOLS_SLOT],
    );
    let exists = false;
    try {
      const raw = await poolManager.extsload(stateSlot);
      exists = (BigInt(raw) & ((1n << 160n) - 1n)) !== 0n;
    } catch {
      exists = false;
    }

    if (!exists) {
      console.log(`  [SKIP] ${label} — pool not initialized on PoolManager`);
      skipped++;
      continue;
    }

    console.log(`  [OK]   ${label} — verified`);
    seen.add(poolId);
    verified.push({ currency0: c0, currency1: c1, fee, tickSpacing, hooks, label });
  }

  console.log(`\n  Verified: ${verified.length} | Skipped: ${skipped}`);
  if (verified.length === 0) {
    console.log("\nNo valid pools to register. Exiting.");
    return;
  }

  if (process.env.SYNC_V4_CONFIRM !== "DEPLOY_VERIFIED_POOLS") {
    throw new Error("Review the verified list, then set SYNC_V4_CONFIRM=DEPLOY_VERIFIED_POOLS to deploy");
  }

  console.log("\n[3/5] Deploying fresh AchV4Adapter...");
  const factory = await hre.ethers.getContractFactory("AchV4Adapter");
  const newAdapter = await factory.deploy(poolManagerAddress);
  await newAdapter.waitForDeployment();
  const newAdapterAddress = await newAdapter.getAddress();
  const deploymentReceipt = await newAdapter.deploymentTransaction().wait();
  const runtimeCode = await hre.ethers.provider.getCode(newAdapterAddress);
  console.log(`  New V4Adapter: ${newAdapterAddress}`);
  const executorTx = await newAdapter.setExecutor(deployment.contracts.executionRouter);
  await executorTx.wait();
  console.log(`  Executor: ${deployment.contracts.executionRouter}`);

  const nonzeroHooks = [...new Set(verified.map((pool) => pool.hooks.toLowerCase()))]
    .filter((hook) => hook !== NATIVE.toLowerCase());
  for (const hook of nonzeroHooks) {
    const tx = await newAdapter.setHookAllowed(hook, true);
    await tx.wait();
    console.log(`  Allowlisted reviewed hook: ${hook}`);
  }

  console.log("\n[4/5] Registering verified pools...");
  for (const pool of verified) {
    const tx = await newAdapter.registerPool({
      currency0: pool.currency0,
      currency1: pool.currency1,
      fee: pool.fee,
      tickSpacing: pool.tickSpacing,
      hooks: pool.hooks,
    });
    const receipt = await tx.wait();
    console.log(`  [OK] ${pool.label}  tx=${receipt.hash}`);
  }

  const quoteEngine = registry;
  const adapterIndex = Number(await quoteEngine.adapterCount());
  const sourceLabel = String(process.env.SOURCE_ID || `V4_SYNC_${adapterIndex}`).slice(0, 31);
  const sourceIdBytes32 = hre.ethers.encodeBytes32String(sourceLabel);
  const liquidityDomain = deployment.liquidityDomains.v4;
  const registerTx = await quoteEngine.addAdapterWithMetadata(
    newAdapterAddress,
    3,
    sourceIdBytes32,
    liquidityDomain,
    NATIVE,
    NATIVE,
    NATIVE,
    NATIVE,
  );
  const registerReceipt = await registerTx.wait();

  const finalCount = Number(await newAdapter.poolCount());
  deployment.extraSources = deployment.extraSources || [];
  deployment.extraSources.push({
    kind: "v4",
    adapter: newAdapterAddress,
    protocol: 3,
    sourceId: sourceLabel,
    sourceIdBytes32,
    liquidityDomain,
    adapterIndex,
    adapterMask: (1n << BigInt(adapterIndex)).toString(),
    router: NATIVE,
    factory: NATIVE,
    quoter: NATIVE,
    poolManager: poolManagerAddress,
    nativeProfile: "arc-native",
    routerModel: "v4-pool-manager",
    adapterContract: "AchV4Adapter",
    nativeAsset: NATIVE,
    nativeScale: 1,
    registeredPools: verified.map(({ label, ...pool }) => pool),
    deploymentProof: {
      contractName: "AchV4Adapter",
      address: newAdapterAddress,
      transactionHash: deploymentReceipt.hash,
      blockNumber: deploymentReceipt.blockNumber,
      creationBytecodeHash: hre.ethers.keccak256((await hre.ethers.getContractFactory("AchV4Adapter")).bytecode),
      runtimeCodeHash: hre.ethers.keccak256(runtimeCode),
    },
    registrationTransaction: registerReceipt.hash,
  });
  deployment.v4PoolSyncUpdatedAt = new Date().toISOString();
  fs.writeFileSync(deploymentPath(), `${JSON.stringify(deployment, null, 2)}\n`);

  console.log(`\n[5/5] Done. New adapter has ${finalCount} registered pools.`);
  console.log(`  NEW V4 ADAPTER ADDRESS: ${newAdapterAddress}`);
  console.log(`  QuoteEngine adapter index: ${adapterIndex}`);
  console.log(`  Liquidity domain: ${liquidityDomain}`);
  console.log(`  Existing adapter remains active at index 2: ${deployment.contracts.v4Adapter}`);
  console.log(`  Deployment updated: ${deploymentPath()}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
