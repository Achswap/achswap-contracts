const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * End-to-end proof of the Arc one-transaction native-USDC path.
 *
 *   user --msg.value (native USDC, 18 dec)--> AchExecutionRouter
 *        --> Arc-native adapter converts 1:1e12 to the 0x3600 ERC20 balance
 *        --> unmodified Uniswap/AchSwap router
 *        --> tokenOut delivered straight to the recipient
 *
 * No approve, no wrapper, no second transaction. Every run simulates with
 * staticCall first and only broadcasts when LIVE=true is set explicitly.
 */
const NATIVE = hre.ethers.ZeroAddress;
const NATIVE_SCALE = 10n ** 12n;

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
    process.env.SMOKE_TOKEN || "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa",
  );
  const amountIn = hre.ethers.parseEther(process.env.SMOKE_AMOUNT || "0.01");
  const slippageBps = BigInt(process.env.SMOKE_SLIPPAGE_BPS || "100");
  const erc20 = [
    "function balanceOf(address) view returns (uint256)",
    "function decimals() view returns (uint8)",
    "function symbol() view returns (string)",
  ];
  const token = new hre.ethers.Contract(tokenOut, erc20, hre.ethers.provider);
  const [symbol, decimals] = [await token.symbol(), Number(await token.decimals())];

  console.log(`Signer     : ${signer.address}`);
  console.log(`Native in  : ${hre.ethers.formatEther(amountIn)} USDC (${amountIn} wei, `
    + `= ${amountIn / NATIVE_SCALE} in 6-decimal units)`);
  console.log(`Token out  : ${symbol} ${tokenOut}`);

  if (amountIn % NATIVE_SCALE !== 0n) {
    throw new Error("amountIn must be a whole 6-decimal USDC unit; Arc-native adapters reject dust below 1e12 wei");
  }

  const [grossOut, routeData] = await engine.quote.staticCall(NATIVE, tokenOut, amountIn);
  if (grossOut === 0n) throw new Error("No route found");

  const feeBps = BigInt(await feeController.feeBps());
  const maxFeeBps = Number(process.env.SMOKE_MAX_FEE_BPS || String(feeBps));
  const netOut = grossOut - (grossOut * feeBps) / 10000n;
  const amountOutMin = (netOut * (10000n - slippageBps)) / 10000n;

  const segments = await router.decodeRoute(routeData);
  const sourceMask = segments.reduce((mask, s) => mask | (1n << BigInt(s.adapterIdx)), 0n);
  const names = [];
  for (const s of segments) {
    const meta = await engine.adapterMetadata(s.adapterIdx);
    names.push(`${hre.ethers.decodeBytes32String(meta.sourceId)} ${Number(s.bps) / 100}%`);
  }

  console.log(`Route      : ${names.join(" + ")} (mask ${sourceMask})`);
  console.log(`Gross out  : ${hre.ethers.formatUnits(grossOut, decimals)} ${symbol}`);
  console.log(`Fee        : ${feeBps} bps -> net ${hre.ethers.formatUnits(netOut, decimals)} ${symbol}`);
  console.log(`Min out    : ${hre.ethers.formatUnits(amountOutMin, decimals)} ${symbol} (${slippageBps} bps slippage)`);

  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600);
  const args = [
    NATIVE, tokenOut, amountIn, amountOutMin, signer.address,
    hre.ethers.ZeroAddress, routeData, sourceMask, maxFeeBps, deadline,
  ];

  const simulated = await router.swapWithSourceMaskAndMaxFee.staticCall(...args, { value: amountIn });
  console.log(`\nSimulation : OK — would receive ${hre.ethers.formatUnits(simulated, decimals)} ${symbol}`);

  const gasEstimate = await router.swapWithSourceMaskAndMaxFee.estimateGas(...args, { value: amountIn });
  const gasPrice = BigInt(hre.network.config.gasPrice);
  console.log(`Gas        : ${gasEstimate} (~${hre.ethers.formatEther(gasEstimate * gasPrice)} USDC)`);

  if (!boolEnv("LIVE")) {
    console.log("\nSimulation only. Re-run with LIVE=true to broadcast.");
    return;
  }

  const nativeBefore = await hre.ethers.provider.getBalance(signer.address);
  const tokenBefore = await token.balanceOf(signer.address);

  console.log("\nBroadcasting...");
  const tx = await router.swapWithSourceMaskAndMaxFee(...args, { value: amountIn });
  console.log(`  tx ${tx.hash}`);
  const receipt = await tx.wait();
  console.log(`  mined in block ${receipt.blockNumber}, gas used ${receipt.gasUsed}`);

  const nativeAfter = await hre.ethers.provider.getBalance(signer.address);
  const tokenAfter = await token.balanceOf(signer.address);
  const gasCost = receipt.gasUsed * receipt.gasPrice;
  const received = tokenAfter - tokenBefore;
  const nativeSpent = nativeBefore - nativeAfter;

  console.log(`\n  ${symbol} received : ${hre.ethers.formatUnits(received, decimals)}`);
  console.log(`  native spent    : ${hre.ethers.formatEther(nativeSpent)} USDC `
    + `(${hre.ethers.formatEther(amountIn)} swapped + ${hre.ethers.formatEther(gasCost)} gas)`);
  console.log(`  transactions    : 1`);

  if (received < amountOutMin) throw new Error("received less than amountOutMin");
  if (nativeSpent !== amountIn + gasCost) {
    console.log(`  note: native delta ${nativeSpent} != amountIn + gas ${amountIn + gasCost}`);
  }
  console.log("\nOne-transaction native USDC swap confirmed.");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
