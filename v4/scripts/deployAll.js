const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const SCHEMA_VERSION = 1;
const CONTRACTS_RELEASE = "2026-07-achswap-v4-v1";
const BEFORE_SWAP_FLAG = 1n << 7n;
const AFTER_SWAP_FLAG = 1n << 6n;
const HOOK_MASK = (1n << 14n) - 1n;
const REQUIRED_FLAGS = BEFORE_SWAP_FLAG | AFTER_SWAP_FLAG;

function hasRequiredFlags(address) {
  return (BigInt(address) & HOOK_MASK) === REQUIRED_FLAGS;
}

async function deploy(name, args = []) {
  const factory = await hre.ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  console.log(`${name}: ${await contract.getAddress()}`);
  return contract;
}

async function main() {
  if (hre.network.name !== "hardhat" && process.env.DEPLOY_V4_CONFIRM !== "DEPLOY_V4_TESTNET") {
    throw new Error("Set DEPLOY_V4_CONFIRM=DEPLOY_V4_TESTNET for an intentional live deployment");
  }
  const [deployer] = await hre.ethers.getSigners();
  if (!deployer) throw new Error("No deployer account configured");
  const network = await hre.ethers.provider.getNetwork();
  if (hre.network.name !== "hardhat" && network.chainId !== 5042002n) {
    throw new Error(`Refusing V4 deployment on unexpected chain ${network.chainId}`);
  }
  const initialOwner = process.env.INITIAL_OWNER || deployer.address;
  if (!hre.ethers.isAddress(initialOwner) || initialOwner === hre.ethers.ZeroAddress) {
    throw new Error("INITIAL_OWNER must be a non-zero address");
  }

  console.log(`Network: ${hre.network.name}`);
  console.log(`Deployer: ${deployer.address}`);
  const poolManager = await deploy("PoolManager", [initialOwner]);
  const router = await deploy("AchSwapV4Router", [await poolManager.getAddress()]);
  const create2Factory = await deploy("Create2Factory");

  const hookFactory = await hre.ethers.getContractFactory("AchSwapV4Hook");
  const initCodeHash = hre.ethers.keccak256(hookFactory.bytecode);
  const create2FactoryAddress = await create2Factory.getAddress();
  let salt;
  let hookAddress;
  for (let i = 0n; i < 1_000_000n; i++) {
    salt = hre.ethers.zeroPadValue(hre.ethers.toBeHex(i), 32);
    hookAddress = hre.ethers.getCreate2Address(create2FactoryAddress, salt, initCodeHash);
    if (hasRequiredFlags(hookAddress)) break;
  }
  if (!hasRequiredFlags(hookAddress)) throw new Error("Could not mine a hook salt with the required permission bits");
  const hookTx = await create2Factory.deploy(salt, hookFactory.bytecode);
  const hookReceipt = await hookTx.wait();
  if (await hre.ethers.provider.getCode(hookAddress) === "0x") throw new Error("Hook deployment produced no code");
  console.log(`AchSwapV4Hook: ${hookAddress}`);
  console.log(`Hook deployment tx: ${hookReceipt.hash}`);

  const deployment = {
    schemaVersion: SCHEMA_VERSION,
    contractsRelease: CONTRACTS_RELEASE,
    network: hre.network.name,
    chainId: Number(network.chainId),
    deployer: deployer.address,
    initialOwner: hre.ethers.getAddress(initialOwner),
    contracts: {
      poolManager: await poolManager.getAddress(),
      router: await router.getAddress(),
      create2Factory: create2FactoryAddress,
      hook: hookAddress,
    },
    hookSalt: salt,
    timestamp: new Date().toISOString(),
  };

  console.log("V4 deployment complete");
  console.log(JSON.stringify(deployment.contracts, null, 2));
  if (hre.network.name === "hardhat") return;
  const deploymentsDir = path.join(__dirname, "..", "deployments");
  fs.mkdirSync(deploymentsDir, { recursive: true });
  const outputPath = path.join(deploymentsDir, `${hre.network.name}.json`);
  fs.writeFileSync(outputPath, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(`Saved: ${outputPath}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
