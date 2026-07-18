const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const SCHEMA_VERSION = 1;
const CONTRACTS_RELEASE = "2026-07-achswap-v4-v1";
const HOOK_MASK = (1n << 14n) - 1n;
const REQUIRED_FLAGS = (1n << 7n) | (1n << 6n);

function sameAddress(a, b) {
  return String(a).toLowerCase() === String(b).toLowerCase();
}

async function requireCode(address, label) {
  if (await hre.ethers.provider.getCode(address) === "0x") throw new Error(`${label} has no code at ${address}`);
}

async function main() {
  const deploymentPath = process.env.V4_DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}.json`);
  if (!fs.existsSync(deploymentPath)) throw new Error(`V4 deployment file not found: ${deploymentPath}`);
  const deployment = JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
  if (deployment.schemaVersion !== SCHEMA_VERSION || deployment.contractsRelease !== CONTRACTS_RELEASE) {
    throw new Error("Unexpected V4 deployment schema or release");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("V4 deployment chain mismatch");
  const c = deployment.contracts;
  for (const [label, address] of Object.entries(c)) await requireCode(address, label);

  const manager = await hre.ethers.getContractAt("PoolManager", c.poolManager);
  const router = await hre.ethers.getContractAt("AchSwapV4Router", c.router);
  if (!sameAddress(await manager.owner(), deployment.initialOwner)) throw new Error("PoolManager owner mismatch");
  if (!sameAddress(await router.manager(), c.poolManager)) throw new Error("V4 router manager mismatch");
  if ((BigInt(c.hook) & HOOK_MASK) !== REQUIRED_FLAGS) throw new Error("Hook permission bits mismatch");
  console.log("V4 deployment smoke passed");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
