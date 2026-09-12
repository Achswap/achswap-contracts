const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Live check of AchMultiHopRouter against the real routers and pools.
 *
 * This is the coverage a fork cannot provide: Arc's 0x3600 USDC reverts with an
 * invalid opcode on any standard EVM (see test/arc-fork-limits.test.js), so the only
 * way to exercise the real adapters is on Arc itself.
 *
 * Simulates first; only sends when SMOKE_SEND=1.
 *
 *   npx hardhat run scripts/smoke-multi-hop.js --network arcMainnet
 *   SMOKE_SEND=1 npx hardhat run scripts/smoke-multi-hop.js --network arcMainnet
 */

const AGG_DIR = path.join(__dirname, "..", "deployments");
const USDC = "0x3600000000000000000000000000000000000000";
const EURC = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";

const TARGETS = [
  ["401K", "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa", 18],
  ["pUSDC", "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E", 18],
];

const ENGINE_ABI = [
  "function quoteNetWithOptions(address tokenIn,address tokenOut,uint256 amountIn,uint256 adapterMask,uint8 maxSplits) returns (uint256 grossOut,uint256 netOut,bytes routeData)",
];
const ERC20_ABI = [
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
];

async function main() {
  const network = hre.network.name;
  const [signer] = await hre.ethers.getSigners();
  const agg = JSON.parse(fs.readFileSync(path.join(AGG_DIR, `${network}-aggregator-v3.json`), "utf8"));
  const rec = JSON.parse(fs.readFileSync(path.join(AGG_DIR, `${network}-multi-hop-router.json`), "utf8"));

  const hopAddress = rec.contracts.multiHopRouter;
  const hop = await hre.ethers.getContractAt("AchMultiHopRouter", hopAddress);
  const engine = new hre.ethers.Contract(agg.contracts.quoteEngine, ENGINE_ABI, hre.ethers.provider);
  const eurc = new hre.ethers.Contract(EURC, ERC20_ABI, signer);

  const amountIn = BigInt(process.env.SMOKE_EURC_6 || "1000"); // 0.001 EURC
  console.log(`Hop router: ${hopAddress}`);
  console.log(`Caller:     ${signer.address}`);
  console.log(`Amount:     ${hre.ethers.formatUnits(amountIn, 6)} EURC\n`);

  const deadline = BigInt((await hre.ethers.provider.getBlock("latest")).timestamp + 1800);
  let sent = false;

  for (const [symbol, token, decimals] of TARGETS) {
    // 1. The gap: nothing end to end.
    let direct = 0n;
    try {
      [, direct] = await engine.quoteNetWithOptions.staticCall(EURC, token, amountIn, hre.ethers.MaxUint256, 4);
    } catch { direct = 0n; }

    // 2. The two legs, each priced at the size it will actually receive.
    let net1, route1, net2, route2;
    try {
      [, net1, route1] = await engine.quoteNetWithOptions.staticCall(EURC, USDC, amountIn, hre.ethers.MaxUint256, 4);
      if (net1 === 0n) throw new Error("no EURC->USDC leg");
      [, net2, route2] = await engine.quoteNetWithOptions.staticCall(USDC, token, net1, hre.ethers.MaxUint256, 4);
      if (net2 === 0n) throw new Error("no USDC->" + symbol + " leg");
    } catch (error) {
      console.log(`${symbol.padEnd(6)} legs unavailable: ${String(error.shortMessage || error.message).slice(0, 60)}`);
      continue;
    }

    console.log(`${symbol.padEnd(6)} direct: ${direct === 0n ? "NO ROUTE" : hre.ethers.formatUnits(direct, decimals)}`);
    console.log(`       legs:   ${hre.ethers.formatUnits(amountIn, 6)} EURC -> ${hre.ethers.formatUnits(net1, 6)} USDC -> ${hre.ethers.formatUnits(net2, decimals)} ${symbol}`);

    // 401K and friends tax transfers, so the final floor sits under the taxed delivery.
    const legs = [
      { tokenOut: USDC, amountOutMin: (net1 * 95n) / 100n, routeData: route1, sourceMask: hre.ethers.MaxUint256 },
      { tokenOut: token, amountOutMin: (net2 * 80n) / 100n, routeData: route2, sourceMask: hre.ethers.MaxUint256 },
    ];

    // Approve before simulating: staticCall runs the real transferFrom and fails on a
    // missing allowance, which would look like a routing failure.
    if (process.env.SMOKE_SEND === "1" && (await eurc.allowance(signer.address, hopAddress)) < amountIn) {
      console.log("       approving EURC to the hop router…");
      await (await eurc.approve(hopAddress, amountIn)).wait();
    }

    try {
      const simulated = await hop.swapMultiHop.staticCall(
        EURC, amountIn, legs, signer.address, hre.ethers.ZeroAddress, 100, deadline,
      );
      console.log(`       simulated delivery: ${hre.ethers.formatUnits(simulated, decimals)} ${symbol}`);
    } catch (error) {
      console.log(`       simulation FAILED: ${String(error.shortMessage || error.message).slice(0, 90)}`);
      continue;
    }

    if (process.env.SMOKE_SEND !== "1" || sent) { console.log(""); continue; }

    const erc20 = new hre.ethers.Contract(token, ERC20_ABI, hre.ethers.provider);
    const before = await erc20.balanceOf(signer.address);
    const gas = await hop.swapMultiHop.estimateGas(
      EURC, amountIn, legs, signer.address, hre.ethers.ZeroAddress, 100, deadline,
    );
    const tx = await hop.swapMultiHop(
      EURC, amountIn, legs, signer.address, hre.ethers.ZeroAddress, 100, deadline,
      { gasLimit: (gas * 150n) / 100n },
    );
    const receipt = await tx.wait();
    const received = (await erc20.balanceOf(signer.address)) - before;

    console.log(`\n       SENT ${receipt.hash}`);
    console.log(`       received ${hre.ethers.formatUnits(received, decimals)} ${symbol}`);
    console.log(`       gas used ${receipt.gasUsed}  cost ${hre.ethers.formatEther(receipt.gasUsed * (receipt.gasPrice ?? 0n))} USDC`);
    console.log(`       hop router holds: ${await (new hre.ethers.Contract(USDC, ERC20_ABI, hre.ethers.provider)).balanceOf(hopAddress)} USDC, ${await erc20.balanceOf(hopAddress)} ${symbol} (expect 0, 0)`);
    console.log("");
    sent = true;
  }

  if (process.env.SMOKE_SEND !== "1") console.log("Simulation only. Re-run with SMOKE_SEND=1 to send one route.");
}

main().catch((error) => { console.error(error); process.exitCode = 1; });
