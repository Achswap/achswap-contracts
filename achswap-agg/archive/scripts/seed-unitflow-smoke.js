// One-time, resumable UnitFlow pool seed and direct round-trip validation on Arc.
// Broadcasts only with UNITFLOW_SEND=1. It never deploys or registers an adapter.
const fs = require("fs");
const path = require("path");
const assert = require("node:assert/strict");
const { ethers: e } = require("hardhat");

const U = "0x3600000000000000000000000000000000000000";
const K = "0x7555A09d2a6798fd863C014d54226E15b45B5085";
const F = "0xc9719bF56c4C22BaA1549885B03F38a04897ff10";
const R = "0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6";
const Q = "0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08";
const N = "0x771AB382ca3770416D2C71E076fc6C3760Bb0ccf";
const FILE = path.join(__dirname, "../reports/unitflow-v3-seed-and-swaps.json");
const FEE = 3000;
const USDC_CAP = 25_000n; // exactly 0.025 USDC
const KTEST_LIQUIDITY = 40_000_000_000_000n;
const KTEST_SWAP = 10_000_000_000n;
const USDC_SWAP = 5n;
const TOKEN_ABI = [
  "function balanceOf(address) view returns(uint256)",
  "function allowance(address,address) view returns(uint256)",
  "function approve(address,uint256) returns(bool)",
  "function decimals() view returns(uint8)",
];
const stringify = (value) => JSON.stringify(value, (_, item) =>
  typeof item === "bigint" ? item.toString() : item, 2);

function sqrt(value) {
  if (value < 2n) return value;
  let x = value;
  let y = (x + 1n) / 2n;
  while (y < x) { x = y; y = (x + value / x) / 2n; }
  return x;
}

async function main() {
  assert.equal((await e.provider.getNetwork()).chainId, 5042n, "Arc mainnet required");
  const [signer] = await e.getSigners();
  const live = process.env.UNITFLOW_SEND === "1";
  const report = fs.existsSync(FILE) ? JSON.parse(fs.readFileSync(FILE, "utf8")) : {
    chainId: 5042,
    wallet: signer.address,
    factory: F,
    router: R,
    quoter: Q,
    positionManager: N,
    transactions: {},
  };
  assert.equal(report.wallet, signer.address);
  const save = () => {
    fs.mkdirSync(path.dirname(FILE), { recursive: true });
    fs.writeFileSync(FILE, stringify(report) + "\n");
  };

  async function waitReceipt(hash) {
    const until = Date.now() + 60_000;
    do {
      const receipt = await e.provider.getTransactionReceipt(hash);
      if (receipt) return receipt;
      await new Promise((resolve) => setTimeout(resolve, 1_000));
    } while (Date.now() < until);
    throw new Error(`Pending tx ${hash}; rerun to resume`);
  }

  for (const saved of Object.values(report.transactions)) {
    if (saved.status !== undefined) continue;
    const receipt = await waitReceipt(saved.hash);
    Object.assign(saved, {
      status: receipt.status,
      blockNumber: receipt.blockNumber,
      gasUsed: receipt.gasUsed.toString(),
      gasCostNative: e.formatEther(receipt.gasUsed * receipt.gasPrice),
    });
    save();
    assert.equal(receipt.status, 1, `Recorded transaction reverted: ${saved.hash}`);
  }

  async function send(label, method, args) {
    let saved = report.transactions[label];
    if (saved?.status === 1) return e.provider.getTransactionReceipt(saved.hash);
    if (!saved) {
      assert.ok(live, "Simulation only; set UNITFLOW_SEND=1 to broadcast");
      await method.staticCall(...args);
      const gas = await method.estimateGas(...args);
      const tx = await method(...args, { gasLimit: gas * 125n / 100n });
      saved = report.transactions[label] = { hash: tx.hash };
      save();
      console.log(label, tx.hash);
    }
    const receipt = await waitReceipt(saved.hash);
    Object.assign(saved, {
      status: receipt.status,
      blockNumber: receipt.blockNumber,
      gasUsed: receipt.gasUsed.toString(),
      gasCostNative: e.formatEther(receipt.gasUsed * receipt.gasPrice),
    });
    save();
    assert.equal(receipt.status, 1, `${label} reverted`);
    return receipt;
  }

  const usdc = new e.Contract(U, TOKEN_ABI, signer);
  const ktest = new e.Contract(K, TOKEN_ABI, signer);
  assert.equal(await usdc.decimals(), 6n);
  assert.equal(await ktest.decimals(), 18n);
  const factory = new e.Contract(F, ["function getPool(address,address,uint24) view returns(address)"], signer);
  const npm = new e.Contract(N, [
    "function factory() view returns(address)",
    "function createAndInitializePoolIfNecessary(address,address,uint24,uint160) payable returns(address)",
    "function mint((address token0,address token1,uint24 fee,int24 tickLower,int24 tickUpper,uint256 amount0Desired,uint256 amount1Desired,uint256 amount0Min,uint256 amount1Min,address recipient,uint256 deadline)) payable returns(uint256 tokenId,uint128 liquidity,uint256 amount0,uint256 amount1)",
    "function multicall(bytes[]) payable returns(bytes[])",
    "function ownerOf(uint256) view returns(address)",
    "event IncreaseLiquidity(uint256 indexed tokenId,uint128 liquidity,uint256 amount0,uint256 amount1)",
  ], signer);
  assert.equal(await npm.factory(), F);

  if (!report.seedPlan) {
    assert.equal(await factory.getPool(U, K, FEE), e.ZeroAddress,
      "UnitFlow USDC/KTEST pool now exists; inspect it before seeding");
    const sqrtPriceX96 = sqrt((KTEST_LIQUIDITY << 192n) / USDC_CAP);
    const rawPrice = Number(KTEST_LIQUIDITY / USDC_CAP);
    const tick = Math.floor(Math.log(rawPrice) / Math.log(1.0001));
    const tickLower = Math.floor((tick - 10_000) / 60) * 60;
    const tickUpper = Math.ceil((tick + 10_000) / 60) * 60;
    report.seedPlan = {
      token0: U,
      token1: K,
      fee: FEE,
      sqrtPriceX96: sqrtPriceX96.toString(),
      tickLower,
      tickUpper,
      amount0Desired: USDC_CAP.toString(),
      amount1Desired: KTEST_LIQUIDITY.toString(),
      amount0Min: (USDC_CAP * 98n / 100n).toString(),
      amount1Min: (KTEST_LIQUIDITY * 98n / 100n).toString(),
      recipient: signer.address,
    };
    report.preflight = {
      usdcBalance: (await usdc.balanceOf(signer.address)).toString(),
      ktestBalance: (await ktest.balanceOf(signer.address)).toString(),
      usdcCap: USDC_CAP.toString(),
    };
    assert.ok(BigInt(report.preflight.usdcBalance) >= USDC_CAP);
    assert.ok(BigInt(report.preflight.ktestBalance) >= KTEST_LIQUIDITY + KTEST_SWAP);
    save();
  }
  console.log("Seed plan", stringify(report.seedPlan));
  if (!live) {
    console.log("Read-only plan; no transactions sent.");
    return;
  }

  const plan = report.seedPlan;
  async function approve(token, target, amount, label) {
    if (await token.allowance(signer.address, target) < amount) {
      await send(label, token.approve, [target, amount]);
    }
  }

  if (!report.seed) {
    assert.equal(await factory.getPool(U, K, FEE), e.ZeroAddress,
      "UnitFlow USDC/KTEST pool appeared after planning; inspect it before seeding");
    await approve(usdc, N, BigInt(plan.amount0Desired), "approveSeedUsdc");
    await approve(ktest, N, BigInt(plan.amount1Desired), "approveSeedKtest");
    const deadline = (await e.provider.getBlock("latest")).timestamp + 1_200;
    const calls = [
      npm.interface.encodeFunctionData("createAndInitializePoolIfNecessary",
        [U, K, FEE, plan.sqrtPriceX96]),
      npm.interface.encodeFunctionData("mint", [{ ...plan, deadline }]),
    ];
    const receipt = await send("seed", npm.multicall, [calls]);
    const event = receipt.logs
      .filter((log) => log.address.toLowerCase() === N.toLowerCase())
      .map((log) => { try { return npm.interface.parseLog(log); } catch { return null; } })
      .find((log) => log?.name === "IncreaseLiquidity");
    assert.ok(event, "Mint event missing");
    assert.ok(event.args.amount0 <= USDC_CAP, "USDC cap exceeded");
    assert.ok(event.args.amount0 >= USDC_CAP * 98n / 100n, "unexpected USDC utilization");
    assert.ok(event.args.liquidity > 0n);
    report.seed = {
      pool: await factory.getPool(U, K, FEE),
      tokenId: event.args.tokenId.toString(),
      liquidity: event.args.liquidity.toString(),
      usdcAmount: event.args.amount0.toString(),
      ktestAmount: event.args.amount1.toString(),
    };
    assert.equal(await npm.ownerOf(event.args.tokenId), signer.address);
    save();
  }

  for (const [token, label] of [[usdc, "clearSeedUsdc"], [ktest, "clearSeedKtest"]]) {
    if (await token.allowance(signer.address, N) > 0n) await send(label, token.approve, [N, 0n]);
  }
  console.log("Seed confirmed", stringify(report.seed));

  const quoter = new e.Contract(Q, [
    "function quoteExactInputSingle(address,address,uint24,uint256,uint160) returns(uint256)",
    "function quoteExactInput(bytes,uint256) returns(uint256)",
  ], signer);
  const router = new e.Contract(R, [
    "function factory() view returns(address)",
    "function exactInputSingle((address tokenIn,address tokenOut,uint24 fee,address recipient,uint256 deadline,uint256 amountIn,uint256 amountOutMinimum,uint160 sqrtPriceLimitX96)) payable returns(uint256)",
    "function exactInput((bytes path,address recipient,uint256 deadline,uint256 amountIn,uint256 amountOutMinimum)) payable returns(uint256)",
    "function multicall(bytes[] data) payable returns(bytes[])",
  ], signer);
  assert.equal(await router.factory(), F);

  if (!report.atomicSwap?.actualUsdcOut) {
    const deadline = (await e.provider.getBlock("latest")).timestamp + 1_200;
    const sellQuote = await quoter.quoteExactInputSingle.staticCall(K, U, FEE, KTEST_SWAP, 0);
    const buyPath = e.solidityPacked(["address", "uint24", "address"], [U, FEE, K]);
    const buyQuote = await quoter.quoteExactInput.staticCall(buyPath, USDC_SWAP);
    assert.ok(sellQuote > 0n && buyQuote > 0n, "legacy quoter returned zero");
    const sellMin = sellQuote * 98n / 100n;
    const buyMin = buyQuote * 98n / 100n;
    assert.ok(sellMin > 0n && buyMin > 0n);
    const calls = [
      router.interface.encodeFunctionData("exactInputSingle", [[
        K, U, FEE, signer.address, deadline, KTEST_SWAP, sellMin, 0,
      ]]),
      router.interface.encodeFunctionData("exactInput", [[
        buyPath, signer.address, deadline, USDC_SWAP, buyMin,
      ]]),
    ];
    await approve(ktest, R, KTEST_SWAP, "approveAtomicKtest");
    await approve(usdc, R, USDC_SWAP, "approveAtomicUsdc");
    const preview = await router.multicall.staticCall(calls);
    const [sellOut, buyOut] = preview.map((data) =>
      e.AbiCoder.defaultAbiCoder().decode(["uint256"], data)[0]);
    assert.ok(sellOut >= sellMin && buyOut >= buyMin);
    report.atomicSwap = {
      ktestIn: KTEST_SWAP.toString(),
      usdcIn: USDC_SWAP.toString(),
      quoterSellOut: sellQuote.toString(),
      quoterBuyOut: buyQuote.toString(),
      simulatedSellOut: sellOut.toString(),
      simulatedBuyOut: buyOut.toString(),
      sellMin: sellMin.toString(),
      buyMin: buyMin.toString(),
    };
    save();

    const receipt = await send("atomicSwap", router.multicall, [calls]);
    const transfer = new e.Interface(["event Transfer(address indexed from,address indexed to,uint256 value)"]);
    const outputs = { [U.toLowerCase()]: 0n, [K.toLowerCase()]: 0n };
    for (const log of receipt.logs) {
      if (!(log.address.toLowerCase() in outputs)) continue;
      try {
        const parsed = transfer.parseLog(log);
        if (parsed?.args.to.toLowerCase() === signer.address.toLowerCase()) {
          outputs[log.address.toLowerCase()] += parsed.args.value;
        }
      } catch {}
    }
    assert.ok(outputs[U.toLowerCase()] >= sellMin);
    assert.ok(outputs[K.toLowerCase()] >= buyMin);
    Object.assign(report.atomicSwap, {
      actualUsdcOut: outputs[U.toLowerCase()].toString(),
      actualKtestOut: outputs[K.toLowerCase()].toString(),
      transactionHash: receipt.hash,
    });
    save();
  }

  report.status = "pool-funded-legacy-quoter-and-router-round-trip-passed";
  report.completedAt = new Date().toISOString();
  save();
  console.log("UnitFlow direct legacy-quoter and router checks passed. Adapter deployment may proceed.");
}

main().catch((error) => {
  console.error(error.shortMessage || error.reason || error.message);
  process.exitCode = 1;
});
