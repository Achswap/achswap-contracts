const hre = require("hardhat");

async function main() {
  const poolManager = process.env.POOL_MANAGER;
  if (!poolManager) throw new Error("POOL_MANAGER env var is required");

  const Router = await hre.ethers.getContractFactory("AchSwapV4Router");
  const router = await Router.deploy(poolManager);
  await router.waitForDeployment();

  console.log("AchSwapV4Router:", await router.getAddress());
  console.log("PoolManager:", poolManager);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
