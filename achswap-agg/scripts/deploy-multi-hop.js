const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");
const hre = require("hardhat");

/**
 * Deploys AchMultiHopRouter.
 *
 * The execution router is read from the aggregator's own deployment record rather than
 * the environment: it is the single immutable this contract has, and the one address
 * that must not be mistyped. Nothing already deployed is modified — this contract
 * calls the live router through its ordinary public entry point.
 *
 *   npx hardhat run scripts/deploy-multi-hop.js --network arcMainnet
 */

const AGG_DIR = path.join(__dirname, "..", "deployments");

function sourceRevision() {
  const cwd = path.join(__dirname, "..", "..");
  try {
    return {
      commit: execFileSync("git", ["rev-parse", "HEAD"], { cwd, encoding: "utf8" }).trim(),
      dirty: execFileSync("git", ["status", "--porcelain"], { cwd, encoding: "utf8" }).trim().length > 0,
    };
  } catch {
    return { commit: null, dirty: null };
  }
}

async function main() {
  const network = hre.network.name;
  const [deployer] = await hre.ethers.getSigners();
  const agg = JSON.parse(fs.readFileSync(path.join(AGG_DIR, `${network}-aggregator-v3.json`), "utf8"));
  const executionRouter = agg.contracts.executionRouter;

  console.log(`Network:  ${network} (chain ${agg.chainId})`);
  console.log(`Deployer: ${deployer.address}`);
  console.log(`Execution router: ${executionRouter}`);

  if (network !== "hardhat") {
    if (!executionRouter) throw new Error("executionRouter missing from the deployment record");
    if ((await hre.ethers.provider.getCode(executionRouter)) === "0x") {
      throw new Error(`No contract code at ${executionRouter}`);
    }
    // The entry point this contract depends on must exist and be callable. A wrong
    // router would deploy fine and fail on every swap.
    const probe = new hre.ethers.Contract(executionRouter, [
      "function quoteEngine() view returns (address)",
      "function paused() view returns (bool)",
    ], hre.ethers.provider);
    console.log(`  quoteEngine: ${await probe.quoteEngine()}  paused: ${await probe.paused()}`);
  }

  const factory = await hre.ethers.getContractFactory("AchMultiHopRouter");
  const hop = await factory.deploy(executionRouter);
  await hop.waitForDeployment();

  const address = await hop.getAddress();
  const receipt = await hop.deploymentTransaction().wait();
  const runtimeCode = await hre.ethers.provider.getCode(address);
  const gasPrice = receipt.gasPrice ?? 0n;

  console.log(`\nAchMultiHopRouter: ${address}`);
  console.log(`  gas used: ${receipt.gasUsed}  cost: ${hre.ethers.formatEther(receipt.gasUsed * gasPrice)} USDC`);

  const onChain = await hop.executionRouter();
  if (onChain.toLowerCase() !== executionRouter.toLowerCase()) {
    throw new Error(`executionRouter reads back as ${onChain}`);
  }
  if ((await hop.MAX_LEGS()) !== 3n) throw new Error("MAX_LEGS is not 3");
  console.log("  execution router verified on chain");

  const compiler = hre.config.solidity.compilers?.[0] ?? hre.config.solidity;
  const record = {
    schemaVersion: 1,
    project: "achswap-multi-hop-router",
    network,
    chainId: agg.chainId,
    deployer: deployer.address,
    contracts: { multiHopRouter: address },
    dependencies: { executionRouter },
    maxLegs: 3,
    feeModel: "one protocol fee per leg",
    build: {
      sourceRevision: sourceRevision(),
      solc: compiler.version,
      optimizer: compiler.settings?.optimizer ?? null,
      evmVersion: compiler.settings?.evmVersion ?? null,
      viaIR: compiler.settings?.viaIR ?? null,
    },
    deploymentProof: {
      transactionHash: receipt.hash,
      blockNumber: receipt.blockNumber,
      gasUsed: receipt.gasUsed.toString(),
      gasPriceWei: gasPrice.toString(),
      costNative: hre.ethers.formatEther(receipt.gasUsed * gasPrice),
      creationBytecodeHash: hre.ethers.keccak256(factory.bytecode),
      runtimeCodeHash: hre.ethers.keccak256(runtimeCode),
      runtimeCodeBytes: (runtimeCode.length - 2) / 2,
    },
  };

  if (network === "hardhat") {
    console.log(JSON.stringify(record, null, 2));
    return;
  }

  const outputPath = path.join(AGG_DIR, `${network}-multi-hop-router.json`);
  fs.writeFileSync(outputPath, `${JSON.stringify(record, null, 2)}\n`);
  console.log(`\nWrote ${outputPath}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
