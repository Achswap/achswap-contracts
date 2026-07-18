const hre = require("hardhat");

const BEFORE_SWAP_FLAG = 1n << 7n;
const AFTER_SWAP_FLAG = 1n << 6n;
const HOOK_MASK = (1n << 14n) - 1n;
const REQUIRED_FLAGS = BEFORE_SWAP_FLAG | AFTER_SWAP_FLAG;

function hasRequiredFlags(address) {
  const value = BigInt(address);
  return (value & HOOK_MASK) === REQUIRED_FLAGS;
}

async function main() {
  const Factory = await hre.ethers.getContractFactory("Create2Factory");
  const factory = await Factory.deploy();
  await factory.waitForDeployment();
  const factoryAddress = await factory.getAddress();

  const Hook = await hre.ethers.getContractFactory("AchSwapV4Hook");
  const creationCode = Hook.bytecode;
  const initCodeHash = hre.ethers.keccak256(creationCode);

  let salt;
  let hookAddress;
  for (let i = 0n; i < 1_000_000n; i++) {
    salt = hre.ethers.zeroPadValue(hre.ethers.toBeHex(i), 32);
    hookAddress = hre.ethers.getCreate2Address(factoryAddress, salt, initCodeHash);
    if (hasRequiredFlags(hookAddress)) break;
  }

  if (!hasRequiredFlags(hookAddress)) throw new Error("Could not mine hook salt");

  const tx = await factory.deploy(salt, creationCode);
  await tx.wait();

  console.log("Create2Factory:", factoryAddress);
  console.log("AchSwapV4Hook:", hookAddress);
  console.log("Hook salt:", salt);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
