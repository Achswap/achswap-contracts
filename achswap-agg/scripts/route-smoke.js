const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;
const TOKENS = {
  ACHS: "0x45Bb5425f293bdd209c894364C462421FF5FfA48",
  EURC: "0x89B50855Aa3bE2F677cD6303Cec089B5F319D72a",
};

function readDeployment() {
  const deploymentPath = process.env.DEPLOYMENT_FILE || path.join(__dirname, "..", "deployments", `${hre.network.name}.json`);
  if (!fs.existsSync(deploymentPath)) throw new Error(`Deployment file not found: ${deploymentPath}`);
  return JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
}

async function quote(label, quoteEngine, tokenIn, tokenOut, amountIn, sourceMask, maxSplits) {
  const [gross, net, routeData] = await quoteEngine.quoteNetWithOptions.staticCall(
    tokenIn,
    tokenOut,
    amountIn,
    sourceMask,
    maxSplits,
  );
  console.log(`${label}: gross=${gross} net=${net} routeBytes=${(routeData.length - 2) / 2}`);
  if (gross === 0n || routeData === "0x") throw new Error(`${label} returned no route`);
  return { gross, net, routeData };
}

async function main() {
  const [deployer] = await hre.ethers.getSigners();
  const deployment = readDeployment();
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const router = await hre.ethers.getContractAt("AchExecutionRouter", deployment.contracts.executionRouter);

  const nativeAmount = hre.ethers.parseUnits("0.01", 18);
  const eurcAmount = hre.ethers.parseUnits("1", 6);

  const nativeV4 = await quote("V4 native->ACHS", quoteEngine, ZERO, TOKENS.ACHS, nativeAmount, 4n, 1);
  await router.swapWithSourceMask.staticCall(
    ZERO,
    TOKENS.ACHS,
    nativeAmount,
    nativeV4.net * 9950n / 10000n,
    deployer.address,
    ZERO,
    nativeV4.routeData,
    4n,
    9999999999n,
    { value: nativeAmount },
  );
  console.log("V4 native->ACHS static execution passed");

  await quote("V4 EURC->ACHS", quoteEngine, TOKENS.EURC, TOKENS.ACHS, eurcAmount, 4n, 1);
  await quote("All sources native->ACHS", quoteEngine, ZERO, TOKENS.ACHS, nativeAmount, 7n, 3);

  console.log("Route smoke passed");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
