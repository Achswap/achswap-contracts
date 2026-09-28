const hre = require("hardhat");
const {
  DEPLOYMENT_SCHEMA_VERSION, UNSUPPORTED_WETH, addressEnv, boolEnv, sourceRevision,
  createRecorder, currentGasPrice, resolveOutputPath, save, reportGas,
} = require("./lib/deploy-common");

/**
 * Deploys the AchSwap V3 fork (canonical Uniswap V3 core + periphery logic).
 *
 *   AchSwapV3Factory()
 *   AchSwapV3Router(factory, WETH9)          - exact-input/output swap router
 *   AchSwapV3QuoterV2(factory, WETH9)        - quoting lens for the aggregator
 *   NonfungiblePositionManager(factory, WETH9, tokenDescriptor)
 *
 * The factory constructor enables 500/3000/10000/100000. Uniswap's Arc
 * deployment also has the 100 tier, so it is enabled here to match. The live
 * factory was deployed before 100000 existed in the constructor; enable it
 * with scripts/enable-v3-fee-tier.js.
 *
 * The position descriptor is opt-in: it only renders tokenURI artwork, costs
 * several million gas (NFTDescriptor is a large linked library), and the Arc
 * deployment budget is small. With it off, NonfungiblePositionManager is
 * deployed with a zero descriptor and every function except tokenURI works.
 */
async function main() {
  const [deployer] = await hre.ethers.getSigners();
  if (!deployer) throw new Error("No deployer account. Set PRIVATE_KEY in ../v4/.env.");

  const weth = addressEnv("ACHSWAP_V3_WETH", UNSUPPORTED_WETH);
  const deployDescriptor = boolEnv("DEPLOY_POSITION_DESCRIPTOR", false);
  const extraFeeTiers = (process.env.ACHSWAP_V3_EXTRA_FEE_TIERS || "100:1,100000:2000")
    .split(",").map((s) => s.trim()).filter(Boolean)
    .map((entry) => {
      const [fee, tickSpacing] = entry.split(":").map(Number);
      if (!Number.isSafeInteger(fee) || !Number.isSafeInteger(tickSpacing) || fee <= 0 || tickSpacing <= 0) {
        throw new Error(`ACHSWAP_V3_EXTRA_FEE_TIERS entry is invalid: ${entry}`);
      }
      return { fee, tickSpacing };
    });

  const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
  const outputPath = resolveOutputPath(`${hre.network.name}-achswap-v3.json`);

  console.log(`Network: ${hre.network.name} (chainId ${chainId})`);
  console.log(`Deployer: ${deployer.address}`);
  console.log(`WETH9 (UnsupportedProtocol): ${weth}`);
  console.log(`Position descriptor: ${deployDescriptor ? "deploy" : "skipped (zero address)"}`);

  if (hre.network.name !== "hardhat" && (await hre.ethers.provider.getCode(weth)) === "0x") {
    throw new Error(`WETH9 has no contract code at ${weth}`);
  }

  const { deploymentProofs, configurationTransactions, deploy, waitTx, gasSummary } = createRecorder();

  const factory = await deploy("AchSwapV3Factory");
  const factoryAddress = await factory.getAddress();

  for (const { fee, tickSpacing } of extraFeeTiers) {
    await waitTx(factory.enableFeeAmount(fee, tickSpacing), `Factory.enableFeeAmount(${fee}, ${tickSpacing})`);
  }

  let tokenDescriptor = hre.ethers.ZeroAddress;
  if (deployDescriptor) {
    const nftDescriptor = await deploy("NFTDescriptor");
    const descriptor = await deploy(
      "NonfungibleTokenPositionDescriptor",
      [weth, hre.ethers.encodeBytes32String("USDC")],
      { libraries: { NFTDescriptor: await nftDescriptor.getAddress() } },
    );
    tokenDescriptor = await descriptor.getAddress();
  }

  const router = await deploy("AchSwapV3Router", [factoryAddress, weth]);
  const quoter = await deploy("AchSwapV3QuoterV2", [factoryAddress, weth]);
  const positionManager = await deploy("NonfungiblePositionManager", [factoryAddress, weth, tokenDescriptor]);

  // Every periphery contract resolves pools by CREATE2 from a compile-time
  // constant. Confirm the deployed router agrees with the factory it was given.
  if (hre.ethers.getAddress(await router.factory()) !== hre.ethers.getAddress(factoryAddress)) {
    throw new Error("router.factory() does not point at the deployed factory");
  }

  const poolInitCodeHash = hre.ethers.keccak256(
    (await hre.artifacts.readArtifact("AchSwapV3Pool")).bytecode,
  );

  const enabledTiers = {};
  for (const fee of [100, 500, 3000, 10000, 100000]) {
    enabledTiers[fee] = Number(await factory.feeAmountTickSpacing(fee));
  }

  const deployment = {
    schemaVersion: DEPLOYMENT_SCHEMA_VERSION,
    project: "achswap-v3",
    network: hre.network.name,
    chainId,
    deployer: deployer.address,
    contracts: {
      factory: factoryAddress,
      router: await router.getAddress(),
      quoterV2: await quoter.getAddress(),
      positionManager: await positionManager.getAddress(),
      tokenDescriptor: tokenDescriptor === hre.ethers.ZeroAddress ? null : tokenDescriptor,
    },
    dependencies: { weth },
    poolInitCodeHash,
    feeAmountTickSpacing: enabledTiers,
    routerModel: "legacy",
    build: {
      sourceRevision: sourceRevision(),
      solc: { core: "0.7.6", periphery: "0.7.6" },
      optimizer: { core: { enabled: true, runs: 800 }, periphery: { enabled: true, runs: 1000000 } },
      evmVersion: "istanbul",
    },
    deploymentProofs,
    configurationTransactions,
    gas: gasSummary(await currentGasPrice()),
    timestamp: new Date().toISOString(),
  };

  console.log("\nAchSwap V3 deployment complete");
  console.log(JSON.stringify(deployment.contracts, null, 2));
  console.log("Fee tiers (fee -> tickSpacing):", JSON.stringify(enabledTiers));
  reportGas(deployment.gas);
  save(outputPath, deployment);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
