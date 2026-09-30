const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Registers a Uniswap V4 pool with the deployed AchV4Adapter.
 *
 * V4 has no enumerable factory: a pool is identified by its PoolKey, and there is no
 * way to derive one from a token pair. So the adapter carries an explicit registry, and
 * an empty registry is why a live, funded V4 pool quotes zero — the source is active
 * and simply has nothing to look at.
 *
 * `sync-v4-pools.js` does this from a subgraph and deploys a fresh adapter. This is the
 * direct route for a pool already confirmed on chain: `registerPool` is owner-only on
 * the existing adapter, so nothing is redeployed and nothing else changes.
 *
 * The adapter checks ordering, tick spacing and hooks but not whether the pool exists,
 * so this verifies initialization and liquidity through the PoolManager's own storage
 * before spending anything. A registered-but-uninitialized pool would make every quote
 * that touches this source revert.
 *
 *   POOL="USDC/EURC:500:10" npx hardhat run scripts/register-v4-pool.js --network arcMainnet
 */

const POOLS_SLOT = 6;
const abi = hre.ethers.AbiCoder.defaultAbiCoder();

const POOL_MANAGER_ABI = ["function extsload(bytes32 slot) view returns (bytes32 value)"];
const ADAPTER_ABI = [
  "function owner() view returns (address)",
  "function poolCount() view returns (uint256)",
  "function poolManager() view returns (address)",
  "function registerPool((address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks) key)",
];

function poolIdFor(currency0, currency1, fee, tickSpacing, hooks) {
  return hre.ethers.keccak256(
    abi.encode(["address", "address", "uint24", "int24", "address"], [currency0, currency1, fee, tickSpacing, hooks]),
  );
}

/** slot0 and liquidity straight out of the PoolManager, as sync-v4-pools reads them. */
async function readPoolState(poolManager, poolId) {
  const base = BigInt(hre.ethers.keccak256(abi.encode(["bytes32", "uint256"], [poolId, POOLS_SLOT])));
  const slot0 = BigInt(await poolManager.extsload(hre.ethers.toBeHex(base, 32)));
  const liquidity = BigInt(await poolManager.extsload(hre.ethers.toBeHex(base + 3n, 32)));
  return {
    sqrtPriceX96: slot0 & ((1n << 160n) - 1n),
    tick: BigInt.asIntN(24, (slot0 >> 160n) & 0xffffffn),
    lpFee: (slot0 >> 208n) & 0xffffffn,
    liquidity,
  };
}

async function main() {
  const network = hre.network.name;
  const [signer] = await hre.ethers.getSigners();
  const record = JSON.parse(fs.readFileSync(
    path.join(__dirname, "..", "deployments", `${network}-aggregator-v3.json`), "utf8",
  ));

  const currency0 = hre.ethers.getAddress(process.env.CURRENCY0 || record.dependencies.nativeAsset);
  const currency1 = hre.ethers.getAddress(process.env.CURRENCY1 || "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1");
  const fee = Number(process.env.FEE || 500);
  const tickSpacing = Number(process.env.TICK_SPACING || 10);
  const hooks = hre.ethers.getAddress(process.env.HOOKS || hre.ethers.ZeroAddress);

  if (currency0.toLowerCase() >= currency1.toLowerCase()) {
    throw new Error("currency0 must sort before currency1");
  }

  const v4Source = record.aggregatorSources?.find?.((s) => s.protocol === "V4");
  const adapterAddress = process.env.V4_ADAPTER || record.contracts.v4Adapter;
  if (!adapterAddress) throw new Error("No V4 adapter in the deployment record");

  const adapter = new hre.ethers.Contract(adapterAddress, ADAPTER_ABI, signer);
  const poolManagerAddress = await adapter.poolManager();
  const poolManager = new hre.ethers.Contract(poolManagerAddress, POOL_MANAGER_ABI, hre.ethers.provider);

  console.log(`Adapter:      ${adapterAddress}`);
  console.log(`PoolManager:  ${poolManagerAddress}`);
  console.log(`Pool:         ${currency0} / ${currency1}  fee=${fee} tickSpacing=${tickSpacing} hooks=${hooks}`);
  console.log(`Pools now:    ${await adapter.poolCount()}`);

  const owner = await adapter.owner();
  if (owner.toLowerCase() !== signer.address.toLowerCase()) {
    throw new Error(`Adapter owner is ${owner}, not ${signer.address}`);
  }

  const poolId = poolIdFor(currency0, currency1, fee, tickSpacing, hooks);
  const state = await readPoolState(poolManager, poolId);
  console.log(`\npoolId:       ${poolId}`);
  console.log(`sqrtPriceX96: ${state.sqrtPriceX96}`);
  console.log(`tick:         ${state.tick}   lpFee: ${state.lpFee}`);
  console.log(`liquidity:    ${state.liquidity}`);

  if (state.sqrtPriceX96 === 0n) throw new Error("Pool is not initialized on chain");
  if (state.liquidity === 0n && process.env.ALLOW_EMPTY !== "1") {
    throw new Error("Pool has no liquidity; set ALLOW_EMPTY=1 to register it anyway");
  }

  if (process.env.REGISTER_CONFIRM !== "1") {
    console.log("\nVerification only. Re-run with REGISTER_CONFIRM=1 to register.");
    return;
  }

  const tx = await adapter.registerPool({ currency0, currency1, fee, tickSpacing, hooks });
  const receipt = await tx.wait();
  console.log(`\nRegistered in ${receipt.hash}  gas ${receipt.gasUsed}`);
  console.log(`Pools now:    ${await adapter.poolCount()}`);

  if (v4Source) {
    console.log(`\nV4 is source index ${v4Source.index} (mask ${v4Source.mask ?? 1n << BigInt(v4Source.index)}).`);
  }
}

main().catch((error) => { console.error(error); process.exitCode = 1; });
