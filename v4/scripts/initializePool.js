const hre = require("hardhat");
const { SQRT_PRICE_1_1, getCoreAddresses, getPoolKey } = require("./v4Params");

async function main() {
  const { poolManager } = getCoreAddresses();
  const tokenA = process.env.TOKEN_A;
  const tokenB = process.env.TOKEN_B;
  const hook = process.env.HOOK;
  if (!tokenA || !tokenB || !hook) throw new Error("TOKEN_A, TOKEN_B, and HOOK env vars are required");

  const key = getPoolKey(tokenA, tokenB, hook);
  const manager = await hre.ethers.getContractAt("PoolManager", poolManager);
  const tx = await manager.initialize(key, SQRT_PRICE_1_1);
  const receipt = await tx.wait();

  console.log("Pool initialized");
  console.log("PoolManager:", poolManager);
  console.log("currency0:", key.currency0);
  console.log("currency1:", key.currency1);
  console.log("hook:", key.hooks);
  console.log("tx:", receipt.hash);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
