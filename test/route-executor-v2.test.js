// AchRouteExecutorV2: the packed route, pay-through-the-executor steps, native USDC as one balance with its ERC20,
// per-branch input pulls, fees, administration. Adapters here are MockRouteAdapterV2 (src/v2/test).
const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const SCALE = 10n ** 12n;
const hex = (v, bytes) => BigInt(v).toString(16).padStart(bytes * 2, "0");

/** Packed v2 route: [[amountIn, [[adapterId, tokenOut, data], ...]], ...]. */
function route(branches, version = 2) {
  let h = "0x" + hex(version, 1) + hex(branches.length, 1);
  for (const [amount, steps] of branches) {
    h += hex(amount, 16) + hex(steps.length, 1);
    for (const [id, out, data] of steps) {
      const d = data.slice(2);
      h += hex(id, 2) + out.slice(2).toLowerCase() + hex(d.length / 2, 2) + d;
    }
  }
  return h;
}
const payload = (rate = 10000, mode = 0, reentry = "0x") => abi.encode(["uint256", "uint8", "bytes"], [rate, mode, reentry]);

async function deploy(name, args = []) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment();
  return c;
}
async function rejected(promise, text) {
  await assert.rejects(promise, (error) => {
    assert.match(String(error.message), new RegExp(text));
    return true;
  });
}

async function setup(fee = 25) {
  const [owner, user, safe, partner, sink] = await ethers.getSigners();
  const usdc = await deploy("MockArcUsdc");
  const ex = await deploy("AchRouteExecutorV2", [safe.address, fee, usdc.target, SCALE]);
  const [a, b, c] = await Promise.all(["A", "B", "C"].map((n) => deploy("MockERC20", [n, n, 6])));
  const adapter = await deploy("MockRouteAdapterV2", [ex.target, usdc.target]);
  await ex.addInitialAdapter(1, adapter.target);
  await ex.activate();
  await a.mint(user.address, 10n ** 18n);
  await a.connect(user).approve(ex.target, ethers.MaxUint256);
  const req = (amount = 10000n, out = b.target, recipient = user.address, version = 1n, input = a.target, min = 1n) =>
    [input, out, recipient, amount, min, 9999999999n, version];
  const step = (out = b.target, rate = 10000, mode = 0) => [1, out, payload(rate, mode)];
  return { owner, user, safe, partner, sink, usdc, ex, a, b, c, adapter, req, step };
}

describe("AchRouteExecutorV2", function () {
  it("charges two independent output fees once across splits and hops; intermediates and the adapter keep nothing", async () => {
    const s = await setup();
    const r = route([[6000n, [s.step(s.c.target), s.step()]], [4000n, [s.step()]]]);
    await s.ex.connect(s.user).execute(s.req(), [s.partner.address, 15], r);
    assert.equal(await s.b.balanceOf(s.user.address), 9960n);
    assert.equal(await s.b.balanceOf(s.safe.address), 25n);
    assert.equal(await s.b.balanceOf(s.partner.address), 15n);
    assert.equal(await s.adapter.executions(), 3n);
    for (const t of [s.a, s.b, s.c]) {
      assert.equal(await t.balanceOf(s.ex.target), 0n);
      assert.equal(await t.balanceOf(s.adapter.target), 0n);
    }
    assert.equal(await s.a.balanceOf("0x000000000000000000000000000000000000dEaD"), 10000n);
  });

  it("zero protocol and partner fees impose no minimum or recipient call", async () => {
    const s = await setup(0);
    await s.ex.connect(s.user).execute(s.req(1n), [ZERO, 0], route([[1n, [s.step()]]]));
    assert.equal(await s.b.balanceOf(s.user.address), 1n);
    assert.equal(await s.b.balanceOf(s.safe.address), 0n);
  });

  it("never counts partner rebates toward the user's net minimum", async () => {
    const s = await setup();
    const r = route([[10000n, [s.step()]]]);
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, s.b.target, s.user.address, 1n, s.a.target, 9980n), [s.user.address, 15], r), "Slippage");
    assert.equal(await s.a.balanceOf(s.user.address), 10n ** 18n);
    await s.ex.connect(s.user).execute(s.req(), [s.user.address, 15], r);
    assert.equal(await s.b.balanceOf(s.user.address), 9975n);
  });

  it("enforces fee boundaries, recipients and quote configuration", async () => {
    const s = await setup();
    const r = route([[10000n, [s.step()]]]);
    for (const p of [[s.partner.address, 101], [ZERO, 1], [s.ex.target, 1], [s.adapter.target, 1]])
      await rejected(s.ex.connect(s.user).execute(s.req(), p, r), "InvalidConfig");
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, s.b.target, s.user.address, 2n), [ZERO, 0], r), "StaleFeeConfig");
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, s.b.target, s.ex.target), [ZERO, 0], r), "InvalidConfig");
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, s.b.target, s.adapter.target), [ZERO, 0], r), "InvalidConfig");
  });

  it("rolls back earlier hops, pulls and fees when any split fails", async () => {
    const s = await setup();
    const r = route([[6000n, [s.step(s.c.target), s.step()]], [4000n, [s.step(s.b.target, 10000, 1)]]]);
    await rejected(s.ex.connect(s.user).execute(s.req(), [ZERO, 0], r), "mock failure");
    assert.equal(await s.adapter.executions(), 0n);
    assert.equal(await s.a.balanceOf(s.user.address), 10n ** 18n);
  });

  it("leaves balances it held before untouched: donated route tokens and native currency", async () => {
    const s = await setup();
    for (const t of [s.a, s.b, s.c]) await t.mint(s.ex.target, 123n);
    await s.owner.sendTransaction({ to: s.ex.target, value: 17n });
    await s.ex.connect(s.user).execute(s.req(), [ZERO, 0], route([[6000n, [s.step(s.c.target), s.step()]], [4000n, [s.step()]]]));
    for (const t of [s.a, s.b, s.c]) assert.equal(await t.balanceOf(s.ex.target), 123n);
    assert.equal(await ethers.provider.getBalance(s.ex.target), 17n);
    assert.equal(await s.b.balanceOf(s.user.address), 9975n);
  });

  it("rejects malformed routes: version, counts, sums, tokens, truncation and trailing bytes", async () => {
    const s = await setup();
    const good = route([[10000n, [s.step()]]]);
    const bad = [
      "0x", "0x02", route([[10000n, [s.step()]]], 1), route([]),
      route([[9999n, [s.step()]]]), route([[10001n, [s.step()]]]), route([[10000n, []]]),
      route([[0n, [s.step()]], [10000n, [s.step()]]]),
      route([[10000n, [s.step(s.c.target)]]]), // ends in the wrong token
      route([[10000n, [s.step(s.a.target)]]]), // a step into its own input
      route([[10000n, [[1, ZERO, payload()]]]]), // USDC is carried as its ERC20, never address(0)
      good + "00", good.slice(0, -2),
      route(Array.from({ length: 9 }, () => [1n, [s.step()]])), // more than 8 branches
      route([[10000n, Array.from({ length: 9 }, (_, i) => s.step(i % 2 ? s.b.target : s.c.target))]]), // more than 8 steps
    ];
    for (const r of bad) await rejected(s.ex.connect(s.user).execute(s.req(), [ZERO, 0], r), "InvalidRoute|InvalidValue|Slippage|reverted");
    // An unknown or disabled adapter.
    await rejected(s.ex.connect(s.user).execute(s.req(), [ZERO, 0], route([[10000n, [[2, s.b.target, payload()]]]])), "InvalidRoute");
    await s.ex.disableAdapter(1);
    await rejected(s.ex.connect(s.user).execute(s.req(), [ZERO, 0], good), "InvalidRoute");
    await rejected(s.ex.addInitialAdapter(2, s.adapter.target), "InvalidConfig");
  });

  it("an adapter must spend exactly its step's input, only in that token, and produce output", async () => {
    const s = await setup();
    const go = (mode) => s.ex.connect(s.user).execute(s.req(), [ZERO, 0], route([[10000n, [s.step(s.b.target, 10000, mode)]]]));
    await rejected(go(2), "InvalidRoute"); // half of it
    await rejected(go(3), "InvalidRoute"); // more than the step
    await rejected(go(4), "NotPayer"); // another token
    await rejected(go(5), "Slippage"); // no output
    await go(6); // in two payments
    assert.equal(await s.b.balanceOf(s.user.address), 9975n);
    // Outside a step, nobody can draw on it.
    const stranger = await deploy("MockStrangerPayer");
    await s.a.mint(s.ex.target, 500n);
    await rejected(stranger.steal(s.ex.target, s.a.target, 1n), "NotPayer");
    await rejected(s.ex.connect(s.user).pay(s.a.target, s.user.address, 1n), "NotPayer");
  });

  it("rejects value mismatches: value with an ERC20 input, native input other than the value, or below one unit", async () => {
    const s = await setup();
    const r = route([[10000n, [s.step()]]]);
    await rejected(s.ex.connect(s.user).execute(s.req(), [ZERO, 0], r, { value: 1 }), "InvalidValue");
    await rejected(s.ex.connect(s.user).execute(s.req(10000n * SCALE, s.b.target, s.user.address, 1n, ZERO), [ZERO, 0], r, { value: 10000n * SCALE - 1n }), "InvalidValue");
    await rejected(s.ex.connect(s.user).execute(s.req(SCALE - 1n, s.b.target, s.user.address, 1n, ZERO), [ZERO, 0], r, { value: SCALE - 1n }), "InvalidRoute");
    // Native and its own ERC20 are the same asset: not a trade.
    await rejected(s.ex.connect(s.user).execute(s.req(10000n * SCALE, s.usdc.target, s.user.address, 1n, ZERO), [ZERO, 0], r, { value: 10000n * SCALE }), "InvalidRoute");
  });

  it("takes native USDC as the ERC20 balance it is: branch amounts in ERC20 units, the sub-unit remainder refunded", async () => {
    const s = await setup();
    const value = 10000n * SCALE + 777n;
    const r = route([[7000n, [[1, s.c.target, payload()], [1, s.b.target, payload(15000)]]], [3000n, [[1, s.b.target, payload()]]]]);
    const before = await ethers.provider.getBalance(s.user.address);
    const tx = await s.ex.connect(s.user).execute(s.req(value, s.b.target, s.user.address, 1n, ZERO), [ZERO, 0], r, { value });
    const receipt = await tx.wait();
    const gross = 10500n + 3000n;
    assert.equal(await s.b.balanceOf(s.user.address), gross - gross * 25n / 10000n);
    // Spent exactly 10000 ERC20 units of native; the 777 wei remainder came back.
    assert.equal(before - (await ethers.provider.getBalance(s.user.address)) - receipt.gasUsed * receipt.gasPrice, 10000n * SCALE);
    assert.equal(await s.usdc.balanceOf(s.ex.target), 0n);
  });

  it("pays native USDC out: the net in native units to the recipient, fees in the ERC20, the minimum in native units", async () => {
    const s = await setup();
    await s.owner.sendTransaction({ to: s.adapter.target, value: 10n ** 18n });
    const r = route([[10000n, [[1, s.usdc.target, payload(10000, 7)]]]]);
    const recipient = await deploy("MockForwardNativeRecipient", [s.sink.address]);
    const sinkBefore = await ethers.provider.getBalance(s.sink.address);
    // The mock reads an account's native balance as USDC too (as Arc does): compare changes.
    const [safeBefore, partnerBefore] = await Promise.all([s.usdc.balanceOf(s.safe.address), s.usdc.balanceOf(s.partner.address)]);
    const net = (10000n - 25n - 15n) * SCALE;
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, ZERO, recipient.target, 1n, s.a.target, net + 1n), [s.partner.address, 15], r), "Slippage");
    await s.ex.connect(s.user).execute(s.req(10000n, ZERO, recipient.target, 1n, s.a.target, net), [s.partner.address, 15], r);
    assert.equal((await ethers.provider.getBalance(s.sink.address)) - sinkBefore, net);
    assert.equal((await s.usdc.balanceOf(s.safe.address)) - safeBefore, 25n);
    assert.equal((await s.usdc.balanceOf(s.partner.address)) - partnerBefore, 15n);
    assert.equal(await s.usdc.balanceOf(s.ex.target), 0n);
    // The ERC20 interface out: no native call, same fees (to an account that pays no gas: gas is USDC on Arc too).
    const sinkUsdc = await s.usdc.balanceOf(s.sink.address);
    await s.ex.connect(s.user).execute(s.req(10000n, s.usdc.target, s.sink.address, 1n, s.a.target, 9975n), [ZERO, 0], r);
    assert.equal((await s.usdc.balanceOf(s.sink.address)) - sinkUsdc, 9975n);
  });

  it("atomically rejects a recipient that refuses native output", async () => {
    const s = await setup();
    await s.owner.sendTransaction({ to: s.adapter.target, value: 10n ** 18n });
    const reject = await deploy("MockRejectNativeRecipient");
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, ZERO, reject.target), [ZERO, 0], route([[10000n, [[1, s.usdc.target, payload(10000, 7)]]]])), "NativeTransferFailed");
    assert.equal(await s.adapter.executions(), 0n);
  });

  it("emits Executed in the request's units", async () => {
    const s = await setup();
    await s.owner.sendTransaction({ to: s.adapter.target, value: 10n ** 18n });
    const r = route([[10000n, [[1, s.usdc.target, payload(10000, 7)]]]]);
    const tx = await s.ex.connect(s.user).execute(s.req(10000n, ZERO), [ZERO, 0], r);
    const log = (await tx.wait()).logs.map((l) => { try { return s.ex.interface.parseLog(l); } catch { return null; } }).find((l) => l?.name === "Executed");
    assert.equal(log.args.grossOut, 10000n * SCALE);
    assert.equal(log.args.netOut, 9975n * SCALE);
    assert.equal(log.args.protocolFee, 25n * SCALE);
    assert.equal(log.args.tokenOut, ZERO);
    assert.equal(log.args.routeHash, ethers.keccak256(r));
  });

  it("pulls an ERC20 input per branch: a token taxing transfers into its pair out of the sender's surplus takes nothing", async () => {
    const s = await setup();
    const tax = await deploy("MockSurplusTaxToken");
    const pair = s.sink.address;
    await tax.setPair(pair, true);
    const payer = await deploy("MockPairPayingAdapterV2", [s.ex.target, pair]);
    // A fresh executor, so the pair-paying adapter can be registered at bootstrap.
    const ex = await deploy("AchRouteExecutorV2", [s.safe.address, 25, s.usdc.target, SCALE]);
    const payer2 = await deploy("MockPairPayingAdapterV2", [ex.target, pair]);
    await ex.addInitialAdapter(1, payer2.target);
    await ex.activate();
    await tax.mint(s.user.address, 100000n);
    await tax.connect(s.user).approve(ex.target, 100000n);
    await ex.connect(s.user).execute([tax.target, s.b.target, s.user.address, 30000n, 1n, 9999999999n, 1n], [ZERO, 0],
      route([[10000n, [[1, s.b.target, "0x"]]], [20000n, [[1, s.b.target, "0x"]]]]));
    assert.equal(await tax.balanceOf(await tax.TAX()), 0n);
    assert.equal(await tax.balanceOf(pair), 30000n);
    assert.equal(await s.b.balanceOf(s.user.address), 30000n - 75n);
    void payer;
  });

  it("rejects a taxed input rather than executing a different allocation", async () => {
    const s = await setup();
    const tax = await deploy("MockFeeOnTransferERC20", ["Tax", "T", 6, 100]);
    await tax.mint(s.user.address, 10000n);
    await tax.connect(s.user).approve(s.ex.target, 10000n);
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, s.b.target, s.user.address, 1n, tax.target), [ZERO, 0], route([[10000n, [s.step()]]])), "UnsupportedToken");
  });

  it("blocks execution reentry from adapters", async () => {
    const s = await setup();
    const inner = s.ex.interface.encodeFunctionData("execute", [s.req(), [ZERO, 0], route([[10000n, [s.step()]]])]);
    await s.ex.connect(s.user).execute(s.req(), [ZERO, 0], route([[10000n, [[1, s.b.target, payload(10000, 0, inner)]]]]));
    assert.equal(await s.adapter.executions(), 1n);
  });

  it("enforces deadline, pause, admin timelocks and fee changes, as AchRouteExecutor", async () => {
    const s = await setup();
    const r = route([[10000n, [s.step()]]]);
    const late = s.req(); late[5] = 0;
    await rejected(s.ex.connect(s.user).execute(late, [ZERO, 0], r), "Expired");
    await rejected(s.ex.connect(s.user).decreaseProtocolFee(0), "OwnableUnauthorizedAccount");
    await s.ex.scheduleProtocolFee(100);
    await rejected(s.ex.executeProtocolFee(), "Timelocked");
    await network.provider.send("evm_increaseTime", [172801]);
    await network.provider.send("evm_mine");
    await s.ex.executeProtocolFee();
    assert.equal((await s.ex.feeConfig()).protocolFeeBps, 100n);
    await s.ex.decreaseProtocolFee(0);
    assert.equal((await s.ex.feeConfig()).version, 3n);
    // Adapters after activation wait the delay.
    const later = await deploy("MockRouteAdapterV2", [s.ex.target, s.usdc.target]);
    await s.ex.scheduleAdapter(2, later.target);
    await rejected(s.ex.activateAdapter(2), "Timelocked");
    await network.provider.send("evm_increaseTime", [172801]);
    await network.provider.send("evm_mine");
    await s.ex.activateAdapter(2);
    assert.equal((await s.ex.adapters(2)).active, true);
    await rejected(s.ex.renounceOwnership(), "InvalidConfig");
    await s.ex.pause();
    await rejected(s.ex.connect(s.user).execute(s.req(10000n, s.b.target, s.user.address, 3n), [ZERO, 0], r), "Paused");
  });

  it("validates its construction and its adapters' binding", async () => {
    const [owner, , safe] = await ethers.getSigners();
    const usdc = await deploy("MockArcUsdc");
    for (const args of [[ZERO, 25, usdc.target, SCALE], [safe.address, 101, usdc.target, SCALE], [safe.address, 25, ZERO, SCALE],
      [safe.address, 25, usdc.target, 0n], [safe.address, 25, usdc.target, 10n ** 18n + 1n]])
      await rejected(deploy("AchRouteExecutorV2", args), "InvalidConfig|reverted");
    const ex = await deploy("AchRouteExecutorV2", [safe.address, 25, usdc.target, SCALE]);
    const other = await deploy("MockRouteAdapterV2", [owner.address, usdc.target]);
    await rejected(ex.addInitialAdapter(1, other.target), "InvalidAdapter");
    await rejected(ex.addInitialAdapter(1, owner.address), "InvalidAdapter");
    const mine = await deploy("MockRouteAdapterV2", [ex.target, usdc.target]);
    await rejected(ex.addInitialAdapter(0, mine.target), "InvalidAdapter");
    await ex.addInitialAdapter(1, mine.target);
    await rejected(ex.addInitialAdapter(2, mine.target), "InvalidAdapter");
  });

  it("fuzzes split remainders and both fee bounds with deterministic cases", async () => {
    const s = await setup();
    let seed = 731;
    for (let i = 0; i < 36; i++) {
      seed = (seed * 48271) % 2147483647;
      const n = BigInt(2 + (seed % 100000));
      const left = 1n + n / 3n, right = n - left;
      const bps = seed % 101;
      const before = await s.b.balanceOf(s.user.address);
      await s.ex.connect(s.user).execute(s.req(n), [s.partner.address, bps], route([[left, [s.step()]], [right, [s.step()]]]));
      assert.equal((await s.b.balanceOf(s.user.address)) - before, n - (n * 25n) / 10000n - (n * BigInt(bps)) / 10000n);
    }
  });
});
