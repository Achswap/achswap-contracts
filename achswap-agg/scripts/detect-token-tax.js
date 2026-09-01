const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * A quote reflects pool maths only. Tokens that tax transfers deliver less than
 * the quote implies, and AchExecutionRouter enforces amountOutMin against the
 * recipient's real balance increase — so an unaware caller just sees "slippage".
 *
 * This simulates the full swap and reports the gap between quote and delivery,
 * which is the shortfall a caller must absorb in amountOutMin.
 */
const NATIVE = hre.ethers.ZeroAddress;

function loadDeployment() {
  const file = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

const DEFAULT_TOKENS = [
  ["401K", "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa"],
  ["pUSDC", "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E"],
  ["KTEST", "0x7555A09d2a6798fd863C014d54226E15b45B5085"],
  ["pUSDC2", "0x6CB831472cF6A75485442AbA1cAeaBf3811849F1"],
  ["PRNT", "0x9103e15339Fd3CdAc860f0554748ece4B7fD238B"],
];

async function main() {
  const deployment = loadDeployment();
  const [signer] = await hre.ethers.getSigners();
  const engine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const router = await hre.ethers.getContractAt("AchExecutionRouter", deployment.contracts.executionRouter);
  const feeController = await hre.ethers.getContractAt("AchFeeController", deployment.contracts.feeController);
  const feeBps = BigInt(await feeController.feeBps());

  const amountIn = hre.ethers.parseEther(process.env.SMOKE_AMOUNT || "0.01");
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600);
  const tokens = process.env.QUOTE_TOKENS
    ? process.env.QUOTE_TOKENS.split(",").map((e) => e.split(":").map((s) => s.trim()))
    : DEFAULT_TOKENS;

  console.log(`Simulating ${hre.ethers.formatEther(amountIn)} native USDC in, protocol fee ${feeBps} bps\n`);
  console.log("token      quoted gross        net after fee       actually delivered   shortfall  clean?");

  for (const [symbol, address] of tokens) {
    const token = new hre.ethers.Contract(address, [
      "function decimals() view returns (uint8)",
    ], hre.ethers.provider);
    const decimals = Number(await token.decimals().catch(() => 18));

    let grossOut; let routeData;
    try {
      [grossOut, routeData] = await engine.quote.staticCall(NATIVE, address, amountIn);
    } catch {
      console.log(`${symbol.padEnd(10)} quote reverted`);
      continue;
    }
    if (grossOut === 0n) { console.log(`${symbol.padEnd(10)} no route`); continue; }

    const netOut = grossOut - (grossOut * feeBps) / 10000n;
    let delivered;
    try {
      // amountOutMin = 1 wei so the simulation reports reality instead of reverting.
      delivered = await router.swap.staticCall(
        NATIVE, address, amountIn, 1n, signer.address, hre.ethers.ZeroAddress, routeData, deadline,
        { value: amountIn },
      );
    } catch (e) {
      console.log(`${symbol.padEnd(10)} execution reverted: ${(e.shortMessage || e.message).slice(0, 50)}`);
      continue;
    }

    const shortfallBps = netOut > 0n ? Number(((netOut - delivered) * 10000n) / netOut) : 0;
    const clean = shortfallBps <= 1;
    console.log(
      `${symbol.padEnd(10)} ${hre.ethers.formatUnits(grossOut, decimals).slice(0, 18).padEnd(19)} `
      + `${hre.ethers.formatUnits(netOut, decimals).slice(0, 18).padEnd(19)} `
      + `${hre.ethers.formatUnits(delivered, decimals).slice(0, 18).padEnd(20)} `
      + `${String(shortfallBps).padStart(5)} bps  ${clean ? "yes" : "NO (taxed)"}`,
    );
  }

  console.log("\nA 'clean' token delivers the quoted net exactly; anything else needs the");
  console.log("shortfall folded into amountOutMin on top of ordinary price slippage.");
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
