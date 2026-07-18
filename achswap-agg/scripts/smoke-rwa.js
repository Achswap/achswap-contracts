const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const RWA_SCHEMA_VERSION = 1;
const RWA_RELEASE = "2026-07-rwa-hardened-v1";

function sameAddress(a, b) {
  return String(a).toLowerCase() === String(b).toLowerCase();
}

async function requireCode(address, label) {
  if (await hre.ethers.provider.getCode(address) === "0x") throw new Error(`${label} has no code at ${address}`);
}

async function main() {
  const deploymentPath = process.env.RWA_DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-rwa.json`);
  if (!fs.existsSync(deploymentPath)) throw new Error(`RWA deployment file not found: ${deploymentPath}`);
  const deployment = JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
  if (deployment.schemaVersion !== RWA_SCHEMA_VERSION || deployment.contractsRelease !== RWA_RELEASE) {
    throw new Error("Unexpected RWA deployment schema or release");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("RWA deployment chain mismatch");

  const { oracle: oracleAddress, vault: vaultAddress, adapter: adapterAddress } = deployment.contracts;
  await requireCode(oracleAddress, "AchRWAOracle");
  await requireCode(vaultAddress, "RWAVault");
  await requireCode(adapterAddress, "AchSwapAdapter");
  const oracle = await hre.ethers.getContractAt("AchRWAOracle", oracleAddress);
  const vault = await hre.ethers.getContractAt("RWAVault", vaultAddress);
  const adapter = await hre.ethers.getContractAt("AchSwapAdapter", adapterAddress);

  if (!sameAddress(await oracle.vault(), vaultAddress)) throw new Error("Oracle vault mismatch");
  if (!sameAddress(await vault.oracle(), oracleAddress)) throw new Error("Vault oracle mismatch");
  if (!sameAddress(await adapter.v2Factory(), deployment.dependencies.v2Factory)) throw new Error("RWA adapter V2 factory mismatch");
  if (!sameAddress(await adapter.v2Router(), deployment.dependencies.v2Router)) throw new Error("RWA adapter V2 router mismatch");
  if (!sameAddress(await adapter.v3Factory(), deployment.dependencies.v3Factory)) throw new Error("RWA adapter V3 factory mismatch");
  if (!sameAddress(await adapter.v3Quoter(), deployment.dependencies.v3Quoter)) throw new Error("RWA adapter V3 quoter mismatch");
  if (!sameAddress(await adapter.v3Router(), deployment.dependencies.v3Router)) throw new Error("RWA adapter V3 router mismatch");
  if (!sameAddress(await adapter.WETH(), deployment.dependencies.wusdc)) throw new Error("RWA adapter WUSDC mismatch");

  if (await oracle.pairCount() !== BigInt(deployment.pairs.length)) throw new Error("RWA pair count mismatch");
  for (const expected of deployment.pairs) {
    const pair = await oracle.getPair(expected.pairId);
    if (pair.symbol !== expected.symbol || !sameAddress(pair.synth, expected.synth)) {
      throw new Error(`RWA pair ${expected.pairId} mismatch`);
    }
    await requireCode(pair.synth, `RWASynth ${expected.symbol}`);
    if (await oracle.minUpdateInterval(expected.pairId) !== BigInt(expected.minUpdateInterval)) {
      throw new Error(`RWA pair ${expected.symbol} update interval mismatch`);
    }
  }
  for (const submitter of deployment.submitters) {
    if (!(await oracle.isSubmitter(submitter))) throw new Error(`Unauthorized configured submitter ${submitter}`);
  }
  console.log(`RWA smoke passed: ${deployment.pairs.length} pairs, ${deployment.submitters.length} submitters`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
