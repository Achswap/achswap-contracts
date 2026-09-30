const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Quotes every registered source on its own, so it is visible which ones actually
 * have liquidity for a pair rather than only which one won the combined route.
 *
 * Every call is a staticCall: quote() is non-view because the V3 quoter reverts to
 * return its answer, so this costs nothing and never reaches the chain as a tx.
 */
const ARC_USDC = "0x3600000000000000000000000000000000000000";
const NATIVE = hre.ethers.ZeroAddress;

const TOKENS = [
  ["401K", "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa", 18],
  ["pUSDC", "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E", 18],
  ["KTEST", "0x7555A09d2a6798fd863C014d54226E15b45B5085", 18],
  ["EURC", "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1", 6],
];

const ENGINE_ABI = [
  "function adapterCount() view returns (uint256)",
  "function adapterMetadata(uint256) view returns (uint8 protocol,bytes32 sourceId,bytes32 liquidityDomain,address router,address factory,address quoter,address wrappedNative)",
  "function quoteWithOptions(address tokenIn,address tokenOut,uint256 amountIn,uint256 adapterMask,uint8 maxSplits) returns (uint256 bestOut,bytes routeData)",
  "function quoteNetWithOptions(address tokenIn,address tokenOut,uint256 amountIn,uint256 adapterMask,uint8 maxSplits) returns (uint256 grossOut,uint256 netOut,bytes routeData)",
];

function label(sourceId) {
  try {
    return hre.ethers.decodeBytes32String(sourceId).replace(/\0/g, "");
  } catch {
    return sourceId.slice(0, 10);
  }
}

async function main() {
  const file = path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  const record = JSON.parse(fs.readFileSync(file, "utf8"));
  const engine = new hre.ethers.Contract(record.contracts.quoteEngine, ENGINE_ABI, hre.ethers.provider);

  const count = Number(await engine.adapterCount());
  const sources = [];
  for (let i = 0; i < count; i++) {
    const meta = await engine.adapterMetadata(i);
    sources.push({ idx: i, mask: 1n << BigInt(i), name: label(meta.sourceId), protocol: Number(meta.protocol) });
  }
  console.log(`Quote engine ${record.contracts.quoteEngine}\n`);

  const amountIn = hre.ethers.parseEther(process.env.PROBE_USDC || "0.01");
  console.log(`Probing ${hre.ethers.formatEther(amountIn)} native USDC into each token, per source.\n`);

  for (const [symbol, address, decimals] of TOKENS) {
    console.log(`=== ${symbol} ===`);
    let anyLiquidity = false;
    for (const source of sources) {
      try {
        const [out] = await engine.quoteWithOptions.staticCall(NATIVE, address, amountIn, source.mask, 1);
        if (out > 0n) {
          anyLiquidity = true;
          console.log(`  ${String(source.name).padEnd(12)} v${source.protocol}  out=${hre.ethers.formatUnits(out, decimals)}`);
        } else {
          console.log(`  ${String(source.name).padEnd(12)} v${source.protocol}  no liquidity`);
        }
      } catch (error) {
        console.log(`  ${String(source.name).padEnd(12)} v${source.protocol}  reverted: ${String(error.shortMessage || error.message).slice(0, 60)}`);
      }
    }

    if (anyLiquidity) {
      // What the combined search picks, and how it splits it.
      const [gross, net, routeData] = await engine.quoteNetWithOptions.staticCall(
        NATIVE, address, amountIn, hre.ethers.MaxUint256, 4,
      );
      const segs = hre.ethers.AbiCoder.defaultAbiCoder().decode(
        ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], routeData,
      )[0];
      const shape = segs.map((s) => `${sources[Number(s.adapterIdx)].name}@${Number(s.bps) / 100}%`).join(" + ");
      console.log(`  -> combined gross=${hre.ethers.formatUnits(gross, decimals)} net=${hre.ethers.formatUnits(net, decimals)}`);
      console.log(`     route: ${shape}`);
    }
    console.log("");
  }
}

main().catch((error) => { console.error(error); process.exitCode = 1; });
