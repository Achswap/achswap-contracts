const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;
const COARSE_STEP_BPS = 1000;
const FINE_STEP_BPS = 100;
const FINE_WINDOW_BPS = 1000;
const FINE_CANDIDATE_LIMIT = 4;
const CONCURRENCY = 16;
const SPLIT_MIN_WHOLE_UNITS = 1000n;

const TOKENS = {
  ACHS: "0x45Bb5425f293bdd209c894364C462421FF5FfA48",
};

const ADAPTER_QUOTE_ABI = [
  "function quote(address tokenIn,address tokenOut,uint256 amountIn) returns (uint256 amountOut,bytes routeData)",
];

function readDeployment() {
  const deploymentPath = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  if (!fs.existsSync(deploymentPath)) throw new Error(`Deployment file not found: ${deploymentPath}`);
  return JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
}

function fmt(value, decimals = 18) {
  return hre.ethers.formatUnits(value, decimals);
}

function getSplitBpsValues(stepBps) {
  const values = [];
  for (let bps = stepBps; bps < 10000; bps += stepBps) values.push(bps);
  values.push(10000);
  return values;
}

function getFineBpsRange(centerBps, stepBps, windowBps) {
  const values = [];
  const start = Math.max(stepBps, Math.floor((centerBps - windowBps) / stepBps) * stepBps);
  const end = Math.min(10000 - stepBps, Math.ceil((centerBps + windowBps) / stepBps) * stepBps);
  for (let bps = start; bps <= end; bps += stepBps) {
    if (bps > 0 && bps < 10000) values.push(bps);
  }
  return values;
}

function amountForBps(amountIn, bps) {
  return (amountIn * BigInt(bps)) / 10000n;
}

function applyAggregatorFee(grossOut, feeBps) {
  return grossOut - (grossOut * feeBps) / 10000n;
}

function shouldRunSplitSearch(amountIn, decimals = 18) {
  return amountIn >= (10n ** BigInt(decimals)) * SPLIT_MIN_WHOLE_UNITS;
}

async function mapWithConcurrency(items, concurrency, worker) {
  const results = new Array(items.length);
  let nextIndex = 0;
  const runners = Array.from({ length: Math.min(concurrency, items.length) }, async () => {
    while (true) {
      const currentIndex = nextIndex;
      nextIndex += 1;
      if (currentIndex >= items.length) return;
      results[currentIndex] = await worker(items[currentIndex], currentIndex);
    }
  });
  await Promise.all(runners);
  return results;
}

async function quoteWithRetry(fn) {
  let lastError;
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      return await fn();
    } catch (error) {
      lastError = error;
      await new Promise((resolve) => setTimeout(resolve, 80 * (attempt + 1)));
    }
  }
  throw lastError;
}

function getLegAmounts(amountIn, legs) {
  let remaining = amountIn;
  return legs.map((leg, index) => {
    const segmentAmountIn = index === legs.length - 1 ? remaining : amountForBps(amountIn, leg.bps);
    remaining -= segmentAmountIn;
    return segmentAmountIn;
  });
}

function getCandidateKey(legs) {
  return legs.map((leg) => `${leg.adapter.adapterIdx}:${leg.bps}`).join("|");
}

function describeSegments(segments) {
  return segments.map((segment) => `${segment.protocol}:${segment.bps}bps`).join(" + ");
}

async function main() {
  const deployment = readDeployment();
  const c = deployment.contracts;
  const feeController = await hre.ethers.getContractAt("AchFeeController", c.feeController);
  const protocolFeeBps = await feeController.feeBps();
  const amountIn = hre.ethers.parseUnits(process.env.AMOUNT || "2343546789", 18);
  const tokenIn = process.env.TOKEN_IN || TOKENS.ACHS;
  const tokenOut = process.env.TOKEN_OUT || ZERO;
  const adapters = [
    { adapterIdx: 0, protocol: "V2", address: c.v2Adapter },
    { adapterIdx: 1, protocol: "V3", address: c.v3Adapter },
    { adapterIdx: 2, protocol: "V4", address: c.v4Adapter },
  ];

  const coarseBpsValues = getSplitBpsValues(COARSE_STEP_BPS);
  const adapterContracts = new Map();
  const quoteByAdapterAmount = new Map();
  const evaluatedCandidateKeys = new Set();
  let rpcQuoteCount = 0;

  const getQuoteAmountKey = (adapter, amount) => `${adapter.adapterIdx}:${amount.toString()}`;

  async function quoteAdapterAmount(adapter, segmentAmountIn) {
    if (segmentAmountIn <= 0n) return null;
    const key = getQuoteAmountKey(adapter, segmentAmountIn);
    let pending = quoteByAdapterAmount.get(key);
    if (!pending) {
      let contract = adapterContracts.get(adapter.adapterIdx);
      if (!contract) {
        contract = new hre.ethers.Contract(adapter.address, ADAPTER_QUOTE_ABI, hre.ethers.provider);
        adapterContracts.set(adapter.adapterIdx, contract);
      }
      rpcQuoteCount += 1;
      pending = quoteWithRetry(() => contract.quote.staticCall(tokenIn, tokenOut, segmentAmountIn))
        .then((quote) => {
          const amountOut = quote[0];
          const routeData = quote[1];
          if (amountOut <= 0n || !routeData || routeData === "0x") return null;
          return { adapterIdx: adapter.adapterIdx, protocol: adapter.protocol, amountIn: segmentAmountIn, amountOut, routeData };
        })
        .catch(() => null);
      quoteByAdapterAmount.set(key, pending);
    }
    return pending;
  }

  async function preloadAmounts(pairs) {
    const seen = new Set();
    const tasks = [];
    for (const pair of pairs) {
      const key = getQuoteAmountKey(pair.adapter, pair.amount);
      if (seen.has(key)) continue;
      seen.add(key);
      tasks.push(async () => { await quoteAdapterAmount(pair.adapter, pair.amount); });
    }
    await mapWithConcurrency(tasks, CONCURRENCY, (task) => task());
  }

  async function getCachedQuote(adapter, amount) {
    const pending = quoteByAdapterAmount.get(getQuoteAmountKey(adapter, amount));
    return pending ? await pending : quoteAdapterAmount(adapter, amount);
  }

  const candidates = [];
  let bestCandidate = null;
  async function consider(legs) {
    const key = getCandidateKey(legs);
    if (evaluatedCandidateKeys.has(key)) return;
    evaluatedCandidateKeys.add(key);
    const amounts = getLegAmounts(amountIn, legs);
    let grossOut = 0n;
    for (let i = 0; i < legs.length; i++) {
      const quote = await getCachedQuote(legs[i].adapter, amounts[i]);
      if (!quote) return;
      grossOut += quote.amountOut;
    }
    const candidate = { grossOut, legs };
    candidates.push(candidate);
    if (!bestCandidate || grossOut > bestCandidate.grossOut) bestCandidate = candidate;
  }

  console.log(`Frontend optimizer smoke: ${tokenIn} -> ${tokenOut}`);
  console.log(`Input: ${amountIn} (${fmt(amountIn)} ACHS)`);
  console.log(`Grid: coarse ${COARSE_STEP_BPS}bps, fine ${FINE_STEP_BPS}bps around top ${FINE_CANDIDATE_LIMIT}, concurrency ${CONCURRENCY}`);

  const startedAt = Date.now();
  await preloadAmounts(adapters.map((adapter) => ({ adapter, amount: amountIn })));

  for (const adapter of adapters) await consider([{ adapter, bps: 10000 }]);

  if (shouldRunSplitSearch(amountIn)) {
    await preloadAmounts(adapters.flatMap((adapter) => coarseBpsValues
      .filter((bps) => bps < 10000)
      .map((bps) => ({ adapter, amount: amountForBps(amountIn, bps) }))));

    const splitBpsValues = coarseBpsValues.filter((bps) => bps < 10000);
    for (let i = 0; i < adapters.length; i++) {
      for (let j = i + 1; j < adapters.length; j++) {
        for (const bpsA of splitBpsValues) {
          await consider([{ adapter: adapters[i], bps: bpsA }, { adapter: adapters[j], bps: 10000 - bpsA }]);
        }
      }
    }

    for (let i = 0; i < adapters.length; i++) {
      for (let j = i + 1; j < adapters.length; j++) {
        for (let k = j + 1; k < adapters.length; k++) {
          for (const bpsA of splitBpsValues) {
            for (const bpsB of splitBpsValues) {
              if (bpsA + bpsB >= 10000) continue;
              await consider([
                { adapter: adapters[i], bps: bpsA },
                { adapter: adapters[j], bps: bpsB },
                { adapter: adapters[k], bps: 10000 - bpsA - bpsB },
              ]);
            }
          }
        }
      }
    }

    const fineCandidates = [];
    const fineCandidateKeys = new Set();
    const addFineCandidate = (legs) => {
      const key = getCandidateKey(legs);
      if (evaluatedCandidateKeys.has(key) || fineCandidateKeys.has(key)) return;
      fineCandidateKeys.add(key);
      fineCandidates.push(legs);
    };

    for (const candidate of candidates
      .sort((a, b) => a.grossOut > b.grossOut ? -1 : a.grossOut < b.grossOut ? 1 : 0)
      .slice(0, FINE_CANDIDATE_LIMIT)) {
      const legs = candidate.legs;
      if (legs.length === 2) {
        for (const bpsA of getFineBpsRange(legs[0].bps, FINE_STEP_BPS, FINE_WINDOW_BPS)) {
          addFineCandidate([{ adapter: legs[0].adapter, bps: bpsA }, { adapter: legs[1].adapter, bps: 10000 - bpsA }]);
        }
      } else if (legs.length === 3) {
        for (const bpsA of getFineBpsRange(legs[0].bps, 500, FINE_WINDOW_BPS)) {
          for (const bpsB of getFineBpsRange(legs[1].bps, 500, FINE_WINDOW_BPS)) {
            const bpsC = 10000 - bpsA - bpsB;
            if (bpsC <= 0) continue;
            addFineCandidate([
              { adapter: legs[0].adapter, bps: bpsA },
              { adapter: legs[1].adapter, bps: bpsB },
              { adapter: legs[2].adapter, bps: bpsC },
            ]);
          }
        }
      }
    }

    await preloadAmounts(fineCandidates.flatMap((legs) => {
      const amounts = getLegAmounts(amountIn, legs);
      return legs.map((leg, index) => ({ adapter: leg.adapter, amount: amounts[index] }));
    }));
    for (const legs of fineCandidates) await consider(legs);
  }

  if (!bestCandidate) throw new Error("No off-chain aggregator candidate built");

  const amounts = getLegAmounts(amountIn, bestCandidate.legs);
  let grossOut = 0n;
  const routeSegments = [];
  const segmentInfos = [];
  for (let i = 0; i < bestCandidate.legs.length; i++) {
    const leg = bestCandidate.legs[i];
    const quote = await quoteAdapterAmount(leg.adapter, amounts[i]);
    if (!quote) throw new Error(`Selected ${leg.adapter.protocol} leg no longer quotes`);
    grossOut += quote.amountOut;
    routeSegments.push([leg.adapter.adapterIdx, leg.bps, quote.routeData]);
    segmentInfos.push({ protocol: leg.adapter.protocol, bps: leg.bps });
  }

  const netOut = applyAggregatorFee(grossOut, protocolFeeBps);
  const routeData = hre.ethers.AbiCoder.defaultAbiCoder().encode(
    ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"],
    [routeSegments],
  );
  console.log(`Completed in ${Date.now() - startedAt}ms with ${rpcQuoteCount} unique adapter quote calls`);
  console.log(`Best aggregator gross: ${grossOut} (${fmt(grossOut)})`);
  console.log(`Best aggregator net:   ${netOut} (${fmt(netOut)}) at ${protocolFeeBps} bps`);
  console.log(`Best aggregator legs:  ${describeSegments(segmentInfos)}`);
  console.log(`Route bytes: ${(routeData.length - 2) / 2}`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
