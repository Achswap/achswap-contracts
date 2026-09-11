const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const CONFIRMATION = "SET_V2_FEES";

function deploymentPath() {
  return process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-achswap-v2.json`);
}

function readDeployment() {
  const file = deploymentPath();
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function requiredAddress(name, allowZero) {
  const value = process.env[name] || "";
  if (!hre.ethers.isAddress(value)) throw new Error(`${name} must be an address`);
  if (!allowZero && hre.ethers.getAddress(value) === hre.ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return hre.ethers.getAddress(value);
}

async function main() {
  const deployment = readDeployment();
  const factoryAddress = hre.ethers.getAddress(
    process.env.FACTORY || deployment.contracts.factory,
  );

  const network = await hre.ethers.provider.getNetwork();
  if (deployment.chainId && BigInt(deployment.chainId) !== network.chainId) {
    throw new Error(`Deployment chainId ${deployment.chainId} != network ${network.chainId}`);
  }
  if ((await hre.ethers.provider.getCode(factoryAddress)) === "0x") {
    throw new Error(`Factory has no code at ${factoryAddress}`);
  }

  const [signer] = await hre.ethers.getSigners();
  if (!signer) throw new Error("No signer configured. Set PRIVATE_KEY.");
  const factory = await hre.ethers.getContractAt("AchSwapV2Factory", factoryAddress, signer);

  const [feeTo, feeToSetter] = await Promise.all([factory.feeTo(), factory.feeToSetter()]);
  console.log(JSON.stringify({
    factory: factoryAddress,
    signer: signer.address,
    feeTo,
    feeToSetter,
  }, null, 2));

  const action = String(process.env.FEE_ACTION || "status").trim().toLowerCase();
  if (action !== "status" && process.env.FEE_CONFIRM !== CONFIRMATION) {
    throw new Error(`Set FEE_CONFIRM=${CONFIRMATION} after reviewing the requested action`);
  }

  const wantsFeeTo = action === "set-fee-to" || action === "both";
  const wantsSetter = action === "set-fee-to-setter" || action === "both";
  if (!["status", "set-fee-to", "set-fee-to-setter", "both"].includes(action)) {
    throw new Error("FEE_ACTION must be status, set-fee-to, set-fee-to-setter, or both");
  }

  if (action === "status") return;

  // Only the current feeToSetter can call either setter.
  if (hre.ethers.getAddress(signer.address) !== hre.ethers.getAddress(feeToSetter)) {
    throw new Error(`Signer ${signer.address} is not the current feeToSetter ${feeToSetter}`);
  }

  if (wantsFeeTo) {
    const newFeeTo = requiredAddress("FEE_TO", true);
    if (hre.ethers.getAddress(newFeeTo) === hre.ethers.getAddress(feeTo)) {
      console.log(`feeTo already ${newFeeTo}, skipping`);
    } else {
      console.log(`setFeeTo(${newFeeTo}) ...`);
      const receipt = await (await factory.setFeeTo(newFeeTo)).wait();
      console.log(`setFeeTo confirmed: ${receipt.hash} (gas ${receipt.gasUsed})`);
    }
  }

  if (wantsSetter) {
    const newSetter = requiredAddress("FEE_TO_SETTER", false);
    const currentSetter = hre.ethers.getAddress(await factory.feeToSetter());
    if (hre.ethers.getAddress(newSetter) === currentSetter) {
      console.log(`feeToSetter already ${newSetter}, skipping`);
    } else {
      console.log(`setFeeToSetter(${newSetter}) ...`);
      const receipt = await (await factory.setFeeToSetter(newSetter)).wait();
      console.log(`setFeeToSetter confirmed: ${receipt.hash} (gas ${receipt.gasUsed})`);
    }
  }

  console.log(JSON.stringify({
    feeTo: await factory.feeTo(),
    feeToSetter: await factory.feeToSetter(),
  }, null, 2));
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
