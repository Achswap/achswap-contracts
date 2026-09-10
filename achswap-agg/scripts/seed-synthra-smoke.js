// One-time, resumable Synthra pool seed and round-trip validation on Arc mainnet.
// Broadcasts only with SYNTHRA_SEND=1. Never deploys an adapter or edits the frontend.
const fs = require("fs");
const path = require("path");
const assert = require("node:assert/strict");
const hre = require("hardhat");
const { ethers: e } = hre;
const U = "0x3600000000000000000000000000000000000000";
const E = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";
const F = "0x6307fc239C7964942c1BfFE51930E55606619c74";
const R = "0xa50eDe66a573eE5bB37E28AF5789B76aE5FEb828";
const Q = "0x9c179A7335B3fc841F59Aa6a62daf6d5c61b65D7";
const N = "0x2743b771659fD9CE13970d7367e7e84AF6a31049";
const REF = "0x1D5423C45eD251Af2fE91746a828CC556c342fe3";
const FILE = path.join(__dirname, "../reports/synthra-v3-seed-and-swaps.json");
const TOKEN_ABI = [
  "function balanceOf(address) view returns(uint256)",
  "function allowance(address,address) view returns(uint256)",
  "function approve(address,uint256) returns(bool)",
  "function decimals() view returns(uint8)",
];
const stringify = (v) => JSON.stringify(v, (_, x) => typeof x === "bigint" ? x.toString() : x, 2);
function sqrt(n) {
  if (n < 2n) return n;
  let x = n, y = (x + 1n) / 2n;
  while (y < x) { x = y; y = (x + n / x) / 2n; }
  return x;
}

async function main() {
  assert.equal((await e.provider.getNetwork()).chainId, 5042n);
  const [signer] = await e.getSigners();
  const live = process.env.SYNTHRA_SEND === "1";
  const report = fs.existsSync(FILE) ? JSON.parse(fs.readFileSync(FILE))
    : { chainId: 5042, wallet: signer.address, factory: F, router: R, quoter: Q, positionManager: N, transactions: {} };
  assert.equal(report.wallet, signer.address);
  const save = () => { fs.mkdirSync(path.dirname(FILE), { recursive: true }); fs.writeFileSync(FILE, stringify(report) + "\n"); };
  async function waitReceipt(hash) {
    const until = Date.now() + 60000;
    do {
      const receipt = await e.provider.getTransactionReceipt(hash);
      if (receipt) return receipt;
      await new Promise(resolve => setTimeout(resolve, 1000));
    } while (Date.now() < until);
    throw new Error(`Pending tx ${hash}; rerun to resume`);
  }
  for (const saved of Object.values(report.transactions)) {
    if (saved.status !== undefined) continue;
    const receipt = await waitReceipt(saved.hash);
    Object.assign(saved, { status: receipt.status, blockNumber: receipt.blockNumber,
      gasUsed: receipt.gasUsed.toString(), gasCostNative: e.formatEther(receipt.gasUsed * receipt.gasPrice) });
    save();
    assert.equal(receipt.status, 1, `Recorded transaction reverted: ${saved.hash}`);
  }
  const usdc = new e.Contract(U, TOKEN_ABI, signer);
  const eurc = new e.Contract(E, TOKEN_ABI, signer);
  assert.equal(await usdc.decimals(), 6n);
  assert.equal(await eurc.decimals(), 6n);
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

  // Record every hash before waiting; an interrupted run resumes the same tx.
  async function send(label, method, args) {
    let saved = report.transactions[label];
    if (saved?.status === 1) return e.provider.getTransactionReceipt(saved.hash);
    if (!saved) {
      assert.ok(live, "Simulation only; set SYNTHRA_SEND=1 to broadcast");
      await method.staticCall(...args);
      const gas = await method.estimateGas(...args);
      const tx = await method(...args, { gasLimit: gas * 125n / 100n });
      saved = report.transactions[label] = { hash: tx.hash };
      save();
      console.log(label, tx.hash);
    }
    const receipt = await waitReceipt(saved.hash);
    assert.ok(receipt, `Pending tx ${saved.hash}; rerun to resume`);
    saved.status = receipt.status;
    saved.blockNumber = receipt.blockNumber;
    saved.gasUsed = receipt.gasUsed.toString();
    saved.gasCostNative = e.formatEther(receipt.gasUsed * receipt.gasPrice);
    save();
    assert.equal(receipt.status, 1, `${label} reverted`);
    return receipt;
  }
  async function approve(token, target, amount, label) {
    if (await token.allowance(signer.address, target) < amount) {
      await send(label, token.approve, [target, amount]);
    }
  }

  if (!report.seedPlan) {
    assert.equal(await factory.getPool(U, E, 3000), e.ZeroAddress, "Pool already exists; inspect before seeding");
    const ref = new e.Contract(REF, ["function token0() view returns(address)", "function getReserves() view returns(uint112,uint112,uint32)"], signer);
    assert.equal(await ref.token0(), U);
    const [r0, r1] = await ref.getReserves();
    assert.ok(r0 > 0n && r1 > 0n);
    const sqrtPriceX96 = sqrt((r1 << 192n) / r0);
    const tick = Math.floor(Math.log(Number(r1) / Number(r0)) / Math.log(1.0001));
    report.seedPlan = {
      token0: U, token1: E, fee: 3000,
      referencePair: REF, referenceReserves: [r0.toString(), r1.toString()],
      sqrtPriceX96: sqrtPriceX96.toString(),
      // Asymmetric range fits the small EURC holding without changing spot price.
      tickLower: Math.floor((tick - 10000) / 60) * 60, tickUpper: 887220,
      amount0Desired: "25000", amount1Desired: "6000",
      amount0Min: "24500", amount1Min: "1", recipient: signer.address,
    };
    save();
  }
  console.log("Seed plan", stringify(report.seedPlan));
  if (!live) { console.log("Read-only plan; no transactions sent."); return; }
  const plan = report.seedPlan;
  if (!report.seed) {
    if (!report.transactions.seed) {
      assert.ok(await usdc.balanceOf(signer.address) >= BigInt(plan.amount0Desired));
      assert.ok(await eurc.balanceOf(signer.address) >= BigInt(plan.amount1Desired));
      await approve(usdc, N, BigInt(plan.amount0Desired), "approveSeedUsdc");
      await approve(eurc, N, BigInt(plan.amount1Desired), "approveSeedEurc");
    }
    const deadline = (await e.provider.getBlock("latest")).timestamp + 1200;
    const params = { ...plan, deadline };
    const calls = [
      npm.interface.encodeFunctionData("createAndInitializePoolIfNecessary", [U, E, 3000, plan.sqrtPriceX96]),
      npm.interface.encodeFunctionData("mint", [params]),
    ];
    const receipt = await send("seed", npm.multicall, [calls]);
    const event = receipt.logs.filter(l => l.address.toLowerCase() === N.toLowerCase())
      .map(l => { try { return npm.interface.parseLog(l); } catch { return null; } })
      .find(l => l?.name === "IncreaseLiquidity");
    assert.ok(event, "Mint event missing");
    assert.ok(event.args.amount0 <= 25000n && event.args.amount1 <= 6000n);
    assert.ok(event.args.liquidity > 0n);
    report.seed = { pool: await factory.getPool(U, E, 3000), tokenId: event.args.tokenId.toString(),
      liquidity: event.args.liquidity.toString(), usdcAmount: event.args.amount0.toString(), eurcAmount: event.args.amount1.toString() };
    assert.equal(await npm.ownerOf(event.args.tokenId), signer.address);
    save();
  }
  // Clear any unspent approval left by the position's ratio.
  for (const [token, label] of [[usdc, "clearSeedUsdc"], [eurc, "clearSeedEurc"]]) {
    if (await token.allowance(signer.address, N) > 0n) await send(label, token.approve, [N, 0n]);
  }
  console.log("Seed confirmed", stringify(report.seed));

  const quoter = new e.Contract(Q, ["function quoteExactInputSingle((address tokenIn,address tokenOut,uint256 amountIn,uint24 fee,uint160 sqrtPriceLimitX96)) returns(uint256,uint160,uint32,uint256)"], signer);
  const router = new e.Contract(R, [
    "function factory() view returns(address)",
    "function exactInputSingle((address tokenIn,address tokenOut,uint24 fee,address recipient,uint256 amountIn,uint256 amountOutMinimum,uint160 sqrtPriceLimitX96)) payable returns(uint256)",
    "function exactInput((bytes path,address recipient,uint256 amountIn,uint256 amountOutMinimum)) payable returns(uint256)",
    "function multicall(uint256 deadline,bytes[] data) payable returns(bytes[])",
  ], signer);
  assert.equal(await router.factory(), F);
  if (!report.atomicSwap?.actualUsdcOut) {
    const buildCalls = (sellMin, buyMin) => [
      router.interface.encodeFunctionData("exactInputSingle", [[E, U, 3000, signer.address, 250n, sellMin, 0]]),
      router.interface.encodeFunctionData("exactInput", [[e.solidityPacked(["address", "uint24", "address"], [U, 3000, E]), signer.address, 250n, buyMin]]),
    ];
    if (!report.transactions.atomicSwap) {
      // An external buyer exhausted the EURC side immediately after seeding.
      // Sell first to enter the position's range, then buy in the same tx.
      await approve(eurc, R, 250n, "approveAtomicEurc");
      await approve(usdc, R, 250n, "approveAtomicUsdc");
      const [quote] = await quoter.quoteExactInputSingle.staticCall([E, U, 250n, 3000, 0]);
      const preview = await router.multicall.staticCall(
        (await e.provider.getBlock("latest")).timestamp + 1200, buildCalls(1n, 1n),
      );
      const [sellOut, buyOut] = preview.map(x => e.AbiCoder.defaultAbiCoder().decode(["uint256"], x)[0]);
      assert.ok(quote > 0n && sellOut > 0n && buyOut > 0n);
      report.atomicSwap = { eurcIn: "250", usdcIn: "250", quoterSellOut: quote.toString(),
        simulatedSellOut: sellOut.toString(), simulatedBuyOut: buyOut.toString(),
        sellMin: (sellOut * 98n / 100n).toString(), buyMin: (buyOut * 98n / 100n).toString() };
      assert.ok(BigInt(report.atomicSwap.sellMin) > 0n && BigInt(report.atomicSwap.buyMin) > 0n);
      save();
    }
    const rec = report.atomicSwap;
    const receipt = await send("atomicSwap", router.multicall, [
      (await e.provider.getBlock("latest")).timestamp + 1200, buildCalls(rec.sellMin, rec.buyMin),
    ]);
    const transfers = new e.Interface(["event Transfer(address indexed from,address indexed to,uint256 value)"]);
    const out = { [U.toLowerCase()]: 0n, [E.toLowerCase()]: 0n };
    for (const log of receipt.logs) {
      if (!(log.address.toLowerCase() in out)) continue;
      try { const parsed = transfers.parseLog(log); if (parsed?.args.to.toLowerCase() === signer.address.toLowerCase()) out[log.address.toLowerCase()] += parsed.args.value; } catch {}
    }
    assert.ok(out[U.toLowerCase()] >= BigInt(rec.sellMin));
    assert.ok(out[E.toLowerCase()] >= BigInt(rec.buyMin));
    rec.actualUsdcOut = out[U.toLowerCase()].toString();
    rec.actualEurcOut = out[E.toLowerCase()].toString();
    rec.transactionHash = receipt.hash;
    save();
    console.log("Atomic swap", stringify(rec));
  }
  report.status = "pool-funded-round-trip-passed";
  report.completedAt = new Date().toISOString();
  save();
  console.log("Synthra direct buy and sell both passed. Adapter deployment may proceed.");
}
main().catch(err => { console.error(err.shortMessage || err.reason || err.message); process.exitCode = 1; });
