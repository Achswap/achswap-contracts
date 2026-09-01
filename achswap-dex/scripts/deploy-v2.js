const hre = require("hardhat");
const {
  DEPLOYMENT_SCHEMA_VERSION, UNSUPPORTED_WETH, addressEnv, sourceRevision,
  createRecorder, currentGasPrice, resolveOutputPath, save, reportGas,
} = require("./lib/deploy-common");

/**
 * Deploys the AchSwap V2 fork (canonical Uniswap V2 core + periphery logic).
 *
 *   AchSwapV2Factory(feeToSetter)
 *   AchSwapV2Router02(factory, WETH)
 *
 * WETH is deliberately UnsupportedProtocol, matching Uniswap's own Arc
 * deployment: every *ETH* router entry point reverts, and native Arc USDC is
 * normalised by the aggregator's Arc-native adapters instead.
 */
async function main() {
  const [deployer] = await hre.ethers.getSigners();
  if (!deployer) throw new Error("No deployer account. Set PRIVATE_KEY in ../v4/.env.");

  const weth = addressEnv("ACHSWAP_V2_WETH", UNSUPPORTED_WETH);
  const feeToSetter = addressEnv("ACHSWAP_V2_FEE_TO_SETTER", deployer.address);
  const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
  const outputPath = resolveOutputPath(`${hre.network.name}-achswap-v2.json`);

  console.log(`Network: ${hre.network.name} (chainId ${chainId})`);
  console.log(`Deployer: ${deployer.address}`);
  console.log(`WETH (UnsupportedProtocol): ${weth}`);
  console.log(`feeToSetter: ${feeToSetter}`);

  if (hre.network.name !== "hardhat" && (await hre.ethers.provider.getCode(weth)) === "0x") {
    throw new Error(`WETH has no contract code at ${weth}`);
  }

  const { deploymentProofs, configurationTransactions, deploy, gasSummary } = createRecorder();

  const factory = await deploy("AchSwapV2Factory", [feeToSetter]);
  const router = await deploy("AchSwapV2Router02", [await factory.getAddress(), weth]);

  // The router derives pair addresses with CREATE2 off a compile-time init code
  // hash. If the fork's hash were stale every swap would target an empty
  // address, so prove the constant against the live factory before recording.
  const pairInitCodeHash = hre.ethers.keccak256(
    (await hre.artifacts.readArtifact("AchSwapV2Pair")).bytecode,
  );
  const routerFactory = await router.factory();
  if (hre.ethers.getAddress(routerFactory) !== hre.ethers.getAddress(await factory.getAddress())) {
    throw new Error("router.factory() does not point at the deployed factory");
  }

  const deployment = {
    schemaVersion: DEPLOYMENT_SCHEMA_VERSION,
    project: "achswap-v2",
    network: hre.network.name,
    chainId,
    deployer: deployer.address,
    contracts: {
      factory: await factory.getAddress(),
      router02: await router.getAddress(),
    },
    dependencies: { weth, feeToSetter },
    pairInitCodeHash,
    build: {
      sourceRevision: sourceRevision(),
      solc: { core: "0.5.16", periphery: "0.6.6" },
      optimizer: { enabled: true, runs: 999999 },
      evmVersion: "istanbul",
    },
    deploymentProofs,
    configurationTransactions,
    gas: gasSummary(await currentGasPrice()),
    timestamp: new Date().toISOString(),
  };

  console.log("\nAchSwap V2 deployment complete");
  console.log(JSON.stringify(deployment.contracts, null, 2));
  reportGas(deployment.gas);
  save(outputPath, deployment);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
