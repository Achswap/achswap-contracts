const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Reads the recorded deployment and exercises AchQuoteEngine against live
 * liquidity, in both native-in and native-out directions.
 *
 * quote() is not a view function (the V3 quoter reverts to return its result),
 * so every call here is a staticCall and never submitted as a transaction.
 */
const ARC_USDC = "0x3600000000000000000000000000000000000000";
const NATIVE = hre.ethers.ZeroAddress;
const NATIVE_SCALE = 10n ** 12n;

function loadDeployment() {
  const file = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  if (!fs.existsSync(file)) throw new Error(`No deployment record at ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

/// Tokens to probe. Override with QUOTE_TOKENS="SYM:0x...,SYM:0x..."
const DEFAULT_TOKENS = [
  ["401K", "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa"],
  ["pUSDC", "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E"],
  ["KTEST", "0x7555A09d2a6798fd863C014d54226E15b45B5085"],
];

function tokenList() {
  const raw = process.env.QUOTE_TOKENS;
  if (!raw) return DEFAULT_TOKENS;
  return raw.split(",").map((entry) => {
    const [symbol, address] = entry.split(":").map((s) => s.trim());
    if (!hre.ethers.isAddress(address)) throw new Error(`QUOTE_TOKENS entry invalid: ${entry}`);
    return [symbol, hre.ethers.getAddress(address)];
  });
}

async function main() {
  const deployment = loadDeployment();
  const engine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const erc20 = ["function decimals() view returns (uint8)", "function symbol() view returns (string)"];

  const adapterCount = Number(await engine.adapterCount());
  console.log(`Quote engine ${deployment.contracts.quoteEngine} — ${adapterCount} adapters`);
  for (let i = 0; i < adapterCount; i++) {
    const [adapter, active] = await engine.adapters(i);
    const meta = await engine.adapterMetadata(i);
    console.log(`  [${i}] mask=${1 << i} ${adapter} active=${active} `
      + `protocol=${meta.protocol} source=${hre.ethers.decodeBytes32String(meta.sourceId)}`);
  }

  // Amounts in native 18-decimal units. 0.01 USDC is the live-test size.
  const amounts = (process.env.QUOTE_AMOUNTS || "0.01,0.1,1")
    .split(",").map((a) => hre.ethers.parseEther(a.trim()));

  let failures = 0;
  for (const [symbol, token] of tokenList()) {
    const decimals = Number(await new hre.ethers.Contract(token, erc20, hre.ethers.provider).decimals());
    console.log(`\n=== ${symbol} (${token}) ===`);

    for (const amount of amounts) {
      const label = `${hre.ethers.formatEther(amount)} USDC`;

      // native in -> token out
      let out = 0n; let route = "0x";
      try {
        [out, route] = await engine.quote.staticCall(NATIVE, token, amount);
      } catch (e) {
        console.log(`  native -> ${symbol}  ${label.padEnd(12)} QUOTE REVERT: ${(e.shortMessage || e.message).slice(0, 70)}`);
        failures++;
        continue;
      }
      const segs = out > 0n ? engine.interface.constructor : null;
      console.log(`  native -> ${symbol}  ${label.padEnd(12)} out=${hre.ethers.formatUnits(out, decimals)} ${symbol}`
        + `${out === 0n ? "  (no route)" : ""}  routeBytes=${(route.length - 2) / 2}`);

      // ERC20 USDC in -> token out, same size, must agree with the native quote
      const erc20Amount = amount / NATIVE_SCALE;
      const [outErc] = await engine.quote.staticCall(ARC_USDC, token, erc20Amount);
      const agree = out === outErc;
      console.log(`  0x3600 -> ${symbol}  ${label.padEnd(12)} out=${hre.ethers.formatUnits(outErc, decimals)} ${symbol}`
        + `  ${agree ? "== native quote" : `!= native quote (${out} vs ${outErc})`}`);
      if (!agree && out > 0n) failures++;

      // token out -> native, sized from what we just received
      if (out > 0n) {
        const [back] = await engine.quote.staticCall(token, NATIVE, out);
        console.log(`  ${symbol} -> native  ${hre.ethers.formatUnits(out, decimals).padEnd(12)} `
          + `out=${hre.ethers.formatEther(back)} USDC (round trip on ${hre.ethers.formatEther(amount)})`);
        if (back % NATIVE_SCALE !== 0n) {
          console.log("    note: native output is not a whole 6-decimal unit");
        }
      }
    }
  }

  console.log(`\n${failures === 0 ? "All quote checks passed." : `${failures} quote check(s) failed.`}`);
  if (failures > 0) process.exitCode = 1;
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
