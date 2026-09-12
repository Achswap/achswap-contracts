const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;
const TOKENS = {
  ACHS: "0x45Bb5425f293bdd209c894364C462421FF5FfA48",
  EURC: "0x89B50855Aa3bE2F677cD6303Cec089B5F319D72a",
  WUSDC: "0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA",
};

const V2_ROUTER_ABI = [
  "function getAmountsOut(uint256 amountIn,address[] path) view returns (uint256[] amounts)",
];

const V3_QUOTER_ABI = [
  "function quoteExactInputSingle((address tokenIn,address tokenOut,uint256 amountIn,uint24 fee,uint160 sqrtPriceLimitX96) params) returns (uint256 amountOut,uint160 sqrtPriceX96After,uint32 initializedTicksCrossed,uint256 gasEstimate)",
  "function quoteExactInput(bytes path,uint256 amountIn) returns (uint256 amountOut,uint160[] sqrtPriceX96AfterList,uint32[] initializedTicksCrossedList,uint256 gasEstimate)",
];

function readDeployment() {
  const deploymentPath = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  if (!fs.existsSync(deploymentPath)) throw new Error(`Deployment file not found: ${deploymentPath}`);
  return JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
}

function fmt(value, decimals = 18) {
  try {
    return hre.ethers.formatUnits(value, decimals);
  } catch {
    return String(value);
  }
}

function packV3Path(tokens, fees) {
  let packed = "0x" + tokens[0].slice(2);
  for (let i = 0; i < fees.length; i++) {
    packed += fees[i].toString(16).padStart(6, "0") + tokens[i + 1].slice(2);
  }
  return packed;
}

async function safe(label, fn, decimals = 18) {
  try {
    const value = await fn();
    console.log(`${label}: ${value} (${fmt(value, decimals)})`);
    return value;
  } catch (error) {
    const message = error?.shortMessage || error?.message || String(error);
    console.log(`${label}: ERROR ${message.split("\n")[0]}`);
    return 0n;
  }
}

async function quoteMask(quoteEngine, label, amountIn, sourceMask, maxSplits) {
  try {
    const [gross, net, routeData] = await quoteEngine.quoteNetWithOptions.staticCall(
      TOKENS.ACHS,
      ZERO,
      amountIn,
      sourceMask,
      maxSplits,
    );
    const routeBytes = routeData === "0x" ? 0 : (routeData.length - 2) / 2;
    console.log(`${label}: gross=${gross} (${fmt(gross)}) net=${net} (${fmt(net)}) routeBytes=${routeBytes}`);
    if (routeData !== "0x") {
      const [segments] = hre.ethers.AbiCoder.defaultAbiCoder().decode([
        "tuple(uint8 adapterIdx,uint16 bps,bytes data)[]",
      ], routeData);
      console.log(`  segments=${segments.map((s) => `${s.adapterIdx}:${s.bps}`).join(",")}`);
    }
    return gross;
  } catch (error) {
    const message = error?.shortMessage || error?.message || String(error);
    console.log(`${label}: ERROR ${message.split("\n")[0]}`);
    return 0n;
  }
}

async function main() {
  const deployment = readDeployment();
  const c = deployment.contracts;
  const d = deployment.dependencies;
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", c.quoteEngine);
  const v2Adapter = await hre.ethers.getContractAt("AchV2Adapter", c.v2Adapter);
  const v3Adapter = await hre.ethers.getContractAt("AchV3Adapter", c.v3Adapter);
  const v4Adapter = await hre.ethers.getContractAt("AchV4Adapter", c.v4Adapter);
  const v2Router = new hre.ethers.Contract(d.v2Router, V2_ROUTER_ABI, hre.ethers.provider);
  const v3Quoter = new hre.ethers.Contract(d.v3Quoter, V3_QUOTER_ABI, hre.ethers.provider);
  const feeTiers = [100, 500, 3000, 10000, 100000];

  const amounts = (process.env.AMOUNTS || "1,10,42,100,1000,1000000,2343546789")
    .split(",")
    .map((amount) => amount.trim())
    .filter(Boolean)
    .map((amount) => hre.ethers.parseUnits(amount, 18));

  for (const amountIn of amounts) {
    console.log(`\n=== ACHS -> native USDC amount ${fmt(amountIn)} ACHS ===`);
    await quoteMask(quoteEngine, "Aggregator V2", amountIn, 1n, 1);
    await quoteMask(quoteEngine, "Aggregator V3", amountIn, 2n, 1);
    await quoteMask(quoteEngine, "Aggregator V4", amountIn, 4n, 1);
    await quoteMask(quoteEngine, "Aggregator all", amountIn, 7n, 3);
    await quoteMask(quoteEngine, "Aggregator all maxSplits=2", amountIn, 7n, 2);
    await quoteMask(quoteEngine, "Aggregator all maxSplits=1", amountIn, 7n, 1);

    await safe("V2Adapter.quote", async () => (await v2Adapter.quote.staticCall(TOKENS.ACHS, ZERO, amountIn))[0]);
    await safe("V3Adapter.quote", async () => (await v3Adapter.quote.staticCall(TOKENS.ACHS, ZERO, amountIn))[0]);
    await safe("V4Adapter.quote", async () => (await v4Adapter.quote.staticCall(TOKENS.ACHS, ZERO, amountIn))[0]);
    await safe("Direct V2 ACHS->WUSDC", async () => {
      const amountsOut = await v2Router.getAmountsOut(amountIn, [TOKENS.ACHS, TOKENS.WUSDC]);
      return amountsOut[amountsOut.length - 1];
    });
    await safe("Direct V2 ACHS->EURC->WUSDC", async () => {
      const amountsOut = await v2Router.getAmountsOut(amountIn, [TOKENS.ACHS, TOKENS.EURC, TOKENS.WUSDC]);
      return amountsOut[amountsOut.length - 1];
    });

    let bestV3 = 0n;
    for (const fee of feeTiers) {
      const out = await safe(`Direct V3 ACHS->WUSDC fee ${fee}`, async () => {
        const result = await v3Quoter.quoteExactInputSingle.staticCall({
          tokenIn: TOKENS.ACHS,
          tokenOut: TOKENS.WUSDC,
          amountIn,
          fee,
          sqrtPriceLimitX96: 0n,
        });
        return result[0];
      });
      if (out > bestV3) bestV3 = out;
    }
    for (const fee1 of feeTiers) {
      for (const fee2 of feeTiers) {
        const out = await safe(`Direct V3 ACHS->EURC->WUSDC fees ${fee1}/${fee2}`, async () => {
          const result = await v3Quoter.quoteExactInput.staticCall(
            packV3Path([TOKENS.ACHS, TOKENS.EURC, TOKENS.WUSDC], [fee1, fee2]),
            amountIn,
          );
          return result[0];
        });
        if (out > bestV3) bestV3 = out;
      }
    }
    console.log(`Best direct V3 checked: ${bestV3} (${fmt(bestV3)})`);
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
