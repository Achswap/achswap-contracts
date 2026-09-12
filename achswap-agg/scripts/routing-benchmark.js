const hre = require("hardhat");

/**
 * What the routing rewrite bought, measured rather than asserted.
 *
 * Three questions, in order:
 *
 *   1. Does it scale? The old search was cubic in sources and gave up on splitting
 *      above eight of them, so registering liquidity made routing worse. This
 *      counts the actual adapter calls at each source count.
 *   2. Does it price better? Every route is compared against the true optimum,
 *      found by brute force in JavaScript over the same grid, and against what the
 *      old fixed-ratio search would have returned on the same pools.
 *   3. What does it cost to run? Quote gas, and execution gas per segment.
 *
 * Sources are constant-product pools (MockCurveAdapter), so output really does fall
 * off as a slice grows — a table of fixed answers would make every split look
 * equally good and prove nothing.
 *
 *   npx hardhat run scripts/routing-benchmark.js
 */

const abi = hre.ethers.AbiCoder.defaultAbiCoder();
const ZERO = hre.ethers.ZeroAddress;
const FAR_DEADLINE = 9999999999n;

const OLD_SPLITS_2 = [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000];
const OLD_SPLITS_3 = [
  [3334, 3333], [5000, 2500], [2500, 5000], [6000, 2000], [2000, 6000],
  [2000, 4000], [4000, 2000], [1000, 4500], [4500, 1000],
];

let nonce = 0;

async function deploy(name, args = []) {
  const factory = await hre.ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

function curveOut(amountIn, pool) {
  if (amountIn === 0n) return 0n;
  const inAfterFee = (amountIn * (10000n - pool.fee)) / 10000n;
  const out = (pool.reserveOut * inAfterFee) / (pool.reserveIn + inAfterFee);
  return out >= pool.reserveOut ? 0n : out;
}

/** The previous engine: every pair over nine ratios, every triple over nine more. */
function oldSearch(pools, amountIn) {
  let best = 0n;
  let calls = 0;
  const q = (pool, amt) => { calls += 1; return curveOut(amt, pool); };

  for (const pool of pools) {
    const out = q(pool, amountIn);
    if (out > best) best = out;
  }
  for (let a = 0; a < pools.length; a++) {
    for (let b = a + 1; b < pools.length; b++) {
      for (const bA of OLD_SPLITS_2) {
        const inA = (amountIn * BigInt(bA)) / 10000n;
        const oA = q(pools[a], inA);
        const oB = q(pools[b], amountIn - inA);
        if (oA > 0n && oB > 0n && oA + oB > best) best = oA + oB;
      }
    }
  }
  for (let a = 0; a < pools.length; a++) {
    for (let b = a + 1; b < pools.length; b++) {
      for (let c = b + 1; c < pools.length; c++) {
        for (const [bA, bB] of OLD_SPLITS_3) {
          const inA = (amountIn * BigInt(bA)) / 10000n;
          const inB = (amountIn * BigInt(bB)) / 10000n;
          const oA = q(pools[a], inA);
          const oB = q(pools[b], inB);
          const oC = q(pools[c], amountIn - inA - inB);
          if (oA > 0n && oB > 0n && oC > 0n && oA + oB + oC > best) best = oA + oB + oC;
        }
      }
    }
  }
  return { best, calls };
}

/** Exhaustive optimum over the same grid, as an independent yardstick. */
function optimum(pools, amountIn, parts, maxSegments) {
  const partAmount = (p) => (p === parts ? amountIn : (amountIn * BigInt(p)) / BigInt(parts));
  let best = 0n;
  const walk = (index, left, used, alloc) => {
    if (index === pools.length) {
      if (left !== 0) return;
      let total = 0n;
      for (let i = 0; i < pools.length; i++) {
        if (alloc[i] === 0) continue;
        const out = curveOut(partAmount(alloc[i]), pools[i]);
        if (out === 0n) return;
        total += out;
      }
      if (total > best) best = total;
      return;
    }
    for (let q = 0; q <= left; q++) {
      if (q > 0 && used === maxSegments) break;
      alloc[index] = q;
      walk(index + 1, left - q, used + (q > 0 ? 1 : 0), alloc);
    }
    alloc[index] = 0;
  };
  walk(0, parts, 0, new Array(pools.length).fill(0));
  return best;
}

async function buildEngine(owner, tokenOut, pools) {
  const feeController = await deploy("AchFeeController", [owner.address]);
  const vault = await deploy("AchVault");
  const quoteEngine = await deploy("AchQuoteEngine", [feeController.target]);
  const router = await deploy("AchExecutionRouter", [
    quoteEngine.target, vault.target, feeController.target,
  ]);
  await (await vault.setRouter(router.target)).wait();
  await (await quoteEngine.setRouter(router.target)).wait();

  const adapters = [];
  for (const pool of pools) {
    const adapter = await deploy("MockCurveAdapter", [tokenOut.target]);
    await (await adapter.setPool(pool.reserveIn, pool.reserveOut, pool.fee)).wait();
    await (await tokenOut.mint(adapter.target, pool.reserveOut)).wait();
    nonce += 1;
    await (await quoteEngine.addAdapterWithMetadata(
      adapter.target, 1, hre.ethers.id(`S${nonce}`), hre.ethers.id(`D${nonce}`),
      ZERO, ZERO, ZERO, ZERO,
    )).wait();
    adapters.push(adapter);
  }
  return { quoteEngine, router, vault, adapters };
}

function bps(a, b) {
  if (b === 0n) return "n/a";
  const diff = ((a - b) * 10000n) / b;
  return `${diff >= 0n ? "+" : ""}${diff}`;
}

async function main() {
  const [owner, user] = await hre.ethers.getSigners();
  const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
  const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);

  /* ── 1. Search cost against source count ─────────────────────────────── */

  console.log("Search cost by number of registered sources");
  console.log("  sources    old calls    new calls    ratio    quote gas");
  for (const count of [2, 4, 8, 12, 16, 24]) {
    const pools = [];
    for (let i = 0; i < count; i++) {
      pools.push({ reserveIn: 800_000n + BigInt(i) * 60_000n, reserveOut: 1_000_000n, fee: 30n });
    }
    const { quoteEngine, adapters } = await buildEngine(owner, tokenOut, pools);
    const amountIn = 150_000n;

    // Counters live in storage, so the quote is sent as a transaction to read them.
    const receipt = await (await quoteEngine.quote(tokenIn.target, tokenOut.target, amountIn)).wait();
    let calls = 0n;
    for (const adapter of adapters) {
      calls += await adapter.quoteCalls();
      calls += await adapter.pathQuoteCalls();
    }
    const old = oldSearch(pools, amountIn);
    console.log(
      `  ${String(count).padStart(4)}    ${String(old.calls).padStart(9)}` +
      `    ${String(calls).padStart(9)}    ${String((old.calls / Number(calls)).toFixed(1) + "x").padStart(6)}` +
      `    ${String(receipt.gasUsed).padStart(9)}`
    );
  }

  /* ── 2. Price, against the old search and against the true optimum ───── */

  const markets = {
    "two even venues": [
      { reserveIn: 1_000_000n, reserveOut: 1_000_000n, fee: 30n },
      { reserveIn: 980_000n, reserveOut: 1_000_000n, fee: 30n },
    ],
    "deep + shallow + cheap": [
      { reserveIn: 1_000_000n, reserveOut: 1_000_000n, fee: 30n },
      { reserveIn: 640_000n, reserveOut: 655_000n, fee: 5n },
      { reserveIn: 310_000n, reserveOut: 300_000n, fee: 100n },
    ],
    "four comparable venues": [
      { reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n },
      { reserveIn: 390_000n, reserveOut: 395_000n, fee: 30n },
      { reserveIn: 380_000n, reserveOut: 385_000n, fee: 30n },
      { reserveIn: 370_000n, reserveOut: 380_000n, fee: 30n },
    ],
    "one dominant venue": [
      { reserveIn: 8_000_000n, reserveOut: 8_000_000n, fee: 30n },
      { reserveIn: 200_000n, reserveOut: 205_000n, fee: 30n },
      { reserveIn: 150_000n, reserveOut: 152_000n, fee: 100n },
    ],
  };

  console.log("\nOutput vs the old fixed-ratio search (bps of extra output)");
  console.log("  market                     size        old        new    vs old    vs optimum   segs");
  for (const [name, pools] of Object.entries(markets)) {
    const { quoteEngine } = await buildEngine(owner, tokenOut, pools);
    const parts = Number(await quoteEngine.splitParts());
    const maxSeg = Number(await quoteEngine.MAX_SEGMENTS());
    const threshold = await quoteEngine.extraSegmentBps();

    for (const amountIn of [20_000n, 100_000n, 300_000n]) {
      const [newOut, routeData] = await quoteEngine.quote.staticCall(
        tokenIn.target, tokenOut.target, amountIn,
      );
      const segs = abi.decode(["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], routeData)[0];
      const old = oldSearch(pools, amountIn);
      const best = optimum(pools, amountIn, parts, maxSeg);
      // A shortfall against the optimum is the extra-segment threshold declining a
      // segment, not a search that missed it — so it is only acceptable while it
      // stays under that threshold, and the run says so rather than leaving it to
      // be read as a defect.
      const gap = best === 0n ? 0n : ((best - newOut) * 10000n) / best;
      const note = gap > 0n ? (gap < threshold ? "gated" : "MISSED") : "";
      console.log(
        `  ${name.padEnd(24)} ${String(amountIn).padStart(7)}` +
        ` ${String(old.best).padStart(10)} ${String(newOut).padStart(10)}` +
        ` ${bps(newOut, old.best).padStart(9)} ${bps(newOut, best).padStart(13)}` +
        ` ${String(segs.length).padStart(6)}  ${note}`
      );
    }
  }

  /* ── 3. Execution gas by segment count ───────────────────────────────── */

  console.log("\nExecution gas by segment count");
  console.log("  segments    gas    per extra segment");
  const evenPools = [];
  for (let i = 0; i < 4; i++) {
    evenPools.push({ reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n });
  }
  const { quoteEngine: qe, router, adapters } = await buildEngine(owner, tokenOut, evenPools);
  const amountIn = 20_000n;
  await (await tokenIn.mint(user.address, amountIn * 20n)).wait();
  await (await tokenIn.connect(user).approve(router.target, hre.ethers.MaxUint256)).wait();

  let previous = 0n;
  for (let segments = 1; segments <= 4; segments++) {
    const share = Math.floor(10000 / segments);
    const route = abi.encode(
      ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"],
      [Array.from({ length: segments }, (_, i) => ({
        adapterIdx: i,
        bps: i === segments - 1 ? 10000 - share * (segments - 1) : share,
        data: "0x",
      }))],
    );
    // Warm the allowances and adapter storage first, so the figure reported is the
    // steady-state one a user pays rather than a first-swap number.
    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amountIn, 1n, user.address, ZERO, route, FAR_DEADLINE,
    )).wait();
    const receipt = await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amountIn, 1n, user.address, ZERO, route, FAR_DEADLINE,
    )).wait();
    const delta = previous === 0n ? 0n : receipt.gasUsed - previous;
    console.log(
      `  ${String(segments).padStart(6)}  ${String(receipt.gasUsed).padStart(7)}` +
      `    ${previous === 0n ? "" : String(delta).padStart(6)}`
    );
    previous = receipt.gasUsed;
  }
  void qe; void adapters;

  console.log("\nThe extra-segment threshold is what keeps a marginal split from being");
  console.log("taken: the allocator finds the best route at every segment count and");
  console.log("only steps up when the extra output clears QuoteEngine.extraSegmentBps.");
}

main().catch((error) => { console.error(error); process.exitCode = 1; });
