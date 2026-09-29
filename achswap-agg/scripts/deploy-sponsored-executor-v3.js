/**
 * Deploy + configure AchSponsoredExecutorV3 (one-signature Permit2 witness).
 *
 * Touches nothing but the new executor and its own allowlists.
 * Every list can be overridden via env (comma-separated addresses):
 *   PERMIT2   (default canonical 0x000000000022D473030F116dDEE9F6B43aC78BA3)
 *   INPUTS    input tokens   (default EURC, cirBTC, USDC 0x3600)
 *   OUTPUTS   output tokens  (default native USDC as 0x0, EURC, cirBTC, WETH, XAUM)
 *   TARGETS   execution targets (default Kyber, LI.FI, AchSwap router)
 *   SPENDERS  approval targets  (default same three)
 *   RELAYERS  relayer wallets   (default the two v2 relayers)
 *   NEW_OWNER optional Safe to transfer ownership to after configuration
 *
 * USDC as an OUTPUT is address(0) (native, measured at 18 decimals). The
 * contract refuses 0x3600 as an output; the frontend maps it.
 *
 * Dry run (default): prints plan + gas estimate, sends nothing.
 *   npx hardhat run scripts/deploy-sponsored-executor-v3.js --network arcMainnet
 * Fork rehearsal (ephemeral, nothing leaves the machine):
 *   FORK_ARC=1 ARC_RPC_URL=https://rpc.mainnet.arc.io LIVE=YES \
 *     npx hardhat run scripts/deploy-sponsored-executor-v3.js
 * Live (broadcasts deploy + all config, writes deployment record):
 *   LIVE=YES npx hardhat run scripts/deploy-sponsored-executor-v3.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const EURC = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";
const CIRBTC = "0x171A4217b86A807A64eB94757Db6849fb4bDbAA0";
const WETH = "0x128cC466B61f542da60c70e3aA11c10e19B84EDB";
const XAUM = "0x178b01f61CBeA1D2a5581Fe1621Be607835EC349";
const KYBER = "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5";
const LIFI = "0xA4072583658Fae592A3506A42431cb6316a8d40b";
const ACH_ROUTER = "0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA";

const DEFAULTS = {
  permit2: "0x000000000022D473030F116dDEE9F6B43aC78BA3",
  inputs: [EURC, CIRBTC, USDC_NATIVE],
  outputs: [ZERO, EURC, CIRBTC, WETH, XAUM],
  targets: [KYBER, LIFI, ACH_ROUTER],
  spenders: [KYBER, LIFI, ACH_ROUTER],
  relayers: [
    "0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC", // sponsor wallet
    "0x6e0df2d65d309b55B217B5237657302386E75584", // relay service key
  ],
};

function list(env, fallback) {
  if (!process.env[env]) return fallback;
  return process.env[env].split(",").map((s) => s.trim()).filter(Boolean).map((s) => hre.ethers.getAddress(s));
}

async function main() {
  const live = process.env.LIVE === "YES";
  const [deployer] = await hre.ethers.getSigners();
  const net = await hre.ethers.provider.getNetwork();
  const cfg = {
    permit2: hre.ethers.getAddress(process.env.PERMIT2 || DEFAULTS.permit2),
    inputs: list("INPUTS", DEFAULTS.inputs),
    outputs: list("OUTPUTS", DEFAULTS.outputs),
    targets: list("TARGETS", DEFAULTS.targets),
    spenders: list("SPENDERS", DEFAULTS.spenders),
    relayers: list("RELAYERS", DEFAULTS.relayers),
    newOwner: process.env.NEW_OWNER ? hre.ethers.getAddress(process.env.NEW_OWNER) : null,
  };
  const isFork = hre.network.name === "hardhat";
  if (isFork) await hre.network.provider.send("evm_mine", []);

  console.log(`network=${hre.network.name} chainId=${net.chainId} deployer=${deployer.address} live=${live}`);
  if (net.chainId !== 5042n) throw new Error("expected Arc mainnet (5042) or an Arc fork");
  if ((await hre.ethers.provider.getCode(cfg.permit2)) === "0x") throw new Error(`Permit2 has no code at ${cfg.permit2}`);
  for (const a of [...cfg.targets, ...cfg.spenders]) {
    if ((await hre.ethers.provider.getCode(a)) === "0x") throw new Error(`target/spender has no code: ${a}`);
  }
  for (const t of [...cfg.inputs, ...cfg.outputs]) {
    if (t === ZERO || t === USDC_NATIVE) continue;
    if ((await hre.ethers.provider.getCode(t)) === "0x") throw new Error(`token has no code: ${t}`);
  }
  if (cfg.outputs.includes(USDC_NATIVE)) throw new Error("0x3600 is not a valid output; use 0x0 for native USDC");
  console.log("config:", JSON.stringify(cfg, null, 2));

  const factory = await hre.ethers.getContractFactory("AchSponsoredExecutorV3");
  const unsigned = await factory.getDeployTransaction(cfg.permit2);
  const gasEst = await hre.ethers.provider.estimateGas({ ...unsigned, from: deployer.address });
  const fee = await hre.ethers.provider.getFeeData();
  const price = fee.gasPrice ?? fee.maxFeePerGas ?? 0n;
  console.log(`deploy gas estimate: ${gasEst} (~${hre.ethers.formatUnits(gasEst * price, 18)} native)`);
  console.log(`deployer balance: ${hre.ethers.formatUnits(await hre.ethers.provider.getBalance(deployer.address), 18)} native`);
  if (!live) {
    console.log("DRY RUN: set LIVE=YES to broadcast. Nothing sent.");
    return;
  }

  const exec = await factory.deploy(cfg.permit2);
  await exec.waitForDeployment();
  const deployRc = await exec.deploymentTransaction().wait();
  console.log(`deployed AchSponsoredExecutorV3 at ${exec.target} tx=${deployRc.hash} block=${deployRc.blockNumber}`);
  const record = {
    network: hre.network.name,
    chainId: net.chainId.toString(),
    release: "sponsored-executor-v3-permit2-witness",
    deployer: deployer.address,
    executor: exec.target,
    permit2: cfg.permit2,
    witnessTypeString: await exec.WITNESS_TYPE_STRING(),
    deployTx: deployRc.hash,
    deployBlock: deployRc.blockNumber,
    configTxs: [],
  };
  async function cfgCall(label, fn) {
    const rc = await (await fn()).wait();
    console.log(`${label}: ${rc.hash}`);
    record.configTxs.push({ label, hash: rc.hash, block: rc.blockNumber });
  }
  for (const t of cfg.inputs) await cfgCall(`addInputToken(${t})`, () => exec.addInputToken(t));
  for (const t of cfg.outputs) await cfgCall(`addOutputToken(${t})`, () => exec.addOutputToken(t));
  for (const t of cfg.targets) await cfgCall(`addTarget(${t})`, () => exec.addTarget(t));
  for (const s of cfg.spenders) await cfgCall(`addApprovalTarget(${s})`, () => exec.addApprovalTarget(s));
  for (const r of cfg.relayers) await cfgCall(`addRelayer(${r})`, () => exec.addRelayer(r));

  const state = {
    owner: await exec.owner(),
    paused: await exec.paused(),
    relayerEnforcement: await exec.relayerEnforcement(),
    inputs: await exec.getInputTokens(),
    outputs: await exec.getOutputTokens(),
    targets: await exec.getExecutionTargets(),
    spenders: await exec.getApprovalTargets(),
    relayers: await exec.getRelayers(),
  };
  console.log(JSON.stringify(state, null, 2));
  if (state.owner !== deployer.address || state.paused || !state.relayerEnforcement) {
    throw new Error("post-deploy state mismatch");
  }
  for (const [name, want] of Object.entries({
    inputs: cfg.inputs, outputs: cfg.outputs, targets: cfg.targets, spenders: cfg.spenders, relayers: cfg.relayers,
  })) {
    for (const a of want) if (!state[name].includes(a)) throw new Error(`${name} missing ${a}`);
  }

  if (cfg.newOwner) {
    await cfgCall(`transferOwnership(${cfg.newOwner})`, () => exec.transferOwnership(cfg.newOwner));
    if ((await exec.owner()) !== cfg.newOwner) throw new Error("ownership transfer failed");
  }

  if (isFork) {
    console.log("FORK REHEARSAL: no record written.");
    return;
  }
  const outPath = path.join(__dirname, "..", "deployments", `${hre.network.name}-sponsored-executor-v3.json`);
  fs.writeFileSync(outPath, JSON.stringify(record, null, 2) + "\n");
  console.log(`deployment record: ${outPath}`);
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
