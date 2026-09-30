const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;
const TOKENS = {
  ACHS: "0x45Bb5425f293bdd209c894364C462421FF5FfA48",
};

function readDeployment() {
  const deploymentPath = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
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
  if (deployment.schemaVersion !== 3 || deployment.contractsRelease !== "2026-07-production-aggregator-v3") {
    throw new Error("Deployment file is not aggregator v3");
  }
  const network = await hre.ethers.provider.getNetwork();
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId mismatch");
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const router = await hre.ethers.getContractAt("AchExecutionRouter", deployment.contracts.executionRouter);

  const tokenIn = (process.env.TOKEN_IN || "native").toLowerCase() === "native"
    ? ZERO
    : hre.ethers.getAddress(process.env.TOKEN_IN);
  const tokenOut = (process.env.TOKEN_OUT || TOKENS.ACHS).toLowerCase() === "native"
    ? ZERO
    : hre.ethers.getAddress(process.env.TOKEN_OUT || TOKENS.ACHS);
  const amountIn = BigInt(process.env.AMOUNT_IN || hre.ethers.parseUnits("0.01", 18));
  const adapterCount = Number(await quoteEngine.adapterCount());
  const defaultMask = (1n << BigInt(adapterCount)) - 1n;
  const sourceMask = BigInt(process.env.SOURCE_MASK || defaultMask);
  const maxSplits = Number(process.env.MAX_SPLITS || Math.min(3, adapterCount));
  const result = await quote("Configured route", quoteEngine, tokenIn, tokenOut, amountIn, sourceMask, maxSplits);
  const slippageBps = Number(process.env.SLIPPAGE_BPS || "50");
  if (!Number.isSafeInteger(slippageBps) || slippageBps < 0 || slippageBps >= 10000) {
    throw new Error("SLIPPAGE_BPS must be an integer from 0 through 9999");
  }
  const amountOutMin = result.net * BigInt(10000 - slippageBps) / 10000n;
  const deadline = BigInt((await hre.ethers.provider.getBlock("latest")).timestamp + 1800);
  const feeBps = await router.protocolFeeBps();

  const args = [
    tokenIn,
    tokenOut,
    amountIn,
    amountOutMin,
    deployer.address,
    ZERO,
    result.routeData,
    sourceMask,
    feeBps,
    deadline,
  ];
  const overrides = tokenIn === ZERO ? { value: amountIn } : {};
  const simulatedOut = await router.swapWithSourceMaskAndMaxFee.staticCall(...args, overrides);
  console.log(`Static execution passed: netOut=${simulatedOut}`);

  if (/^(1|true|yes)$/i.test(process.env.EXECUTE_LIVE || "")) {
    if (process.env.LIVE_SWAP_CONFIRM !== "EXECUTE_TEST_SWAP") {
      throw new Error("Set LIVE_SWAP_CONFIRM=EXECUTE_TEST_SWAP to broadcast the reviewed smoke swap");
    }
    if (tokenIn !== ZERO) throw new Error("Live ERC20 smoke requires a separate approval; use native input or pre-approve manually");
    const tx = await router.swapWithSourceMaskAndMaxFee(...args, overrides);
    const receipt = await tx.wait();
    console.log(`Live swap passed: tx=${receipt.hash} block=${receipt.blockNumber}`);
  }

  console.log("Route smoke passed");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
