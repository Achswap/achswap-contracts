const fs = require("fs");
const path = require("path");
const { ethers, network } = require("hardhat");

/**
 * Set fee tiers on the AchSwap V3 aggregator adapter only (not Uniswap / Synthra / UnitFlow).
 *
 * Dry run:
 *   npx hardhat run scripts/set-achswap-v3-fee-tiers.js --network arcMainnet
 *
 * Send:
 *   SET_FEE_TIERS_CONFIRM=SET_V3_FEE_TIERS \
 *     npx hardhat run scripts/set-achswap-v3-fee-tiers.js --network arcMainnet
 */

const CONFIRMATION = "SET_V3_FEE_TIERS";
const DEFAULT_SOURCE_ID = "ACHSWAP_V3";
const DEFAULT_TIERS = [100, 500, 3000, 10000, 100000];

function readDeployment() {
  const file = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${network.name}-aggregator-v3.json`);
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return { file, deployment: JSON.parse(fs.readFileSync(file, "utf8")) };
}

function parseTiers() {
  const raw = String(process.env.FEE_TIERS || "").trim();
  const tiers = (raw ? raw.split(",").map((part) => Number(part.trim())) : DEFAULT_TIERS.slice())
    .filter((fee, i, all) => all.indexOf(fee) === i);
  if (tiers.some((fee) => !Number.isSafeInteger(fee) || fee <= 0 || fee >= 1_000_000)) {
    throw new Error("FEE_TIERS must be a comma-separated list of fee amounts, e.g. 100,500,3000,10000,100000");
  }
  if (!tiers.includes(100000)) tiers.push(100000);
  return tiers;
}

async function main() {
  const { file, deployment } = readDeployment();
  const sourceId = process.env.SOURCE_ID || DEFAULT_SOURCE_ID;
  const source = (deployment.extraSources || []).find((entry) => entry.sourceId === sourceId && entry.kind === "v3");
  if (!source) throw new Error(`No v3 extra source named ${sourceId}`);

  const networkInfo = await ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== networkInfo.chainId) {
    throw new Error(`Deployment chainId ${deployment.chainId} != network ${networkInfo.chainId}`);
  }

  const [signer] = await ethers.getSigners();
  if (!signer) throw new Error("No signer. Set PRIVATE_KEY.");
  const adapter = await ethers.getContractAt(source.adapterContract, source.adapter, signer);
  const owner = await adapter.owner();
  const count = Number(await adapter.feeTierCount());
  const current = [];
  for (let i = 0; i < count; i++) current.push(Number(await adapter.feeTiers(i)));
  const next = parseTiers();

  console.log(JSON.stringify({
    adapter: source.adapter,
    sourceId,
    signer: signer.address,
    owner,
    current,
    next,
  }, null, 2));

  if (process.env.SET_FEE_TIERS_CONFIRM !== CONFIRMATION) {
    console.log("Dry run. Set SET_FEE_TIERS_CONFIRM=SET_V3_FEE_TIERS to send setFeeTiers.");
    return;
  }
  if (ethers.getAddress(signer.address) !== ethers.getAddress(owner)) {
    throw new Error(`Signer ${signer.address} is not adapter owner ${owner}`);
  }
  if (current.length === next.length && current.every((fee, i) => fee === next[i])) {
    console.log("Adapter already has these fee tiers, skipping");
    return;
  }

  const receipt = await (await adapter.setFeeTiers(next)).wait();
  const afterCount = Number(await adapter.feeTierCount());
  const after = [];
  for (let i = 0; i < afterCount; i++) after.push(Number(await adapter.feeTiers(i)));
  source.v3FeeTiers = after;
  fs.writeFileSync(file, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(JSON.stringify({ hash: receipt.hash, gasUsed: String(receipt.gasUsed), after }, null, 2));
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
