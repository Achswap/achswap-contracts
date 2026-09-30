const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Small live swap forced through the UnitFlow V3 adapter (slot 11, mask 2048).
 * Quotes with quoteWithOptions(mask=2048) so no other source can contribute,
 * simulates, then broadcasts only with LIVE=true.
 */
const NATIVE = hre.ethers.ZeroAddress;
const NATIVE_SCALE = 10n ** 12n;
const UNITFLOW_MASK = 2048n;
const EXPECTED_ADAPTER_IDX = 11;

function loadDeployment() {
  const file = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function boolEnv(name) {
  return /^(1|true|yes)$/i.test(process.env[name] || "");
}

async function main() {
  const deployment = loadDeployment();
  const [signer] = await hre.ethers.getSigners();
  const engine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const router = await hre.ethers.getContractAt("AchExecutionRouter", deployment.contracts.executionRouter);
  const feeController = await hre.ethers.getContractAt("AchFeeController", deployment.contracts.feeController);

  const tokenOut = hre.ethers.getAddress(
    process.env.SMOKE_TOKEN || "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1", // EURC
  );
  const amountIn = hre.ethers.parseEther(process.env.SMOKE_AMOUNT || "0.01");
  const slippageBps = BigInt(process.env.SMOKE_SLIPPAGE_BPS || "100");
  const token = new hre.ethers.Contract(
    tokenOut,
    ["function balanceOf(address) view returns (uint256)", "function decimals() view returns (uint8)", "function symbol() view returns (string)"],
    hre.ethers.provider,
  );
  const [symbol, decimals] = [await token.symbol(), Number(await token.decimals())];
  if (amountIn % NATIVE_SCALE !== 0n) throw new Error("amountIn must be a whole 6-decimal unit");

  const [grossOut, routeData] = await engine.quoteWithOptions.staticCall(
    NATIVE, tokenOut, amountIn, UNITFLOW_MASK, 1,
  );
  if (grossOut === 0n) throw new Error("UnitFlow quotes zero on this pair (no liquidity yet)");
  const segments = await router.decodeRoute(routeData);
  for (const s of segments) {
    if (BigInt(s.adapterIdx) !== BigInt(EXPECTED_ADAPTER_IDX)) {
      throw new Error(`Route uses adapter ${s.adapterIdx}, expected UnitFlow slot 11`);
    }
  }

  const feeBps = BigInt(await feeController.feeBps());
  const netOut = grossOut - (grossOut * feeBps) / 10000n;
  const amountOutMin = (netOut * (10000n - slippageBps)) / 10000n;
  console.log(`UnitFlow-only route: ${hre.ethers.formatEther(amountIn)} USDC -> `
    + `${hre.ethers.formatUnits(grossOut, decimals)} ${symbol} gross, min ${hre.ethers.formatUnits(amountOutMin, decimals)}`);

  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600);
  const args = [NATIVE, tokenOut, amountIn, amountOutMin, signer.address,
    hre.ethers.ZeroAddress, routeData, UNITFLOW_MASK, Number(feeBps), deadline];
  const simulated = await router.swapWithSourceMaskAndMaxFee.staticCall(...args, { value: amountIn });
  console.log(`Simulation OK: would receive ${hre.ethers.formatUnits(simulated, decimals)} ${symbol}`);
  if (!boolEnv("LIVE")) {
    console.log("Simulation only. Re-run with LIVE=true to broadcast.");
    return;
  }
  const tokenBefore = await token.balanceOf(signer.address);
  const tx = await router.swapWithSourceMaskAndMaxFee(...args, { value: amountIn });
  console.log(`Broadcasting... tx ${tx.hash}`);
  const receipt = await tx.wait();
  console.log(`Mined in block ${receipt.blockNumber}, gas used ${receipt.gasUsed}`);
  const received = (await token.balanceOf(signer.address)) - tokenBefore;
  console.log(`${symbol} received: ${hre.ethers.formatUnits(received, decimals)}`);
  if (received < amountOutMin) throw new Error("received less than amountOutMin");
  console.log("UnitFlow-only aggregator swap confirmed.");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
