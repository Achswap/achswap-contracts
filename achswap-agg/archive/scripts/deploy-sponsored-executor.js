/**
 * Deploy + configure AchSponsoredExecutor (gasless sponsorship only).
 *
 * Scope: this script touches NOTHING except the new executor deployment and
 * its own whitelist configuration. It never calls the aggregator, quote
 * engine, adapters, vault, or fee controller.
 *
 * Addresses default to the operator-supplied mainnet set; every one can be
 * overridden via env. Permit2 default matches deployments/ + .env.
 *
 *   PERMIT2=0x... (default 0x000000000022D473030F116dDEE9F6B43aC78BA3)
 *   TOKENS=addr1,addr2,... (default EURC,cirBTC,USDC_NATIVE,0x0)
 *   TARGETS=addr1,addr2,... (default the two supplied contracts)
 *   SPENDERS=addr1,addr2,... (default the two supplied contracts)
 *   RELAYERS=addr1,... (default the supplied sponsor wallet)
 *
 * Dry run (default): prints the full plan + gas estimate, sends nothing.
 *   npx hardhat run scripts/deploy-sponsored-executor.js --network arcMainnet
 * Live (broadcasts deploy + all config, writes deployment record):
 *   LIVE=YES npx hardhat run scripts/deploy-sponsored-executor.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";

const DEFAULTS = {
  permit2: "0x000000000022D473030F116dDEE9F6B43aC78BA3",
  // Current production lists (mirrors on-chain). Raw native (address 0) is
  // deliberately NOT sponsored: inputs are USDC/EURC/cirBTC only.
  tokens: [
    "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1", // EURC (real, 6 dec)
    "0x171A4217b86A807A64eB94757Db6849fb4bDbAA0", // cirBTC (real, 8 dec)
    USDC_NATIVE, // Arc native-USDC input path (6-dec amount -> 18-dec value)
  ],
  targets: [
    "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5", // KyberSwap router
    "0xA4072583658Fae592A3506A42431cb6316a8d40b", // LI.FI execution contract
    "0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA", // AchSwap execution router
  ],
  spenders: [
    "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5",
    "0xA4072583658Fae592A3506A42431cb6316a8d40b",
    "0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA",
  ],
  relayers: [
    "0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC", // sponsor wallet
    "0x6e0df2d65d309b55B217B5237657302386E75584", // relay service key
  ],
};

function list(env, fallback) {
  if (!process.env[env]) return fallback;
  return process.env[env].split(",").map((s) => hre.ethers.getAddress(s.trim())).filter(Boolean);
}

async function main() {
  const live = process.env.LIVE === "YES";
  const [deployer] = await hre.ethers.getSigners();
  const net = await hre.ethers.provider.getNetwork();
  const cfg = {
    permit2: hre.ethers.getAddress(process.env.PERMIT2 || DEFAULTS.permit2),
    tokens: list("TOKENS", DEFAULTS.tokens),
    targets: list("TARGETS", DEFAULTS.targets),
    spenders: list("SPENDERS", DEFAULTS.spenders),
    relayers: list("RELAYERS", DEFAULTS.relayers),
  };

  console.log(`network=${hre.network.name} chainId=${net.chainId} deployer=${deployer.address} live=${live}`);
  const p2code = await hre.ethers.provider.getCode(cfg.permit2);
  if (p2code === "0x") throw new Error(`Permit2 has no code at ${cfg.permit2} on this network`);
  for (const t of cfg.targets) {
    if ((await hre.ethers.provider.getCode(t)) === "0x") throw new Error(`Target has no code: ${t}`);
  }
  console.log("config:", JSON.stringify(cfg, null, 2));

  const factory = await hre.ethers.getContractFactory("AchSponsoredExecutor");
  const unsigned = await factory.getDeployTransaction(cfg.permit2);
  const gasEst = await hre.ethers.provider.estimateGas({ ...unsigned, from: deployer.address });
  const fee = await hre.ethers.provider.getFeeData();
  console.log(`deploy gas estimate: ${gasEst} @ ${fee.gasPrice} = ${hre.ethers.formatUnits(gasEst * fee.gasPrice, 18)} native`);
  const bal = await hre.ethers.provider.getBalance(deployer.address);
  console.log(`deployer balance: ${hre.ethers.formatUnits(bal, 18)} native`);
  if (!live) {
    console.log("DRY RUN: set LIVE=YES to broadcast. Nothing sent.");
    return;
  }

  const exec = await factory.deploy(cfg.permit2);
  await exec.waitForDeployment();
  const deployTx = exec.deploymentTransaction();
  const deployRc = await deployTx.wait();
  console.log(`deployed AchSponsoredExecutor at ${exec.target} tx=${deployRc.hash} block=${deployRc.blockNumber}`);
  const record = {
    network: hre.network.name,
    chainId: net.chainId.toString(),
    deployer: deployer.address,
    executor: exec.target,
    permit2: cfg.permit2,
    deployTx: deployRc.hash,
    deployBlock: deployRc.blockNumber,
    configTxs: [],
  };
  async function cfgCall(label, fn) {
    const tx = await fn();
    const rc = await tx.wait();
    console.log(`${label}: ${rc.hash}`);
    record.configTxs.push({ label, hash: rc.hash, block: rc.blockNumber });
  }
  for (const t of cfg.tokens) await cfgCall(`addGaslessToken(${t})`, () => exec.addGaslessToken(t));
  for (const t of cfg.targets) await cfgCall(`addTarget(${t})`, () => exec.addTarget(t));
  for (const s of cfg.spenders) await cfgCall(`addApprovalTarget(${s})`, () => exec.addApprovalTarget(s));
  for (const r of cfg.relayers) await cfgCall(`addRelayer(${r})`, () => exec.addRelayer(r));

  const [o, paused, enf, toks, tgts, spds, rels] = await Promise.all([
    exec.owner(), exec.paused(), exec.relayerEnforcement(),
    exec.getGaslessTokens(), exec.getExecutionTargets(),
    exec.getApprovalTargets(), exec.getRelayers(),
  ]);
  console.log(JSON.stringify({ owner: o, paused, relayerEnforcement: enf, toks, tgts, spds, rels }, null, 2));
  if (o !== deployer.address || paused !== false || enf !== true) throw new Error("post-deploy state mismatch");
  for (const t of cfg.tokens) if (!toks.includes(t)) throw new Error(`token missing: ${t}`);
  for (const t of cfg.targets) if (!tgts.includes(t)) throw new Error(`target missing: ${t}`);

  const outPath = path.join(__dirname, "..", "deployments", `${hre.network.name}-sponsored-executor.json`);
  fs.writeFileSync(outPath, JSON.stringify(record, null, 2) + "\n");
  console.log(`deployment record: ${outPath}`);
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
