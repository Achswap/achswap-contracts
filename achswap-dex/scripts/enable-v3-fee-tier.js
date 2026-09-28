const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Enable a V3 fee tier on an already-deployed AchSwapV3Factory.
 *
 * The live Arc factory was deployed before 100000 (10%) existed in the constructor.
 * Creating a 10% pool reverts until feeAmountTickSpacing(100000) is non-zero.
 *
 *   FEE=100000 TICK_SPACING=2000 FEE_CONFIRM=ENABLE_V3_FEE_TIER \
 *     npx hardhat run scripts/enable-v3-fee-tier.js --network arcMainnet
 *
 * Omit FEE_CONFIRM to print current spacing without sending a transaction.
 */

const CONFIRMATION = "ENABLE_V3_FEE_TIER";

function deploymentPath() {
  return process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-achswap-v3.json`);
}

function readDeployment() {
  const file = deploymentPath();
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

async function main() {
  const deployment = readDeployment();
  const factoryAddress = hre.ethers.getAddress(
    process.env.FACTORY || deployment.contracts.factory,
  );
  const fee = Number(process.env.FEE || "100000");
  const tickSpacing = Number(process.env.TICK_SPACING || "2000");
  if (!Number.isSafeInteger(fee) || fee <= 0 || fee >= 1_000_000) {
    throw new Error("FEE must be an integer in (0, 1000000)");
  }
  if (!Number.isSafeInteger(tickSpacing) || tickSpacing <= 0 || tickSpacing >= 16384) {
    throw new Error("TICK_SPACING must be an integer in (0, 16384)");
  }

  const network = await hre.ethers.provider.getNetwork();
  if (deployment.chainId && BigInt(deployment.chainId) !== network.chainId) {
    throw new Error(`Deployment chainId ${deployment.chainId} != network ${network.chainId}`);
  }
  if ((await hre.ethers.provider.getCode(factoryAddress)) === "0x") {
    throw new Error(`Factory has no code at ${factoryAddress}`);
  }

  const [signer] = await hre.ethers.getSigners();
  if (!signer) throw new Error("No signer configured. Set PRIVATE_KEY.");
  const factory = await hre.ethers.getContractAt("AchSwapV3Factory", factoryAddress, signer);
  const owner = await factory.owner();
  const current = Number(await factory.feeAmountTickSpacing(fee));

  console.log(JSON.stringify({
    factory: factoryAddress,
    signer: signer.address,
    owner,
    fee,
    tickSpacing,
    currentSpacing: current,
  }, null, 2));

  if (process.env.FEE_CONFIRM !== CONFIRMATION) {
    console.log("Dry run. Set FEE_CONFIRM=ENABLE_V3_FEE_TIER to send enableFeeAmount.");
    return;
  }

  if (hre.ethers.getAddress(signer.address) !== hre.ethers.getAddress(owner)) {
    throw new Error(`Signer ${signer.address} is not the factory owner ${owner}`);
  }
  if (current !== 0) {
    if (current === tickSpacing) {
      console.log(`fee ${fee} already enabled at tickSpacing ${current}, skipping`);
      return;
    }
    throw new Error(`fee ${fee} is already enabled at tickSpacing ${current}; cannot change it`);
  }

  console.log(`enableFeeAmount(${fee}, ${tickSpacing}) ...`);
  const receipt = await (await factory.enableFeeAmount(fee, tickSpacing)).wait();
  console.log(`confirmed: ${receipt.hash} (gas ${receipt.gasUsed})`);
  console.log(JSON.stringify({
    fee,
    tickSpacing: Number(await factory.feeAmountTickSpacing(fee)),
  }, null, 2));
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
