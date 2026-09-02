const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Measures what cross-source multi-hop routing would be worth.
 *
 * The engine splits a trade *across* sources in parallel, but each split's whole path
 * has to live inside one adapter. So a pair with no single source able to carry it
 * end-to-end returns nothing, even when the two halves plainly exist on two different
 * sources. This prints, for every ordered pair:
 *
 *   direct   what the engine returns today
 *   legs     the best hop-1 source and hop-2 source through each intermediate, priced
 *            by actually feeding leg 1's output into leg 2
 *
 * Every call is a staticCall against the live engine, so this costs nothing.
 */

const NATIVE = hre.ethers.ZeroAddress;

const TOKENS = [
  ["USDC", "0x3600000000000000000000000000000000000000", 6],
  ["EURC", "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1", 6],
  ["401K", "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa", 18],
  ["pUSDC", "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E", 18],
  ["KTEST", "0x7555A09d2a6798fd863C014d54226E15b45B5085", 18],
];

const ENGINE_ABI = [
  "function adapterCount() view returns (uint256)",
  "function adapterMetadata(uint256) view returns (uint8 protocol,bytes32 sourceId,bytes32 liquidityDomain,address router,address factory,address quoter,address wrappedNative)",
  "function quoteWithOptions(address tokenIn,address tokenOut,uint256 amountIn,uint256 adapterMask,uint8 maxSplits) returns (uint256 bestOut,bytes routeData)",
];

function label(sourceId) {
  try { return hre.ethers.decodeBytes32String(sourceId).replace(/\0/g, ""); }
  catch { return sourceId.slice(0, 10); }
}

async function quoteOn(engine, tokenIn, tokenOut, amountIn, mask) {
  try {
    const [out] = await engine.quoteWithOptions.staticCall(tokenIn, tokenOut, amountIn, mask, 4);
    return out;
  } catch { return 0n; }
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
  console.log(`Engine ${record.contracts.quoteEngine} — ${count} sources: ${sources.map((s) => s.name).join(", ")}\n`);

  const amountFor = (decimals) => (decimals === 6 ? 10000n : 10n ** 16n); // 0.01 units

  for (const [inSym, inAddr, inDec] of TOKENS) {
    for (const [outSym, outAddr, outDec] of TOKENS) {
      if (inSym === outSym) continue;

      const amountIn = amountFor(inDec);
      const direct = await quoteOn(engine, inAddr, outAddr, amountIn, hre.ethers.MaxUint256);

      // Best two-leg path through each candidate intermediate, hop by hop, with each
      // hop restricted to a single source so the pairing is explicit.
      let best = null;
      for (const [midSym, midAddr] of TOKENS) {
        if (midSym === inSym || midSym === outSym) continue;
        for (const first of sources) {
          const mid = await quoteOn(engine, inAddr, midAddr, amountIn, first.mask);
          if (mid === 0n) continue;
          for (const second of sources) {
            const out = await quoteOn(engine, midAddr, outAddr, mid, second.mask);
            if (out === 0n) continue;
            if (!best || out > best.out) {
              best = { out, mid: midSym, first: first.name, second: second.name, sameSource: first.idx === second.idx };
            }
          }
        }
      }

      const directStr = direct === 0n ? "NO ROUTE" : hre.ethers.formatUnits(direct, outDec);
      if (!best) {
        console.log(`${inSym} -> ${outSym}`.padEnd(16), `direct ${directStr}`.padEnd(28), "no two-leg path either");
        continue;
      }

      const legStr = hre.ethers.formatUnits(best.out, outDec);
      const gain = direct === 0n ? "unreachable today" :
        (best.out > direct ? `+${(Number((best.out - direct) * 10000n / direct) / 100).toFixed(2)}%` : "no gain");
      const cross = best.first === best.second ? "same source" : `${best.first} -> ${best.second}  CROSS-SOURCE`;
      console.log(
        `${inSym} -> ${outSym}`.padEnd(16),
        `direct ${directStr}`.padEnd(28),
        `via ${best.mid}: ${legStr}`.padEnd(30),
        `${gain}`.padEnd(20),
        cross,
      );
    }
  }
}

main().catch((error) => { console.error(error); process.exitCode = 1; });
