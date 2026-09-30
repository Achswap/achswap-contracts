const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 3;
const CONTRACTS_RELEASE = "2026-07-production-aggregator-v3";
const CONFIRMATION = "MANAGE_ACH_FEE";

function deploymentPath() {
  return process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
}

function readDeployment() {
  const file = deploymentPath();
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function requiredBps() {
  const value = Number(process.env.NEW_FEE_BPS);
  if (!Number.isSafeInteger(value) || value < 0 || value > 15) {
    throw new Error("NEW_FEE_BPS must be an integer from 0 through 15");
  }
  return value;
}

function requiredAddress(name) {
  const value = process.env[name] || "";
  if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return hre.ethers.getAddress(value);
}

async function main() {
  const deployment = readDeployment();
  if (
    deployment.schemaVersion !== DEPLOYMENT_SCHEMA_VERSION
    || deployment.contractsRelease !== CONTRACTS_RELEASE
  ) throw new Error("Deployment file is not aggregator v3");

  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId mismatch");
  if (await hre.ethers.provider.getCode(deployment.contracts.feeController) === "0x") {
    throw new Error("FeeController has no code");
  }

  const [signer] = await hre.ethers.getSigners();
  if (!signer) throw new Error("No signer configured");
  const feeController = await hre.ethers.getContractAt(
    "AchFeeController", deployment.contracts.feeController, signer,
  );
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const executionRouter = await hre.ethers.getContractAt("AchExecutionRouter", deployment.contracts.executionRouter);
  if ((await quoteEngine.feeController()) !== deployment.contracts.feeController) throw new Error("QuoteEngine wiring mismatch");
  if ((await executionRouter.feeController()) !== deployment.contracts.feeController) throw new Error("ExecutionRouter wiring mismatch");

  const action = String(process.env.FEE_ACTION || "status").trim().toLowerCase();
  if (action !== "status" && process.env.FEE_CONFIRM !== CONFIRMATION) {
    throw new Error(`Set FEE_CONFIRM=${CONFIRMATION} after reviewing the requested action`);
  }

  let tx;
  if (action === "schedule-increase") {
    tx = await feeController.scheduleFeeIncrease(requiredBps());
  } else if (action === "execute-increase") {
    tx = await feeController.executeFeeIncrease();
  } else if (action === "cancel-increase") {
    tx = await feeController.cancelFeeIncrease();
  } else if (action === "decrease") {
    tx = await feeController.decreaseFee(requiredBps());
  } else if (action === "start-recipient-transfer") {
    tx = await feeController.transferFeeRecipient(requiredAddress("NEW_FEE_RECIPIENT"));
  } else if (action === "accept-recipient") {
    tx = await feeController.acceptFeeRecipient();
  } else if (action !== "status") {
    throw new Error(
      "FEE_ACTION must be status, schedule-increase, execute-increase, cancel-increase, decrease, start-recipient-transfer, or accept-recipient",
    );
  }

  if (tx) {
    const receipt = await tx.wait();
    console.log(`Transaction: ${receipt.hash}`);
  }

  const [feeBps, recipient, pendingRecipient, pendingFeeBps, executeAfter, owner, pendingOwner] = await Promise.all([
    feeController.feeBps(),
    feeController.feeRecipient(),
    feeController.pendingFeeRecipient(),
    feeController.pendingFeeBps(),
    feeController.pendingFeeValidAt(),
    feeController.owner(),
    feeController.pendingOwner(),
  ]);
  console.log(JSON.stringify({
    feeController: deployment.contracts.feeController,
    feeBps: Number(feeBps),
    maximumFeeBps: Number(await feeController.MAX_FEE_BPS()),
    feeRecipient: recipient,
    pendingFeeRecipient: pendingRecipient,
    pendingFeeBps: Number(pendingFeeBps),
    feeIncreaseExecuteAfter: executeAfter.toString(),
    owner,
    pendingOwner,
  }, null, 2));
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
