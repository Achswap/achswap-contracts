const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Live check of AchArcNativeUsdcAdapter against the real routers.
 *
 * Simulates first and only sends when SMOKE_SEND=1, because every send here spends
 * real USDC. The amount defaults to 0.01 USDC.
 *
 *   npx hardhat run scripts/smoke-native-adapter.js --network arcMainnet
 *   SMOKE_SEND=1 npx hardhat run scripts/smoke-native-adapter.js --network arcMainnet
 */

const SCALE = 10n ** 12n;
const AGG_DIR = path.join(__dirname, "..", "deployments");

const TOKENS = [
  ["401K", "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa", 18],
  ["pUSDC", "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E", 18],
  ["KTEST", "0x7555A09d2a6798fd863C014d54226E15b45B5085", 18],
  ["EURC", "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1", 6],
];

const ENGINE_ABI = [
  "function quoteNetWithOptions(address tokenIn,address tokenOut,uint256 amountIn,uint256 adapterMask,uint8 maxSplits) returns (uint256 grossOut,uint256 netOut,bytes routeData)",
];
const FEE_ABI = [
  "function feeBps() view returns (uint16)",
  "function feeBpsFor(address) view returns (uint16)",
  "function MAX_FEE_BPS() view returns (uint16)",
];
const ERC20_ABI = ["function balanceOf(address) view returns (uint256)"];

async function main() {
  const network = hre.network.name;
  const [signer] = await hre.ethers.getSigners();
  const agg = JSON.parse(fs.readFileSync(path.join(AGG_DIR, `${network}-aggregator-v3.json`), "utf8"));
  const rec = JSON.parse(fs.readFileSync(path.join(AGG_DIR, `${network}-arc-native-adapter.json`), "utf8"));

  const adapterAddress = rec.contracts.arcNativeUsdcAdapter;
  const usdc = rec.dependencies.usdc;
  const adapter = await hre.ethers.getContractAt("AchArcNativeUsdcAdapter", adapterAddress);
  const engine = new hre.ethers.Contract(agg.contracts.quoteEngine, ENGINE_ABI, hre.ethers.provider);
  const fees = new hre.ethers.Contract(agg.contracts.feeController, FEE_ABI, hre.ethers.provider);

  const amount6 = BigInt(process.env.SMOKE_USDC_6 || "10000"); // 0.01 USDC
  const value = amount6 * SCALE;

  console.log(`Adapter: ${adapterAddress}`);
  console.log(`Caller:  ${signer.address}`);
  console.log(`Amount:  ${hre.ethers.formatUnits(amount6, 6)} USDC  (value ${value} wei)\n`);

  // The aggregator charges feeBpsFor(msg.sender), and through the adapter msg.sender
  // is the adapter — so a holder discount would follow the adapter, not the trader.
  const [base, maxFee, forUser, forAdapter] = await Promise.all([
    fees.feeBps(), fees.MAX_FEE_BPS(), fees.feeBpsFor(signer.address), fees.feeBpsFor(adapterAddress),
  ]);
  console.log(`Fee: base ${base} bps, ceiling ${maxFee} bps`);
  console.log(`     caller pays ${forUser} bps direct, ${forAdapter} bps through the adapter` +
    (forUser === forAdapter ? "  (identical — no discount tier applies)" : "  <-- DIFFERS"));
  console.log("");

  const deadline = BigInt((await hre.ethers.provider.getBlock("latest")).timestamp + 1800);
  let executed = false;

  for (const [symbol, token, decimals] of TOKENS) {
    let quote;
    try {
      quote = await engine.quoteNetWithOptions.staticCall(
        usdc, token, amount6, hre.ethers.MaxUint256, 4,
      );
    } catch (error) {
      console.log(`${symbol.padEnd(6)} quote reverted: ${String(error.shortMessage || error.message).slice(0, 60)}`);
      continue;
    }

    const [gross, net, routeData] = quote;
    if (net === 0n || routeData === "0x") {
      console.log(`${symbol.padEnd(6)} no route`);
      continue;
    }

    const minOut = (net * 9900n) / 10000n; // 1% slippage
    const args = [token, minOut, signer.address, hre.ethers.ZeroAddress, routeData, hre.ethers.MaxUint256, maxFee, deadline];

    try {
      const simulated = await adapter.swapAggregator.staticCall(...args, { value });
      console.log(`${symbol.padEnd(6)} quote net=${hre.ethers.formatUnits(net, decimals)}  adapter simulates ${hre.ethers.formatUnits(simulated, decimals)}`);
    } catch (error) {
      console.log(`${symbol.padEnd(6)} at 1% slippage: ${String(error.shortMessage || error.message).slice(0, 60)}`);
      // Retry with a floor of 1. If that delivers, the route executes and the gap is
      // between what the engine quotes and what the pool actually pays — a transfer
      // tax or price impact — not anything the adapter did to the call.
      try {
        const floor = await adapter.swapAggregator.staticCall(
          token, 1n, signer.address, hre.ethers.ZeroAddress, routeData, hre.ethers.MaxUint256, maxFee, deadline,
          { value },
        );
        const shortfall = net > 0n ? Number(((net - floor) * 10000n) / net) / 100 : 0;
        console.log(`${"".padEnd(6)} at floor 1:  delivers ${hre.ethers.formatUnits(floor, decimals)} vs quoted ${hre.ethers.formatUnits(net, decimals)} — ${shortfall.toFixed(1)}% short`);
      } catch (inner) {
        console.log(`${"".padEnd(6)} at floor 1:  ${String(inner.shortMessage || inner.message).slice(0, 70)}`);
      }
      continue;
    }

    if (process.env.SMOKE_SEND !== "1" || executed) continue;

    const erc20 = new hre.ethers.Contract(token, ERC20_ABI, hre.ethers.provider);
    const beforeToken = await erc20.balanceOf(signer.address);
    const beforeNative = await hre.ethers.provider.getBalance(signer.address);

    const gas = await adapter.swapAggregator.estimateGas(...args, { value });
    const tx = await adapter.swapAggregator(...args, { value, gasLimit: (gas * 150n) / 100n });
    const receipt = await tx.wait();

    const afterToken = await erc20.balanceOf(signer.address);
    const afterNative = await hre.ethers.provider.getBalance(signer.address);
    const gasCost = receipt.gasUsed * (receipt.gasPrice ?? 0n);

    console.log(`\n  SENT ${receipt.hash}`);
    console.log(`  received ${hre.ethers.formatUnits(afterToken - beforeToken, decimals)} ${symbol}`);
    console.log(`  spent    ${hre.ethers.formatEther(beforeNative - afterNative - gasCost)} USDC of value  (gas ${hre.ethers.formatEther(gasCost)})`);
    console.log(`  gas used ${receipt.gasUsed}`);
    console.log(`  adapter holds ${await (new hre.ethers.Contract(usdc, ERC20_ABI, hre.ethers.provider)).balanceOf(adapterAddress)} USDC after (expect 0)`);
    executed = true;
  }

  if (process.env.SMOKE_SEND !== "1") console.log("\nSimulation only. Re-run with SMOKE_SEND=1 to send one swap.");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
