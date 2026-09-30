const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const FAR_DEADLINE = 9999999999n;

/**
 * Routing quality, checked against an independently computed answer.
 *
 * The rest of the suite checks that a route is encoded, validated and executed
 * correctly. These tests check something different: that the route chosen is a good
 * one. They price real constant-product pools, work out the best possible split by
 * brute force in JavaScript, and require the engine to find it — rather than
 * asserting whatever the engine happens to return today.
 */

let nonce = 0;

async function deploy(name, args = []) {
  const factory = await ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

async function deployCore(feeRecipient) {
  const feeController = await deploy("AchFeeController", [feeRecipient]);
  const vault = await deploy("AchVault");
  const quoteEngine = await deploy("AchQuoteEngine", [feeController.target]);
  const router = await deploy("AchExecutionRouter", [
    quoteEngine.target, vault.target, feeController.target,
  ]);
  await (await vault.setRouter(router.target)).wait();
  await (await quoteEngine.setRouter(router.target)).wait();
  return { feeController, vault, quoteEngine, router };
}

async function register(quoteEngine, adapter) {
  nonce += 1;
  await (await quoteEngine.addAdapterWithMetadata(
    adapter.target, 1,
    ethers.id(`SOURCE_${nonce}`),
    ethers.id(`DOMAIN_${nonce}`),
    ZERO, ZERO, ZERO, ZERO,
  )).wait();
}

function decodeSegments(routeData) {
  return abi.decode(["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], routeData)[0];
}

/** Mirrors MockCurveAdapter.amountOut exactly, including its truncation. */
function curveOut(amountIn, pool) {
  if (amountIn === 0n) return 0n;
  const inAfterFee = (amountIn * (10000n - pool.fee)) / 10000n;
  const out = (pool.reserveOut * inAfterFee) / (pool.reserveIn + inAfterFee);
  return out >= pool.reserveOut ? 0n : out;
}

/**
 * Every way to divide `parts` among the pools, scored. Deliberately exhaustive
 * rather than another dynamic program: checking the engine's DP against a DP of my
 * own would only prove the two agree, not that either is right.
 */
function bestSplitByEnumeration(pools, amountIn, parts, maxSegments) {
  const partAmount = (p) => (p === parts ? amountIn : (amountIn * BigInt(p)) / BigInt(parts));
  let best = { out: 0n, alloc: null };

  const walk = (index, left, used, alloc) => {
    if (index === pools.length) {
      if (left !== 0) return;
      let total = 0n;
      for (let i = 0; i < pools.length; i++) {
        if (alloc[i] === 0) continue;
        const out = curveOut(partAmount(alloc[i]), pools[i]);
        if (out === 0n) return; // a pool that cannot fill its slice invalidates the split
        total += out;
      }
      if (total > best.out) best = { out: total, alloc: alloc.slice() };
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

/**
 * The search this engine used to run: every pair against nine fixed ratios and
 * every triple against nine hand-picked ones. Reproduced here so the improvement is
 * measured against the real previous behaviour rather than asserted.
 */
const OLD_SPLITS_2 = [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000];
const OLD_SPLITS_3 = [
  [3334, 3333], [5000, 2500], [2500, 5000], [6000, 2000], [2000, 6000],
  [2000, 4000], [4000, 2000], [1000, 4500], [4500, 1000],
];

function oldAlgorithmBest(pools, amountIn) {
  let best = 0n;
  let calls = 0;
  const quote = (pool, amt) => { calls += 1; return curveOut(amt, pool); };

  for (const pool of pools) {
    const out = quote(pool, amountIn);
    if (out > best) best = out;
  }

  for (let a = 0; a < pools.length; a++) {
    for (let b = a + 1; b < pools.length; b++) {
      for (const bA of OLD_SPLITS_2) {
        const inA = (amountIn * BigInt(bA)) / 10000n;
        const oA = quote(pools[a], inA);
        const oB = quote(pools[b], amountIn - inA);
        if (oA === 0n || oB === 0n) continue;
        if (oA + oB > best) best = oA + oB;
      }
    }
  }

  for (let a = 0; a < pools.length; a++) {
    for (let b = a + 1; b < pools.length; b++) {
      for (let c = b + 1; c < pools.length; c++) {
        for (const [bA, bB] of OLD_SPLITS_3) {
          const inA = (amountIn * BigInt(bA)) / 10000n;
          const inB = (amountIn * BigInt(bB)) / 10000n;
          const oA = quote(pools[a], inA);
          const oB = quote(pools[b], inB);
          const oC = quote(pools[c], amountIn - inA - inB);
          if (oA === 0n || oB === 0n || oC === 0n) continue;
          if (oA + oB + oC > best) best = oA + oB + oC;
        }
      }
    }
  }

  return { best, calls };
}

/** Deploy `specs` pools as registered sources and return them with their adapters. */
async function poolSetup(quoteEngine, tokenOut, specs) {
  const adapters = [];
  for (const spec of specs) {
    const adapter = await deploy("MockCurveAdapter", [tokenOut.target]);
    await (await adapter.setPool(spec.reserveIn, spec.reserveOut, spec.fee)).wait();
    await (await tokenOut.mint(adapter.target, spec.reserveOut)).wait();
    await register(quoteEngine, adapter);
    adapters.push(adapter);
  }
  return adapters;
}

describe("routing quality", function () {
  it("finds the best split a fine grid allows, not the best of a few fixed ratios", async function () {
    const [owner] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine } = await deployCore(owner.address);

    // Three venues of deliberately awkward relative depth, so the best division
    // does not land on a round number and a coarse grid has to miss it.
    const pools = [
      { reserveIn: 1_000_000n, reserveOut: 1_000_000n, fee: 30n },
      { reserveIn: 640_000n, reserveOut: 655_000n, fee: 5n },
      { reserveIn: 310_000n, reserveOut: 300_000n, fee: 100n },
    ];
    await poolSetup(quoteEngine, tokenOut, pools);

    const amountIn = 120_000n;
    const parts = Number(await quoteEngine.splitParts());
    const maxSegments = Number(await quoteEngine.MAX_SEGMENTS());

    const [engineOut] = await quoteEngine.quote.staticCall(tokenIn.target, tokenOut.target, amountIn);
    const optimum = bestSplitByEnumeration(pools, amountIn, parts, maxSegments);
    const old = oldAlgorithmBest(pools, amountIn);

    // The allocator searches every division of the trade, so it must reach the
    // optimum over its own grid. Rounding when parts convert to bps can cost a
    // wei or two per segment; nothing beyond that is acceptable.
    assert.ok(
      engineOut >= optimum.out - BigInt(maxSegments),
      `engine ${engineOut} should reach the grid optimum ${optimum.out}`,
    );
    assert.ok(engineOut > old.best, `engine ${engineOut} should beat old grid search ${old.best}`);

    console.log(`        old grid ${old.best}  ->  allocator ${engineOut}  (optimum ${optimum.out})`);
  });

  it("beats the old search on cost as well as on price", async function () {
    const [owner] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine } = await deployCore(owner.address);

    const pools = [];
    for (let i = 0; i < 8; i++) {
      pools.push({ reserveIn: 900_000n + BigInt(i) * 70_000n, reserveOut: 1_000_000n, fee: 30n });
    }
    const adapters = await poolSetup(quoteEngine, tokenOut, pools);

    const amountIn = 150_000n;
    // Counters only survive a real transaction, so the quote is sent rather than
    // simulated; the return value is read separately with staticCall.
    await (await quoteEngine.quote(tokenIn.target, tokenOut.target, amountIn)).wait();

    let discovery = 0n;
    let sizing = 0n;
    for (const adapter of adapters) {
      discovery += await adapter.quoteCalls();
      sizing += await adapter.pathQuoteCalls();
    }
    const total = discovery + sizing;
    const old = oldAlgorithmBest(pools, amountIn);

    assert.ok(
      total < BigInt(old.calls),
      `new search made ${total} adapter calls, old made ${old.calls}`,
    );
    console.log(
      `        8 sources: old ${old.calls} adapter quotes  ->  new ${total} ` +
      `(${discovery} discovery + ${sizing} sizing)`,
    );
  });

  it("declines a split that does not earn back the gas of another segment", async function () {
    const [owner] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine } = await deployCore(owner.address);

    // Two deep pools and a trade small against them: splitting genuinely helps, but
    // by about 10 bps — under the 15 bps an extra adapter call has to earn.
    await poolSetup(quoteEngine, tokenOut, [
      { reserveIn: 500_000_000n, reserveOut: 500_000_000n, fee: 30n },
      { reserveIn: 500_000_000n, reserveOut: 500_000_000n, fee: 30n },
    ]);

    const amountIn = 1_000_000n;
    const [gatedOut, gatedRoute] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, amountIn,
    );
    assert.equal(decodeSegments(gatedRoute).length, 1, "a sliver of output is not worth a segment");

    // Drop the bar to zero and the same trade splits, which is what proves the
    // single-segment answer above was the threshold at work and not an inability
    // to find the split.
    await (await quoteEngine.setSearchParams(20, 6, 0, 5000)).wait();
    const [openOut, openRoute] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, amountIn,
    );
    assert.equal(decodeSegments(openRoute).length, 2);
    assert.ok(openOut >= gatedOut);
    assert.ok(
      openOut - gatedOut < (gatedOut * 15n) / 10000n,
      "the improvement the gate refused should be smaller than the gate",
    );
  });

  it("routes a four-way split end to end", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { vault, quoteEngine, router } = await deployCore(owner.address);

    // Four comparable venues: with no single deep pool to prefer, spreading across
    // all four is worth more than concentrating, so a fourth segment earns its keep.
    await poolSetup(quoteEngine, tokenOut, [
      { reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n },
      { reserveIn: 390_000n, reserveOut: 395_000n, fee: 30n },
      { reserveIn: 380_000n, reserveOut: 385_000n, fee: 30n },
      { reserveIn: 370_000n, reserveOut: 380_000n, fee: 30n },
    ]);

    const amountIn = 200_000n;
    const [grossOut, routeData] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, amountIn,
    );
    const segments = decodeSegments(routeData);
    assert.equal(segments.length, 4, "expected the allocator to use all four venues");
    assert.equal(segments.reduce((sum, s) => sum + Number(s.bps), 0), 10000);

    await (await tokenIn.mint(user.address, amountIn)).wait();
    await (await tokenIn.connect(user).approve(router.target, amountIn)).wait();
    const feeBps = await quoteEngine.protocolFeeBps();
    const expectedNet = grossOut - (grossOut * feeBps) / 10000n;

    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amountIn, expectedNet,
      user.address, ZERO, routeData, FAR_DEADLINE,
    )).wait();

    // The quote has to be a figure the route delivers, not an estimate.
    assert.equal(await tokenOut.balanceOf(user.address), expectedNet);
    assert.equal(await tokenOut.balanceOf(vault.target), grossOut - expectedNet);
  });

  it("rejects a fifth segment at execution", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine, router } = await deployCore(owner.address);
    const adapters = await poolSetup(quoteEngine, tokenOut, [
      { reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n },
      { reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n },
      { reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n },
      { reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n },
      { reserveIn: 400_000n, reserveOut: 400_000n, fee: 30n },
    ]);

    const forged = abi.encode(
      ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"],
      [adapters.map((_, i) => ({ adapterIdx: i, bps: i === 4 ? 2000 : 2000, data: "0x" }))],
    );
    await (await tokenIn.mint(user.address, 10_000n)).wait();
    await (await tokenIn.connect(user).approve(router.target, 10_000n)).wait();

    let reverted = false;
    try {
      await router.connect(user).swap(
        tokenIn.target, tokenOut.target, 10_000n, 1n,
        user.address, ZERO, forged, FAR_DEADLINE,
      );
    } catch (error) {
      reverted = true;
      assert.match(String(error.message), /bad route/);
    }
    assert.ok(reverted, "a five-segment route must not execute");
  });

  it("sizes a source that cannot fill the whole trade", async function () {
    const [owner] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine } = await deployCore(owner.address);

    // The second source refuses anything above 250k, the way a V3 quoter reverts
    // once it runs out of ticks or a V4 pool rejects a partial fill. It cannot quote
    // the whole trade, but it is the better home for part of it — and dropping it
    // for failing the full-size quote would leave that value on the table.
    const pools = [
      { reserveIn: 5_000_000n, reserveOut: 5_000_000n, fee: 30n },
      { reserveIn: 2_000_000n, reserveOut: 2_400_000n, fee: 30n, maxAmountIn: 250_000n },
    ];
    const adapters = await poolSetup(quoteEngine, tokenOut, pools);
    await (await adapters[1].setMaxAmountIn(pools[1].maxAmountIn)).wait();

    const amountIn = 400_000n;
    assert.equal(
      await adapters[1].amountOut(amountIn), 0n,
      "the capped source must refuse the full size",
    );

    const [engineOut, routeData] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, amountIn,
    );
    const segments = decodeSegments(routeData);
    assert.equal(segments.length, 2, "the shallow pool should still take a slice");
    assert.ok(engineOut > curveOut(amountIn, pools[0]), "the split should beat the deep pool alone");
  });

  it("keeps two adapters over the same pools out of one route", async function () {
    const [owner] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine } = await deployCore(owner.address);

    // Same liquidity reached two ways. Splitting across both would count the same
    // depth twice and quote output that is not there.
    const domain = ethers.id("SHARED_POOLS");
    for (let i = 0; i < 2; i++) {
      const adapter = await deploy("MockCurveAdapter", [tokenOut.target]);
      await (await adapter.setPool(500_000n, 500_000n, 30n)).wait();
      await (await tokenOut.mint(adapter.target, 500_000n)).wait();
      await (await quoteEngine.addAdapterWithMetadata(
        adapter.target, 1, ethers.id(`SHARED_SOURCE_${i}`), domain, ZERO, ZERO, ZERO, ZERO,
      )).wait();
    }

    const [out, routeData] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, 100_000n,
    );
    assert.equal(decodeSegments(routeData).length, 1);
    assert.equal(out, curveOut(100_000n, { reserveIn: 500_000n, reserveOut: 500_000n, fee: 30n }));
  });

  it("routes adapters that cannot price a known path", async function () {
    const [owner] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine } = await deployCore(owner.address);

    // MockNoPathQuoteAdapter answers quote() but not quoteOnPath(), the case of an
    // older adapter registered alongside newer ones. It must still be split into,
    // via the full-search fallback.
    const plain = await deploy("MockNoPathQuoteAdapter", [tokenOut.target]);
    await (await plain.setPool(600_000n, 600_000n, 30n)).wait();
    await (await tokenOut.mint(plain.target, 600_000n)).wait();
    await register(quoteEngine, plain);
    assert.equal((await quoteEngine.adapters(0)).pathQuote, false);

    const curve = await deploy("MockCurveAdapter", [tokenOut.target]);
    await (await curve.setPool(600_000n, 600_000n, 30n)).wait();
    await (await tokenOut.mint(curve.target, 600_000n)).wait();
    await register(quoteEngine, curve);
    assert.equal((await quoteEngine.adapters(1)).pathQuote, true);

    const amountIn = 150_000n;
    const [out, routeData] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, amountIn,
    );
    assert.equal(decodeSegments(routeData).length, 2, "both sources should be used");
    const pool = { reserveIn: 600_000n, reserveOut: 600_000n, fee: 30n };
    assert.ok(out > curveOut(amountIn, pool), "the split should beat either pool alone");
  });

  it("never quotes a native split the adapter would refuse to execute", async function () {
    const [owner] = await ethers.getSigners();
    const { quoteEngine } = await deployCore(owner.address);
    const canonicalUsdc = await deploy("MockERC20", ["Arc USDC", "USDC", 6]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const scale = 1_000_000_000_000n; // 18-decimal native, 6-decimal ERC-20

    // Two independent native sources over the same canonical USDC.
    const adapters = [];
    for (let i = 0; i < 2; i++) {
      const dex = await deploy("MockV2Router");
      const factory = await deploy("MockV2Factory");
      const adapter = await deploy("AchV2NativeTokenAdapter", [
        dex.target, factory.target, canonicalUsdc.target, scale,
      ]);
      await (await factory.setPair(canonicalUsdc.target, tokenOut.target, dex.target)).wait();
      await register(quoteEngine, adapter);
      adapters.push({ adapter, dex });
    }

    // A whole number of 6-decimal units, so the full trade prices — but an odd one,
    // so no slice of it is a whole unit. The adapters require native input to divide
    // by the scale exactly (execute() reverts otherwise), so the engine must not hand
    // back a split built from amounts like these.
    const amountIn = 3_333_333n * scale;
    const path = [canonicalUsdc.target, tokenOut.target];
    for (const { dex } of adapters) {
      // Only the full size is priced, in whole units.
      await (await dex.setQuote(path, amountIn / scale, 7_000_000n)).wait();
    }

    const [out, routeData] = await quoteEngine.quote.staticCall(ZERO, tokenOut.target, amountIn);
    const segments = decodeSegments(routeData);
    assert.equal(segments.length, 1, "a native split on a non-divisible amount must not be quoted");
    assert.equal(out, 7_000_000n);

    // And the property that makes that safe: every slice the split search would have
    // used prices as nothing, so the allocator can never assemble one.
    const parts = Number(await quoteEngine.splitParts());
    for (let p = 1; p < parts; p++) {
      const slice = (amountIn * BigInt(p)) / BigInt(parts);
      if (slice % scale === 0n) continue;
      const [sliceOut] = await adapters[0].adapter.quote.staticCall(ZERO, tokenOut.target, slice);
      assert.equal(sliceOut, 0n, `slice ${slice} is not a whole unit and must not price`);
    }
  });

  it("searches three-pool V3 routes only when asked to", async function () {
    const wrapped = await deploy("MockWUSDC");
    const v3Router = await deploy("MockV3Router");
    const v3Factory = await deploy("MockV3Factory");
    const quoter = await deploy("MockQuoterV2");
    const adapter = await deploy("AchV3Adapter", [
      v3Router.target, v3Factory.target, quoter.target, wrapped.target,
    ]);

    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const midOne = await deploy("MockERC20", ["Mid1", "M1", 18]);
    const midTwo = await deploy("MockERC20", ["Mid2", "M2", 18]);
    await (await adapter.addIntermediate(midOne.target)).wait();
    await (await adapter.addIntermediate(midTwo.target)).wait();

    // A chain that only completes through both intermediates: in -> m1 -> m2 -> out.
    // Nothing reaches `out` in fewer pools, so a two-pool search finds no route
    // at all and a three-pool search finds this one.
    const pool = "0x0000000000000000000000000000000000000009";
    await (await v3Factory.setPool(tokenIn.target, midOne.target, 3000, pool)).wait();
    await (await v3Factory.setPool(midOne.target, midTwo.target, 3000, pool)).wait();
    await (await v3Factory.setPool(midTwo.target, tokenOut.target, 3000, pool)).wait();
    await (await quoter.setCompoundPerHop(true)).wait();

    assert.equal(await adapter.maxHops(), 2n);
    const [twoHopOut] = await adapter.quote.staticCall(tokenIn.target, tokenOut.target, 1_000n);
    assert.equal(twoHopOut, 0n, "no route exists within two pools");

    await (await adapter.setMaxHops(3)).wait();
    const [threeHopOut, routeData] = await adapter.quote.staticCall(
      tokenIn.target, tokenOut.target, 1_000n,
    );
    assert.ok(threeHopOut > 0n, "the three-pool route should be found");

    const [path, fees] = abi.decode(["address[]", "uint24[]", "tuple(uint24 fee,uint16 bps)[]"], routeData);
    assert.deepEqual(
      path.map((a) => a.toLowerCase()),
      [tokenIn.target, midOne.target, midTwo.target, tokenOut.target].map((a) => a.toLowerCase()),
    );
    assert.equal(fees.length, 3, "one fee per pool");

    // Pricing that route at another size must agree with quoting it directly.
    const [halfOut] = await adapter.quote.staticCall(tokenIn.target, tokenOut.target, 500n);
    assert.equal(
      await adapter.quoteOnPath.staticCall(tokenIn.target, tokenOut.target, 500n, routeData),
      halfOut,
    );

    let reverted = false;
    try {
      await adapter.setMaxHops(4);
    } catch (error) {
      reverted = true;
      assert.match(String(error.message), /hops/);
    }
    assert.ok(reverted, "maxHops is capped at three pools");
  });

  it("survives a discount asset that burns every drop of gas it is given", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { feeController, quoteEngine, router } = await deployCore(owner.address);
    await poolSetup(quoteEngine, tokenOut, [
      { reserveIn: 1_000_000n, reserveOut: 1_000_000n, fee: 30n },
    ]);

    const bomb = await deploy("MockGasBomb");
    await (await feeController.addDiscountTier(bomb.target, 0, 0, 1n, 5000)).wait();

    // The tier simply fails to match rather than reverting the read.
    assert.equal(await feeController.feeBpsFor(user.address), 30n);

    const amountIn = 100_000n;
    const [grossOut, routeData] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, amountIn,
    );
    await (await tokenIn.mint(user.address, amountIn)).wait();
    await (await tokenIn.connect(user).approve(router.target, amountIn)).wait();
    const expectedNet = grossOut - (grossOut * 30n) / 10000n;

    // The gas limit is the whole point of this test. A staticcall forwards 63/64 of
    // the gas remaining, so under a block-sized limit the 1/64 left behind is still
    // plenty to finish the swap and the bomb looks harmless. A wallet does not send
    // block-sized limits — it estimates and adds a small buffer — and at that size
    // the 1/64 remainder is not enough to finish. This runs at a realistic limit, so
    // removing the ceiling in AchFeeController._holds makes it fail.
    const receipt = await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amountIn, expectedNet,
      user.address, ZERO, routeData, FAR_DEADLINE,
      { gasLimit: 400_000 },
    )).wait();

    assert.equal(receipt.status, 1, "the swap must survive a hostile discount asset");
    assert.equal(await tokenOut.balanceOf(user.address), expectedNet);
  });

  it("validates search parameters", async function () {
    const [owner, stranger] = await ethers.getSigners();
    const { quoteEngine } = await deployCore(owner.address);

    assert.equal(await quoteEngine.splitParts(), 20n);
    assert.equal(await quoteEngine.splitCandidates(), 6n);
    assert.equal(await quoteEngine.extraSegmentBps(), 15n);
    assert.equal(await quoteEngine.probeBps(), 5000n);

    const rejects = async (args, expected) => {
      let reverted = false;
      try {
        await quoteEngine.setSearchParams(...args);
      } catch (error) {
        reverted = true;
        assert.match(String(error.message), new RegExp(expected));
      }
      assert.ok(reverted, `expected ${expected} for ${args}`);
    };

    // 3 does not divide 10000, so parts could not convert to exact bps.
    await rejects([3, 6, 15, 5000], "parts divisor");
    await rejects([64, 6, 15, 5000], "parts");
    await rejects([20, 9, 15, 5000], "candidates");
    await rejects([20, 6, 1001, 5000], "extra segment");
    await rejects([20, 6, 15, 10000], "probe");
    await rejects([20, 6, 15, 0], "probe");

    let reverted = false;
    try {
      await quoteEngine.connect(stranger).setSearchParams(10, 4, 20, 4000);
    } catch (error) {
      reverted = true;
      assert.match(String(error.message), /not owner/);
    }
    assert.ok(reverted);

    await (await quoteEngine.setSearchParams(10, 4, 20, 4000)).wait();
    assert.equal(await quoteEngine.splitParts(), 10n);
    assert.equal(await quoteEngine.splitCandidates(), 4n);
    assert.equal(await quoteEngine.extraSegmentBps(), 20n);
    assert.equal(await quoteEngine.probeBps(), 4000n);
  });

  it("finds the same V2 paths after connectivity pruning", async function () {
    const [owner] = await ethers.getSigners();
    const wrapped = await deploy("MockWUSDC");
    const v2Router = await deploy("MockV2Router");
    const v2Factory = await deploy("MockV2Factory");
    const adapter = await deploy("AchV2Adapter", [v2Router.target, v2Factory.target, wrapped.target]);

    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const mid = await deploy("MockERC20", ["Mid", "MID", 18]);
    const decoy = await deploy("MockERC20", ["Decoy", "DEC", 18]);

    await (await adapter.addIntermediate(mid.target)).wait();
    await (await adapter.addIntermediate(decoy.target)).wait();

    // Only the two-hop path through `mid` is connected end to end. `decoy` links to
    // the input but nowhere else, which is exactly the case the connectivity map is
    // meant to discard before paying for a price quote.
    await (await v2Factory.setPair(tokenIn.target, mid.target, v2Router.target)).wait();
    await (await v2Factory.setPair(mid.target, tokenOut.target, v2Router.target)).wait();
    await (await v2Factory.setPair(tokenIn.target, decoy.target, v2Router.target)).wait();

    const hopPath = [tokenIn.target, mid.target, tokenOut.target];
    await (await v2Router.setQuote(hopPath, 10_000n, 19_000n)).wait();
    await (await v2Router.setQuote(hopPath, 5_000n, 9_600n)).wait();

    const [out, routeData] = await adapter.quote.staticCall(tokenIn.target, tokenOut.target, 10_000n);
    assert.ok(out > 0n, "the connected two-hop path must still be found");
    const path = abi.decode(["address[]"], routeData)[0];
    assert.deepEqual(
      path.map((a) => a.toLowerCase()),
      [tokenIn.target, mid.target, tokenOut.target].map((a) => a.toLowerCase()),
    );

    // Pricing that same path at another size must agree with quoting it directly.
    const [halfOut] = await adapter.quote.staticCall(tokenIn.target, tokenOut.target, 5_000n);
    const onPath = await adapter.quoteOnPath.staticCall(
      tokenIn.target, tokenOut.target, 5_000n, routeData,
    );
    assert.equal(onPath, halfOut);

    // A path that does not start and end where the caller says prices as nothing.
    const forged = abi.encode(["address[]"], [[mid.target, tokenOut.target]]);
    assert.equal(
      await adapter.quoteOnPath.staticCall(tokenIn.target, tokenOut.target, 5_000n, forged),
      0n,
    );
  });
});
