const hre = require("hardhat");

async function main() {
  const [deployer] = await hre.ethers.getSigners();
  const initialOwner = process.env.INITIAL_OWNER || deployer.address;

  const PoolManager = await hre.ethers.getContractFactory("PoolManager");
  const poolManager = await PoolManager.deploy(initialOwner);
  await poolManager.waitForDeployment();

  console.log("PoolManager:", await poolManager.getAddress());
  console.log("Initial owner:", initialOwner);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
