const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");
const hre = require("hardhat");

/**
 * Deploys AchArcNativeUsdcAdapter.
 *
 * Every target is read from the deployment records already on disk rather than from
 * the environment, because the adapter's whole safety story rests on those five
 * addresses being immutable and correct — retyping them into a .env is the one place
 * a wrong one could enter. The USDC address is the exception: it is the aggregator
 * record's own `nativeAsset`, checked here for 6 decimals before anything is spent.
 *
 *   npx hardhat run scripts/deploy-native-adapter.js --network arcMainnet
 */

const DEX_DIR = path.join(__dirname, "..", "..", "achswap-dex", "deployments");
const AGG_DIR = path.join(__dirname, "..", "deployments");

function readJson(file) {
  if (!fs.existsSync(file)) throw new Error(`Missing deployment record: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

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

  const agg = readJson(path.join(AGG_DIR, `${network}-aggregator-v3.json`));
  const v2 = readJson(path.join(DEX_DIR, `${network}-achswap-v2.json`));
  const v3 = readJson(path.join(DEX_DIR, `${network}-achswap-v3.json`));

  const targets = {
    usdc: agg.dependencies.nativeAsset,
    v2Router: v2.contracts.router02,
    v3SwapRouter: v3.contracts.router,
    v3PositionManager: v3.contracts.positionManager,
    aggregator: agg.contracts.executionRouter,
  };

  console.log(`Network:  ${network} (chain ${agg.chainId})`);
  console.log(`Deployer: ${deployer.address}`);
  for (const [name, address] of Object.entries(targets)) console.log(`  ${name.padEnd(18)} ${address}`);

  // Nothing is spent until every target is confirmed to exist and USDC really is the
  // 6-decimal dual interface. An adapter pointed at the wrong USDC would compute
  // `reserved` from a balance that never moves and refund the caller nothing.
  if (network !== "hardhat") {
    for (const [name, address] of Object.entries(targets)) {
      if (!address) throw new Error(`${name} is missing from the deployment records`);
      if ((await hre.ethers.provider.getCode(address)) === "0x") {
        throw new Error(`${name} has no contract code at ${address}`);
      }
    }
    const usdc = new hre.ethers.Contract(
      targets.usdc, ["function decimals() view returns (uint8)"], hre.ethers.provider,
    );
    const decimals = Number(await usdc.decimals());
    if (decimals !== 6) throw new Error(`USDC must expose 6 decimals, got ${decimals}`);
    if (agg.dependencies.nativeScale !== 1e12) {
      throw new Error(`This adapter hardcodes SCALE=1e12; the record says ${agg.dependencies.nativeScale}`);
    }
  }

  const factory = await hre.ethers.getContractFactory("AchArcNativeUsdcAdapter");
  const adapter = await factory.deploy(
    targets.usdc, targets.v2Router, targets.v3SwapRouter, targets.v3PositionManager, targets.aggregator,
  );
  await adapter.waitForDeployment();

  const address = await adapter.getAddress();
  const receipt = await adapter.deploymentTransaction().wait();
  const runtimeCode = await hre.ethers.provider.getCode(address);
  const gasPrice = receipt.gasPrice ?? 0n;

  console.log(`\nAchArcNativeUsdcAdapter: ${address}`);
  console.log(`  gas used: ${receipt.gasUsed}  cost: ${hre.ethers.formatEther(receipt.gasUsed * gasPrice)} USDC`);

  // Read every immutable back off-chain before writing the record. A constructor
  // argument in the wrong position would still deploy.
  const onChain = {
    usdc: await adapter.usdc(),
    v2Router: await adapter.v2Router(),
    v3SwapRouter: await adapter.v3SwapRouter(),
    v3PositionManager: await adapter.v3PositionManager(),
    aggregator: await adapter.aggregator(),
  };
  for (const [name, expected] of Object.entries(targets)) {
    if (onChain[name].toLowerCase() !== expected.toLowerCase()) {
      throw new Error(`${name} reads back as ${onChain[name]}, expected ${expected}`);
    }
  }
  if ((await adapter.SCALE()) !== 1000000000000n) throw new Error("SCALE is not 1e12");
  console.log("  all five targets verified on chain");

  const compiler = hre.config.solidity.compilers?.[0] ?? hre.config.solidity;

  const record = {
    schemaVersion: 1,
    project: "achswap-arc-native-adapter",
    network,
    chainId: agg.chainId,
    deployer: deployer.address,
    contracts: { arcNativeUsdcAdapter: address },
    dependencies: targets,
    scale: "1000000000000",
    // Hardhat normalises `solidity` into a compilers array, so the settings do not
    // live where they are written in the config.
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

  const outputPath = path.join(AGG_DIR, `${network}-arc-native-adapter.json`);
  fs.mkdirSync(AGG_DIR, { recursive: true });
  fs.writeFileSync(outputPath, `${JSON.stringify(record, null, 2)}\n`);
  console.log(`\nWrote ${outputPath}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
