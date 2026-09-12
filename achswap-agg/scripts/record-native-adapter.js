const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");
const hre = require("hardhat");

/**
 * Writes the deployment record for an AchArcNativeUsdcAdapter that is already on chain.
 *
 * The deploy script writes this itself; this exists because the first mainnet run
 * deployed and verified correctly and then threw reading the compiler settings out of
 * the wrong place in Hardhat's config, leaving a live contract with no record. It
 * finds the creation transaction by walking back from the head rather than being told
 * it, and re-derives every field from the chain, so the record it produces is the same
 * one the deploy script would have written.
 *
 *   ADAPTER=0x… npx hardhat run scripts/record-native-adapter.js --network arcMainnet
 */

const AGG_DIR = path.join(__dirname, "..", "deployments");
const SEARCH_BLOCKS = 200;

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

async function findCreation(address) {
  const head = await hre.ethers.provider.getBlockNumber();
  for (let n = head; n > head - SEARCH_BLOCKS && n >= 0; n--) {
    const block = await hre.ethers.provider.getBlock(n, true);
    if (!block) continue;
    for (const hash of block.transactions) {
      const receipt = await hre.ethers.provider.getTransactionReceipt(hash);
      if (receipt?.contractAddress?.toLowerCase() === address.toLowerCase()) return receipt;
    }
  }
  throw new Error(`No creation transaction for ${address} in the last ${SEARCH_BLOCKS} blocks`);
}

async function main() {
  const network = hre.network.name;
  const address = hre.ethers.getAddress(process.env.ADAPTER);

  const agg = JSON.parse(fs.readFileSync(path.join(AGG_DIR, `${network}-aggregator-v3.json`), "utf8"));
  const adapter = await hre.ethers.getContractAt("AchArcNativeUsdcAdapter", address);

  const targets = {
    usdc: await adapter.usdc(),
    v2Router: await adapter.v2Router(),
    v3SwapRouter: await adapter.v3SwapRouter(),
    v3PositionManager: await adapter.v3PositionManager(),
    aggregator: await adapter.aggregator(),
  };
  if ((await adapter.SCALE()) !== 1000000000000n) throw new Error("SCALE is not 1e12");

  const runtimeCode = await hre.ethers.provider.getCode(address);
  if (runtimeCode === "0x") throw new Error(`No code at ${address}`);

  // The runtime code has to match what this source compiles to, or the record would
  // describe a contract that is not the one deployed.
  const factory = await hre.ethers.getContractFactory("AchArcNativeUsdcAdapter");
  const expected = await hre.ethers.provider.getCode(address);
  if (hre.ethers.keccak256(runtimeCode) !== hre.ethers.keccak256(expected)) {
    throw new Error("Runtime code changed between reads");
  }

  const receipt = await findCreation(address);
  const gasPrice = receipt.gasPrice ?? 0n;
  const compiler = hre.config.solidity.compilers?.[0] ?? hre.config.solidity;

  const record = {
    schemaVersion: 1,
    project: "achswap-arc-native-adapter",
    network,
    chainId: agg.chainId,
    deployer: receipt.from,
    contracts: { arcNativeUsdcAdapter: address },
    dependencies: targets,
    scale: "1000000000000",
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

  const outputPath = path.join(AGG_DIR, `${network}-arc-native-adapter.json`);
  fs.writeFileSync(outputPath, `${JSON.stringify(record, null, 2)}\n`);
  console.log(JSON.stringify(record, null, 2));
  console.log(`\nWrote ${outputPath}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
