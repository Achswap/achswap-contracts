const fs = require("fs");
const path = require("path");
const hre = require("hardhat");
const {
  UNSUPPORTED_WETH, addressEnv, createRecorder, currentGasPrice, reportGas,
} = require("./lib/deploy-common");

/**
 * Completes the AchSwap V3 deployment with the two periphery contracts the app
 * uses but the first pass skipped:
 *
 *   TickLens    - batch tick reads behind the liquidity depth chart
 *   V3Migrator  - moves a V2 LP position into a V3 range in one transaction
 *
 * Both derive pool addresses from PoolAddress.POOL_INIT_CODE_HASH, so they are
 * only correct against the same build as the router and position manager.
 * Appends to the existing arcMainnet-achswap-v3.json record.
 */
async function main() {
  const [deployer] = await hre.ethers.getSigners();
  const file = path.join(__dirname, "..", "deployments", `${hre.network.name}-achswap-v3.json`);
  const record = JSON.parse(fs.readFileSync(file, "utf8"));

  if (record.contracts.tickLens && record.contracts.migrator) {
    console.log("TickLens and V3Migrator are already recorded; nothing to do.");
    return;
  }

  const weth = addressEnv("ACHSWAP_V3_WETH", UNSUPPORTED_WETH);
  const factory = record.contracts.factory;
  const positionManager = record.contracts.positionManager;
  console.log(`Network: ${hre.network.name}\nDeployer: ${deployer.address}`);
  console.log(`Factory: ${factory}\nPositionManager: ${positionManager}`);

  const { deploymentProofs, configurationTransactions, deploy, gasSummary } = createRecorder();

  const tickLens = await deploy("TickLens");
  const migrator = await deploy("V3Migrator", [factory, weth, positionManager]);

  // Both must agree with the factory the rest of the deployment uses.
  if (hre.ethers.getAddress(await migrator.factory()) !== hre.ethers.getAddress(factory)) {
    throw new Error("migrator.factory() does not match the recorded factory");
  }

  record.contracts.tickLens = await tickLens.getAddress();
  record.contracts.migrator = await migrator.getAddress();
  record.deploymentProofs.push(...deploymentProofs);
  record.configurationTransactions.push(...configurationTransactions);

  const gas = gasSummary(await currentGasPrice());
  record.gas = {
    ...record.gas,
    totalGas: (BigInt(record.gas.totalGas) + BigInt(gas.totalGas)).toString(),
    deploymentGas: (BigInt(record.gas.deploymentGas) + BigInt(gas.deploymentGas)).toString(),
    totalCostNative: hre.ethers.formatEther(
      (BigInt(record.gas.totalGas) + BigInt(gas.totalGas)) * BigInt(gas.gasPriceWei),
    ),
  };
  record.timestamp = new Date().toISOString();

  fs.writeFileSync(file, `${JSON.stringify(record, null, 2)}\n`);
  console.log(`\nTickLens : ${record.contracts.tickLens}`);
  console.log(`V3Migrator: ${record.contracts.migrator}`);
  reportGas(gas);
  console.log(`Updated: ${file}`);
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
