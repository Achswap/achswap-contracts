const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Exercises the opposite leg: ERC20 token in, raw native Arc USDC out.
 *
 * The Arc-native adapter swaps into the 0x3600 ERC20 interface and then sends
 * the same balance on as native value, so the recipient needs no unwrap step.
 * ERC20 input still needs an approve, so this leg is two transactions by
 * construction; only the native-in direction is single-transaction.
 */
const NATIVE = hre.ethers.ZeroAddress;
const NATIVE_SCALE = 10n ** 12n;

function loadDeployment() {
  const file = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

async function main() {
  const deployment = loadDeployment();
  const [signer] = await hre.ethers.getSigners();
  const engine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const router = await hre.ethers.getContractAt("AchExecutionRouter", deployment.contracts.executionRouter);
  const feeController = await hre.ethers.getContractAt("AchFeeController", deployment.contracts.feeController);

  const tokenIn = hre.ethers.getAddress(
    process.env.SMOKE_TOKEN || "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa",
  );
  const token = new hre.ethers.Contract(tokenIn, [
    "function balanceOf(address) view returns (uint256)",
    "function decimals() view returns (uint8)",
    "function symbol() view returns (string)",
    "function allowance(address,address) view returns (uint256)",
    "function approve(address,uint256) returns (bool)",
  ], signer);

  const [symbol, decimals] = [await token.symbol(), Number(await token.decimals())];
  const balance = await token.balanceOf(signer.address);
  const amountIn = process.env.SMOKE_AMOUNT
    ? hre.ethers.parseUnits(process.env.SMOKE_AMOUNT, decimals)
    : balance / 2n;
  if (amountIn === 0n || amountIn > balance) throw new Error(`insufficient ${symbol}: have ${balance}`);

  console.log(`Signer   : ${signer.address}`);
  console.log(`Token in : ${hre.ethers.formatUnits(amountIn, decimals)} ${symbol} (balance ${hre.ethers.formatUnits(balance, decimals)})`);

  const [grossOut, routeData] = await engine.quote.staticCall(tokenIn, NATIVE, amountIn);
  if (grossOut === 0n) throw new Error("No route found");

  const feeBps = BigInt(await feeController.feeBps());
  const netOut = grossOut - (grossOut * feeBps) / 10000n;
  const slippageBps = BigInt(process.env.SMOKE_SLIPPAGE_BPS || "600");
  const amountOutMin = (netOut * (10000n - slippageBps)) / 10000n;
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600);

  console.log(`Quoted   : ${hre.ethers.formatEther(grossOut)} native USDC gross, `
    + `${hre.ethers.formatEther(netOut)} net after ${feeBps} bps`);
  console.log(`Min out  : ${hre.ethers.formatEther(amountOutMin)} native USDC`);

  const allowance = await token.allowance(signer.address, await router.getAddress());
  if (allowance < amountIn) {
    console.log("\nApproving execution router (ERC20 input requires it)...");
    const approveTx = await token.approve(await router.getAddress(), amountIn);
    const approveReceipt = await approveTx.wait();
    console.log(`  approve tx ${approveTx.hash} (gas ${approveReceipt.gasUsed})`);
  }

  const args = [tokenIn, NATIVE, amountIn, amountOutMin, signer.address, hre.ethers.ZeroAddress, routeData, deadline];
  const simulated = await router.swap.staticCall(...args);
  console.log(`\nSimulation: would receive ${hre.ethers.formatEther(simulated)} native USDC`);

  if (!/^(1|true|yes)$/i.test(process.env.LIVE || "")) {
    console.log("Simulation only. Re-run with LIVE=true to broadcast.");
    return;
  }

  const nativeBefore = await hre.ethers.provider.getBalance(signer.address);
  const tokenBefore = await token.balanceOf(signer.address);
  const tx = await router.swap(...args);
  console.log(`\nBroadcasting... tx ${tx.hash}`);
  const receipt = await tx.wait();
  const gasCost = receipt.gasUsed * receipt.gasPrice;
  const nativeAfter = await hre.ethers.provider.getBalance(signer.address);
  const tokenAfter = await token.balanceOf(signer.address);

  const nativeReceived = nativeAfter - nativeBefore + gasCost;
  console.log(`  mined in block ${receipt.blockNumber}, gas used ${receipt.gasUsed}`);
  console.log(`  ${symbol} spent      : ${hre.ethers.formatUnits(tokenBefore - tokenAfter, decimals)}`);
  console.log(`  native received : ${hre.ethers.formatEther(nativeReceived)} USDC (net of ${hre.ethers.formatEther(gasCost)} gas)`);
  if (nativeReceived % NATIVE_SCALE !== 0n) {
    console.log("  note: native output is not a whole 6-decimal unit");
  }
  console.log("\nNative-out path confirmed: raw native USDC delivered, no unwrap needed.");
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
