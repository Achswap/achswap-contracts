const assert = require("node:assert/strict");
const { ethers } = require("hardhat");
const abi = ethers.AbiCoder.defaultAbiCoder();
const Z = ethers.ZeroAddress;
const deadline = 9999999999n;
const segmentsType = "tuple(uint8 adapterIdx,uint16 bps,bytes data)[]";
const net = gross => gross - gross * 30n / 10000n;
async function deploy(name, args = []) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment(); return c;
}
async function setup() {
  const [owner, user] = await ethers.getSigners();
  const e = await deploy("MockERC20", ["EURC", "EURC", 6]);
  const u = await deploy("MockERC20", ["USDC", "USDC", 6]);
  const k = await deploy("MockERC20", ["KTH", "KTH", 6]);
  const fees = await deploy("AchFeeController", [owner.address]);
  const vault = await deploy("AchVault");
  const engine = await deploy("AchQuoteEngine", [fees.target]);
  const router = await deploy("AchExecutionRouter", [engine.target, vault.target, fees.target]);
  await vault.setRouter(router.target); await engine.setRouter(router.target);
  const multi = await deploy("AchMultiHopRouter", [router.target]);
  const pm = await deploy("MockPoolManager"); await pm.setRateBps(10000);
  const v4 = await deploy("AchV4Adapter", [pm.target]); await v4.setExecutor(router.target);
  const [currency0, currency1] = [e.target, u.target].sort((a, b) => BigInt(a) < BigInt(b) ? -1 : 1);
  await v4.registerPool({ currency0, currency1, fee: 3000, tickSpacing: 60, hooks: Z });
  const a = await deploy("MockCurveAdapter", [k.target]);
  const b = await deploy("MockCurveAdapter", [k.target]);
  const direct = await deploy("MockCurveAdapter", [k.target]);
  await a.setPool(30000, 30000000, 0); await b.setPool(70000, 70000000, 0);
  await direct.setPool(10000, 5000000, 0);
  for (const [i, adapter] of [v4, a, b, direct].entries()) {
    await engine.addAdapterWithMetadata(adapter.target, await adapter.protocolId(), ethers.id(`mixed-source-${i}`), ethers.id(`mixed-domain-${i}`), Z, Z, Z, Z);
  }
  await e.mint(user.address, 1000000); await u.mint(pm.target, 1000000);
  for (const adapter of [a, b, direct]) await k.mint(adapter.target, 1000000000);
  await e.connect(user).approve(multi.target, 1000000);
  const amount = 10000n; // 0.01 EURC: splitting must also work below 1,000 tokens.
  const first = await engine.quoteNetWithOptions.staticCall(e.target, u.target, amount, 1, 1);
  const second = await engine.quoteNetWithOptions.staticCall(u.target, k.target, first[1], 6, 2);
  const directQuote = await engine.quoteNetWithOptions.staticCall(e.target, k.target, amount, 8, 1);
  const legs = [
    { tokenOut: u.target, amountOutMin: first[1], routeData: first[2], sourceMask: 1 },
    { tokenOut: k.target, amountOutMin: second[1], routeData: second[2], sourceMask: 6 },
  ];
  return { owner, user, e, u, k, engine, router, multi, amount, first, second, directQuote, legs };
}

describe("Mixed V4 -> split V2 route execution", function () {
  it("executes the better mixed route, charges both leg fees and isolates caller balances", async function () {
    const s = await setup();
    assert.ok(s.directQuote[1] > 0n && s.second[1] > s.directQuote[1]);
    const segments = abi.decode([segmentsType], s.second[2])[0];
    assert.deepEqual(segments.map(x => [Number(x.adapterIdx), Number(x.bps)]).sort((a, b) => a[0] - b[0]), [[1, 3000], [2, 7000]]);
    assert.equal(s.first[1], net(s.first[0])); assert.equal(s.second[1], net(s.second[0]));
    await s.u.mint(s.multi.target, 777);
    const args = [s.e.target, s.amount, s.legs, s.user.address, Z, 30, deadline];
    assert.equal(await s.multi.connect(s.user).swapMultiHop.staticCall(...args), s.second[1]);
    const before = await s.k.balanceOf(s.user.address);
    await (await s.multi.connect(s.user).swapMultiHop(...args)).wait();
    assert.equal(await s.k.balanceOf(s.user.address) - before, s.second[1]);
    assert.equal(await s.u.balanceOf(s.multi.target), 777n);
    assert.equal(await s.u.allowance(s.multi.target, s.router.target), 0n);
    assert.equal(await s.e.allowance(s.multi.target, s.router.target), 0n);
    const receipt = await (await s.multi.connect(s.user).swapMultiHop(...args)).wait();
    console.log("MIXED_ROUTE_GAS", receipt.gasUsed.toString());
    assert.ok(receipt.gasUsed < 450000n, "router overhead regression; pool manager is mocked");
  });

  it("reverts every leg if the split's final minimum fails", async function () {
    const s = await setup();
    const before = await s.e.balanceOf(s.user.address);
    s.legs[1].amountOutMin = s.second[1] + 1n;
    await assert.rejects(s.multi.connect(s.user).swapMultiHop(s.e.target, s.amount, s.legs, s.user.address, Z, 30, deadline), /slippage/);
    assert.equal(await s.e.balanceOf(s.user.address), before);
    assert.equal(await s.u.balanceOf(s.multi.target), 0n);
  });

  it("refuses duplicate adapters in a split and rolls back the preceding V4 swap", async function () {
    const s = await setup();
    const [segments] = abi.decode([segmentsType], s.second[2]);
    s.legs[1].routeData = abi.encode([segmentsType], [[[1, 3000, segments[0].data], [1, 7000, segments[1].data]]]);
    const before = await s.e.balanceOf(s.user.address);
    await assert.rejects(s.multi.connect(s.user).swapMultiHop(s.e.target, s.amount, s.legs, s.user.address, Z, 30, deadline), /duplicate adapter/);
    assert.equal(await s.e.balanceOf(s.user.address), before);
  });
});
