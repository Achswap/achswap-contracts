// AchRouteExecutorV2's adapters (src/v2), each driven through the real executor: V3/Slipstream pools, V2 pairs, Lunya
// pools, V4 (hooks, native currency) and Virtuals curves. Pool mocks are the ones AchRouteExecutor's adapters use.
const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const SCALE = 10n ** 12n;
const E18 = 10n ** 18n;
const keyType = "tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)";
const selectorOf = (sig) => ethers.id(sig).slice(0, 10);
const UNI_CALLBACK = selectorOf("uniswapV3SwapCallback(int256,int256,bytes)");
const ACH_CALLBACK = selectorOf("AchSwapV3SwapCallback(int256,int256,bytes)");
const LUNYA_CALLBACK = "0xd9c40d3a";
const hex = (v, bytes) => BigInt(v).toString(16).padStart(bytes * 2, "0");
function route(branches) {
  let h = "0x02" + hex(branches.length, 1);
  for (const [amount, steps] of branches) {
    h += hex(amount, 16) + hex(steps.length, 1);
    for (const [id, out, data] of steps) { const d = data.slice(2); h += hex(id, 2) + out.slice(2).toLowerCase() + hex(d.length / 2, 2) + d; }
  }
  return h;
}
const clPayload = (factory, key) => abi.encode(["address", "int24"], [factory, key]);
const v2Payload = (factory) => abi.encode(["address"], [factory]);
const lunyaPayload = (factory, type) => abi.encode(["address", "uint8"], [factory, type]);
function v2Out(amountIn, reserveIn, reserveOut, m, d) { const w = amountIn * m; return (w * reserveOut) / (reserveIn * d + w); }

async function deploy(name, args = []) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment();
  return c;
}
async function rejected(promise, text) {
  await assert.rejects(promise, (error) => {
    let reason = String(error.message);
    // A reason bubbled up through several frames: Hardhat leaves it in the raw revert data.
    const data = typeof error.data === "string" ? error.data : error.data?.data;
    if (typeof data === "string" && data.startsWith("0x08c379a0")) reason += " " + abi.decode(["string"], "0x" + data.slice(10))[0];
    assert.match(reason, new RegExp(text));
    return true;
  });
}
const tokens = (n) => Promise.all([...Array(n)].map((_, i) => deploy("MockERC20", ["T" + i, "T" + i, 6])));

/** An activated executor with `make(executorAddress)` adapters registered at their ids, and a funded, approving user. */
async function executorWith(make, { fee = 25 } = {}) {
  const [owner, user, safe, stranger] = await ethers.getSigners();
  const usdc = await deploy("MockArcUsdc");
  const ex = await deploy("AchRouteExecutorV2", [safe.address, fee, usdc.target, SCALE]);
  const adapters = await make(ex.target, usdc);
  for (const [id, adapter] of Object.entries(adapters)) await ex.addInitialAdapter(Number(id), adapter.target);
  await ex.activate();
  const run = (tokenIn, tokenOut, amountIn, r, { min = 1n, value = 0n, recipient = user.address } = {}) =>
    ex.connect(user).execute([tokenIn, tokenOut, recipient, amountIn, min, 9999999999n, 1n], [ZERO, 0], r, { value });
  return { owner, user, safe, stranger, usdc, ex, adapters, run };
}
async function fund(user, ex, token, amount) {
  await token.mint(user.address, amount);
  await token.connect(user).approve(ex.target, ethers.MaxUint256);
}

describe("AchRouteExecutorV2 adapters", function () {
  describe("AchV3PoolAdapterV2", function () {
    async function setup() {
      const [a, b] = await tokens(2);
      const feeFactory = await deploy("MockV3Factory");
      const spacingFactory = await deploy("MockSpacingPoolFactory");
      const uniPool = await deploy("MockDirectCLPool", [a.target, b.target, UNI_CALLBACK]);
      const achPool = await deploy("MockDirectCLPool", [a.target, b.target, ACH_CALLBACK]);
      await feeFactory.setPool(a.target, b.target, 500, uniPool.target);
      await spacingFactory.setPool(a.target, b.target, 50, achPool.target);
      for (const pool of [uniPool, achPool]) { await a.mint(pool.target, 100000); await b.mint(pool.target, 100000); }
      const s = await executorWith(async (ex) => ({ 3: await deploy("AchV3PoolAdapterV2", [ex, [feeFactory.target, spacingFactory.target], [1, 2], [UNI_CALLBACK, ACH_CALLBACK]]) }), { fee: 0 });
      await fund(s.user, s.ex, a, 100000);
      await fund(s.user, s.ex, b, 100000);
      return { ...s, a, b, feeFactory, spacingFactory, uniPool, achPool, adapter: s.adapters[3] };
    }

    it("swaps exactly the input on fee-keyed and spacing-keyed pools, both directions, several in one route", async () => {
      const s = await setup();
      await s.run(s.a.target, s.b.target, 1500, route([[1000, [[3, s.b.target, clPayload(s.feeFactory.target, 500)]]], [500, [[3, s.b.target, clPayload(s.spacingFactory.target, 50)]]]]));
      assert.equal(await s.b.balanceOf(s.user.address), 100000n + 3000n);
      await s.run(s.b.target, s.a.target, 700, route([[700, [[3, s.a.target, clPayload(s.spacingFactory.target, 50)]]]]));
      assert.equal(await s.a.balanceOf(s.user.address), 100000n - 1500n + 1400n);
      for (const t of [s.a, s.b]) { assert.equal(await t.balanceOf(s.adapter.target), 0n); assert.equal(await t.balanceOf(s.ex.target), 0n); }
      assert.equal(await s.adapter.poolFor(s.b.target, s.a.target, s.feeFactory.target, 500), s.uniPool.target);
      assert.deepEqual([...(await s.adapter.factories())], [s.feeFactory.target, s.spacingFactory.target]);
    });

    it("rejects other callers, unconfigured factories, unknown keys and payloads", async () => {
      const s = await setup();
      const go = (data) => s.run(s.a.target, s.b.target, 10, route([[10, [[3, s.b.target, data]]]]));
      await rejected(s.adapter.connect(s.stranger).swap(s.a.target, s.b.target, 10, clPayload(s.feeFactory.target, 500)), "not executor");
      const rogue = await deploy("MockV3Factory");
      await rogue.setPool(s.a.target, s.b.target, 500, s.uniPool.target);
      await rejected(go(clPayload(rogue.target, 500)), "pool");
      await rejected(go(clPayload(s.feeFactory.target, 3000)), "pool");
      await rejected(go(clPayload(s.feeFactory.target, 1000000)), "pool");
      await rejected(go(clPayload(s.spacingFactory.target, 0)), "pool");
      await rejected(go(v2Payload(s.feeFactory.target)), "payload");
    });

    it("pays only the active pool, once, under its selector, for the full input", async () => {
      const s = await setup();
      const go = () => s.run(s.a.target, s.b.target, 1000, route([[1000, [[3, s.b.target, clPayload(s.feeFactory.target, 500)]]]]));
      for (const [mode, reason] of [[1, "partial fill"], [2, "missing callback"], [3, "callback sender"], [4, "callback selector"], [5, "partial fill"], [6, "partial fill"]]) {
        await s.uniPool.setMode(mode);
        await rejected(go(), reason);
        assert.equal(await s.a.balanceOf(s.user.address), 100000n);
      }
      await s.uniPool.setMode(0);
      const callback = abi.encode(["int256", "int256", "bytes"], [1000, -2000, "0x"]);
      await rejected(s.stranger.sendTransaction({ to: s.adapter.target, data: UNI_CALLBACK + callback.slice(2) }), "callback sender");
      await network.provider.send("hardhat_setBalance", [s.uniPool.target, "0x100000000000000000"]);
      await network.provider.send("hardhat_impersonateAccount", [s.uniPool.target]);
      await rejected((await ethers.getSigner(s.uniPool.target)).sendTransaction({ to: s.adapter.target, data: UNI_CALLBACK + callback.slice(2) }), "callback sender");
      await network.provider.send("hardhat_stopImpersonatingAccount", [s.uniPool.target]);
      await go();
      assert.equal(await s.b.balanceOf(s.user.address), 102000n);
    });

    it("validates its fixed configuration", async () => {
      const [executor] = await ethers.getSigners();
      const f = await deploy("MockV3Factory");
      const g = await deploy("MockSpacingPoolFactory");
      const make = (args) => deploy("AchV3PoolAdapterV2", [executor.address, ...args]);
      await rejected(make([[], [], []]), "config length");
      await rejected(make([[f.target], [1, 2], [UNI_CALLBACK]]), "config length");
      await rejected(make([[executor.address], [1], [UNI_CALLBACK]]), "factory");
      await rejected(make([[f.target], [3], [UNI_CALLBACK]]), "key mode");
      await rejected(make([[f.target], [1], ["0x00000000"]]), "selector");
      await rejected(make([[f.target, f.target], [1, 1], [UNI_CALLBACK, UNI_CALLBACK]]), "duplicate factory");
      await rejected(deploy("AchV3PoolAdapterV2", [ZERO, [f.target], [1], [UNI_CALLBACK]]), "zero executor");
      const adapter = await make([[f.target, g.target], [1, 2], [UNI_CALLBACK, ACH_CALLBACK]]);
      const config = await adapter.factoryConfig(g.target);
      assert.equal(config.keyMode, 2n);
      assert.equal(config.callbackSelector, ACH_CALLBACK);
    });
  });

  describe("AchV2PairAdapterV2", function () {
    async function setup(pairFee = [997, 1000], adapterFee = pairFee) {
      const [a, b] = await tokens(2);
      const factory = await deploy("MockV2Factory");
      const pair = await deploy("MockDirectV2Pair", [a.target, b.target, ...pairFee]);
      await factory.setPair(a.target, b.target, pair.target);
      await a.mint(pair.target, 1_000_000); await b.mint(pair.target, 2_500_000); await pair.sync();
      const s = await executorWith(async (ex) => ({ 2: await deploy("AchV2PairAdapterV2", [ex, [factory.target], [adapterFee[0]], [adapterFee[1]]]) }), { fee: 0 });
      await fund(s.user, s.ex, a, 1_000_000);
      await fund(s.user, s.ex, b, 1_000_000);
      return { ...s, a, b, factory, pair, adapter: s.adapters[2] };
    }

    for (const fee of [[997, 1000], [9975, 10000], [998, 1000]]) {
      it(`pays the pair's own max output for fee ${fee[0]}/${fee[1]} in both directions`, async () => {
        const s = await setup(fee);
        const outB = v2Out(50000n, 1_000_000n, 2_500_000n, BigInt(fee[0]), BigInt(fee[1]));
        await s.run(s.a.target, s.b.target, 50000, route([[50000, [[2, s.b.target, v2Payload(s.factory.target)]]]]));
        assert.equal(await s.b.balanceOf(s.user.address), 1_000_000n + outB);
        const outA = v2Out(30000n, 2_500_000n - outB, 1_050_000n, BigInt(fee[0]), BigInt(fee[1]));
        await s.run(s.b.target, s.a.target, 30000, route([[30000, [[2, s.a.target, v2Payload(s.factory.target)]]]]));
        assert.equal(await s.a.balanceOf(s.user.address), 1_000_000n - 50000n + outA);
        for (const t of [s.a, s.b]) { assert.equal(await t.balanceOf(s.adapter.target), 0n); assert.equal(await t.balanceOf(s.ex.target), 0n); }
      });
    }

    it("an understated fee makes the pair revert instead of overpaying", async () => {
      const s = await setup([997, 1000], [998, 1000]);
      await rejected(s.run(s.a.target, s.b.target, 50000, route([[50000, [[2, s.b.target, v2Payload(s.factory.target)]]]])), "K");
      assert.equal(await s.a.balanceOf(s.user.address), 1_000_000n);
    });

    it("rejects unconfigured factories, missing pairs, payloads, taxed hops and other callers", async () => {
      const s = await setup();
      const [c] = await tokens(1);
      const rogue = await deploy("MockV2Factory");
      await rogue.setPair(s.a.target, s.b.target, s.pair.target);
      const go = (out, data) => s.run(s.a.target, out, 10, route([[10, [[2, out, data]]]]));
      await rejected(go(s.b.target, v2Payload(rogue.target)), "factory");
      await rejected(go(c.target, v2Payload(s.factory.target)), "pool");
      await rejected(go(s.b.target, clPayload(s.factory.target, 1)), "payload");
      await rejected(s.adapter.connect(s.stranger).swap(s.a.target, s.b.target, 10, v2Payload(s.factory.target)), "not executor");
      // A token taxing transfers into the pair leaves it short: the pair's own check reverts.
      const taxed = await deploy("MockTaxedToken");
      const taxedPair = await deploy("MockDirectV2Pair", [taxed.target, s.b.target, 997, 1000]);
      await s.factory.setPair(taxed.target, s.b.target, taxedPair.target);
      await taxed.mint(taxedPair.target, 1_000_000); await s.b.mint(taxedPair.target, 1_000_000); await taxedPair.sync();
      await taxed.mint(s.user.address, 10000);
      await rejected(s.run(taxed.target, s.b.target, 1000, route([[1000, [[2, s.b.target, v2Payload(s.factory.target)]]]])), "UnsupportedToken|K");
    });

    it("validates its fixed fee configuration", async () => {
      const [executor] = await ethers.getSigners();
      const f = await deploy("MockV2Factory");
      const make = (m, d, fs = [f.target]) => deploy("AchV2PairAdapterV2", [executor.address, fs, m, d]);
      await rejected(make([], []), "config length");
      await rejected(make([997], [999]), "denominator");
      await rejected(make([1000], [1000]), "fee");
      await rejected(make([899], [1000]), "fee");
      await rejected(make([99995], [100000]), "fee");
      await rejected(make([997, 997], [1000, 1000], [f.target, f.target]), "duplicate factory");
      const adapter = await make([9975], [10000]);
      assert.equal((await adapter.feeConfig(f.target)).multiplier, 9975n);
    });
  });

  describe("AchLunyaPoolAdapterV2", function () {
    async function setup() {
      const [a, b] = await tokens(2);
      const factory = await deploy("MockLunyaFactory");
      const cl = await deploy("MockDirectCLPool", [a.target, b.target, LUNYA_CALLBACK]);
      const cp = await deploy("MockDirectCLPool", [a.target, b.target, LUNYA_CALLBACK]);
      await factory.setPool(a.target, b.target, 0, cl.target);
      await factory.setPool(b.target, a.target, 1, cp.target);
      for (const pool of [cl, cp]) { await a.mint(pool.target, 100000); await b.mint(pool.target, 100000); }
      const s = await executorWith(async (ex) => ({ 5: await deploy("AchLunyaPoolAdapterV2", [ex, factory.target, LUNYA_CALLBACK]) }), { fee: 0 });
      await fund(s.user, s.ex, a, 100000);
      await fund(s.user, s.ex, b, 100000);
      return { ...s, a, b, factory, cl, cp, adapter: s.adapters[5] };
    }

    it("swaps exactly the input on each pool type, both directions", async () => {
      const s = await setup();
      await s.run(s.a.target, s.b.target, 1000, route([[600, [[5, s.b.target, lunyaPayload(s.factory.target, 0)]]], [400, [[5, s.b.target, lunyaPayload(s.factory.target, 1)]]]]));
      assert.equal(await s.b.balanceOf(s.user.address), 102000n);
      await s.run(s.b.target, s.a.target, 500, route([[500, [[5, s.a.target, lunyaPayload(s.factory.target, 1)]]]]));
      assert.equal(await s.a.balanceOf(s.user.address), 100000n);
      assert.equal(await s.adapter.callbackSelector(), LUNYA_CALLBACK);
      assert.equal(await s.adapter.poolFor(s.b.target, s.a.target, s.factory.target, 0), s.cl.target);
    });

    it("rejects other factories, pool types beyond stable, payloads, callers and every callback abuse", async () => {
      const s = await setup();
      const go = (data) => s.run(s.a.target, s.b.target, 100, route([[100, [[5, s.b.target, data]]]]));
      const rogue = await deploy("MockLunyaFactory");
      await rogue.setPool(s.a.target, s.b.target, 0, s.cl.target);
      await rejected(go(lunyaPayload(rogue.target, 0)), "pool");
      await rejected(go(lunyaPayload(s.factory.target, 3)), "pool");
      await rejected(go(lunyaPayload(s.factory.target, 2)), "pool");
      await rejected(go(v2Payload(s.factory.target)), "payload");
      await rejected(s.adapter.connect(s.stranger).swap(s.a.target, s.b.target, 100, lunyaPayload(s.factory.target, 0)), "not executor");
      for (const [mode, reason] of [[1, "partial fill"], [2, "missing callback"], [3, "callback sender"], [4, "callback selector"], [5, "partial fill"]]) {
        await s.cl.setMode(mode);
        await rejected(go(lunyaPayload(s.factory.target, 0)), reason);
      }
      await s.cl.setMode(0);
      await rejected(deploy("AchLunyaPoolAdapterV2", [s.ex.target, s.stranger.address, LUNYA_CALLBACK]), "factory");
      await rejected(deploy("AchLunyaPoolAdapterV2", [s.ex.target, s.factory.target, "0x00000000"]), "selector");
    });
  });

  describe("AchV4HookAdapterV2", function () {
    it("executes hooked keys by default, applies an owner denial at once, and enforces exact fills and hook data", async () => {
      const [a, b, hook] = await tokens(3);
      const manager = await deploy("MockPoolManager");
      const [owner] = await ethers.getSigners();
      const s = await executorWith(async (ex, usdc) => ({ 4: await deploy("AchV4HookAdapterV2", [ex, manager.target, usdc.target, SCALE, owner.address]) }), { fee: 0 });
      const adapter = s.adapters[4];
      await b.mint(manager.target, 100000);
      await fund(s.user, s.ex, a, 100000);
      const sorted = BigInt(a.target) < BigInt(b.target);
      const key = [sorted ? a.target : b.target, sorted ? b.target : a.target, 10000, 200, hook.target];
      const data = (hookData = "0x", k = key) => abi.encode([keyType, "bool", "uint160", "bytes"], [k, sorted, 0, hookData]);
      const go = (d) => s.run(a.target, b.target, 1000, route([[1000, [[4, b.target, d]]]]));
      await go(data("0x1234"));
      assert.equal(await b.balanceOf(s.user.address), 2000n);
      assert.equal(await a.balanceOf(manager.target), 1000n);
      await rejected(adapter.renounceOwnership(), "ownership required");
      await rejected(adapter.connect(s.stranger).setHookDenied(hook.target, true), "OwnableUnauthorizedAccount");
      await rejected(adapter.setHookDenied(ZERO, true), "hook");
      await adapter.setHookDenied(hook.target, true);
      await rejected(go(data()), "hook denied");
      await adapter.setHookDenied(hook.target, false);
      await manager.setFillBps(9000);
      await rejected(go(data()), "partial fill");
      await manager.setFillBps(10000);
      await rejected(go(data("0x" + "01".repeat(1025))), "hook data");
      await rejected(go(data("0x01", [key[0], key[1], 500, 10, ZERO])), "hook data");
      await rejected(go(data("0x", [key[1], key[0], 500, 10, ZERO])), "order");
      await rejected(go(data("0x", [key[0], key[1], 500, 0, ZERO])), "spacing");
      // The key must hold the step's tokens, in the stated direction.
      await rejected(s.run(a.target, b.target, 1000, route([[1000, [[4, b.target, abi.encode([keyType, "bool", "uint160", "bytes"], [key, !sorted, 0, "0x"])]]]])), "input");
      await rejected(adapter.unlockCallback("0x"), "not manager");
      await rejected(adapter.connect(s.stranger).swap(a.target, b.target, 1, data()), "not executor");
    });

    it("rejects changed, missing and replayed callbacks and an unsettled manager exit", async () => {
      const [a, b] = await tokens(2);
      const manager = await deploy("ExecutionV4ManagerMock");
      const [owner] = await ethers.getSigners();
      const s = await executorWith(async (ex, usdc) => ({ 4: await deploy("AchV4HookAdapterV2", [ex, manager.target, usdc.target, SCALE, owner.address]) }), { fee: 0 });
      await b.mint(manager.target, 100000);
      await fund(s.user, s.ex, a, 100000);
      const sorted = BigInt(a.target) < BigInt(b.target);
      const key = [sorted ? a.target : b.target, sorted ? b.target : a.target, 500, 10, ZERO];
      const r = route([[1000, [[4, b.target, abi.encode([keyType, "bool", "uint160", "bytes"], [key, sorted, 0, "0x"])]]]]);
      for (const [mode, reason] of [[1, "callback context"], [2, "missing callback"], [3, "callback context"], [4, "currency not settled"]]) {
        await manager.setMode(mode);
        await rejected(s.run(a.target, b.target, 1000, r), reason);
        assert.equal(await a.balanceOf(s.user.address), 100000n);
      }
      await manager.setMode(0);
      await s.run(a.target, b.target, 1000, r);
      assert.equal(await b.balanceOf(s.user.address), 2000n);
    });

    it("settles a pool on the native currency from the USDC balance and takes native output straight to the executor", async () => {
      const [b] = await tokens(1);
      const manager = await deploy("MockPoolManager");
      const [owner] = await ethers.getSigners();
      const s = await executorWith(async (ex, usdc) => ({ 4: await deploy("AchV4HookAdapterV2", [ex, manager.target, usdc.target, SCALE, owner.address]) }), { fee: 0 });
      const adapter = s.adapters[4];
      await b.mint(manager.target, 10n ** 18n);
      // MockArcUsdc moves its ERC20 view without the native coin (Arc moves both); give the adapter the native it then spends.
      await network.provider.send("hardhat_setBalance", [adapter.target, "0x" + (5000n * SCALE).toString(16)]);
      const key = [ZERO, b.target, 500, 10, ZERO];
      const buy = route([[1000, [[4, b.target, abi.encode([keyType, "bool", "uint160", "bytes"], [key, true, 0, "0x"])]]]]);
      // Native in: 1000 USDC units settle as 1000e12 wei; the mock pays 2x of what was specified.
      await s.run(ZERO, b.target, 1000n * SCALE, buy, { value: 1000n * SCALE });
      assert.equal(await b.balanceOf(s.user.address), 2000n * SCALE);
      // Native out: taken to the executor as native, paid to the recipient as native.
      await network.provider.send("hardhat_setBalance", [manager.target, "0x" + (10n ** 21n).toString(16)]);
      await b.connect(s.user).approve(s.ex.target, ethers.MaxUint256);
      const sink = s.stranger.address;
      // Less than one ERC20 unit of native out is no output.
      await b.mint(s.user.address, 500n);
      await rejected(s.run(b.target, ZERO, 500n, route([[500, [[4, s.usdc.target, abi.encode([keyType, "bool", "uint160", "bytes"], [key, false, 0, "0x"])]]]]), { recipient: sink }), "Slippage");
      const bigSell = route([[5n * SCALE, [[4, s.usdc.target, abi.encode([keyType, "bool", "uint160", "bytes"], [key, false, 0, "0x"])]]]]);
      await b.mint(s.user.address, 5n * SCALE);
      const before2 = await ethers.provider.getBalance(sink);
      await s.run(b.target, ZERO, 5n * SCALE, bigSell, { recipient: sink });
      assert.equal((await ethers.provider.getBalance(sink)) - before2, 10n * SCALE);
    });
  });

  describe("AchVirtualsBondingAdapterV2", function () {
    async function setup() {
      const [, , vault] = await ethers.getSigners();
      const asset = await deploy("MockERC20", ["Virtual Protocol", "VIRTUAL", 18]);
      const token = await deploy("MockERC20", ["Launch", "LAUNCH", 18]);
      const factory = await deploy("MockVirtualsFactory");
      const router = await deploy("MockVirtualsRouter", [asset.target, vault.address]);
      const bonding = await deploy("MockVirtualsBonding", [router.target]);
      const pair = await deploy("MockVirtualsPair");
      await factory.setPair(token.target, asset.target, pair.target);
      await router.setCurve(token.target, 1_000_000_000n * E18, 6_000n * E18);
      await token.mint(router.target, 1_000_000_000n * E18);
      await asset.mint(router.target, 200n * E18);
      await bonding.setTrading(token.target, true);
      const s = await executorWith(async (ex) => ({ 6: await deploy("AchVirtualsBondingAdapterV2", [ex, bonding.target, router.target, factory.target, asset.target]) }), { fee: 0 });
      await fund(s.user, s.ex, asset, 100n * E18);
      return { ...s, vault, asset, token, factory, router, bonding, adapter: s.adapters[6] };
    }
    const payload = (b) => abi.encode(["address"], [b]);

    it("buys and sells exactly the input through Bonding, approving only the router, for the input, reset afterwards", async () => {
      const s = await setup();
      const expectedBuy = await s.router.quoteBuy(s.token.target, 10n * E18);
      await s.run(s.asset.target, s.token.target, 10n * E18, route([[10n * E18, [[6, s.token.target, payload(s.bonding.target)]]]]));
      assert.equal(await s.token.balanceOf(s.user.address), expectedBuy);
      assert.equal(await s.asset.balanceOf(s.vault.address), (10n * E18) / 100n);
      assert.equal(await s.asset.allowance(s.adapter.target, s.router.target), 0n);
      await s.token.connect(s.user).approve(s.ex.target, ethers.MaxUint256);
      const expectedSell = await s.router.quoteSell(s.token.target, expectedBuy);
      await s.run(s.token.target, s.asset.target, expectedBuy, route([[expectedBuy, [[6, s.asset.target, payload(s.bonding.target)]]]]));
      assert.equal(await s.asset.balanceOf(s.user.address), 90n * E18 + expectedSell);
      for (const t of [s.asset, s.token]) { assert.equal(await t.balanceOf(s.adapter.target), 0n); assert.equal(await t.balanceOf(s.ex.target), 0n); }
    });

    it("refuses other bonding contracts, tokens without a curve, payloads and other callers", async () => {
      const s = await setup();
      const [other] = await tokens(1);
      await rejected(s.run(s.asset.target, s.token.target, E18, route([[E18, [[6, s.token.target, payload(s.stranger.address)]]]])), "payload");
      await rejected(s.run(s.asset.target, other.target, E18, route([[E18, [[6, other.target, payload(s.bonding.target)]]]])), "pair");
      await rejected(s.adapter.connect(s.stranger).swap(s.asset.target, s.token.target, E18, payload(s.bonding.target)), "not executor");
      await s.bonding.setTrading(s.token.target, false);
      await rejected(s.run(s.asset.target, s.token.target, E18, route([[E18, [[6, s.token.target, payload(s.bonding.target)]]]])), "reverted|trading|not");
    });
  });

  describe("a route across adapters", function () {
    it("settles a split, multi-hop route through V2 pair and CL pool adapters with one fee and no residue anywhere", async () => {
      const [a, b, c] = await tokens(3);
      const v2Factory = await deploy("MockV2Factory");
      const clFactory = await deploy("MockV3Factory");
      const pairAB = await deploy("MockDirectV2Pair", [a.target, b.target, 997, 1000]);
      await v2Factory.setPair(a.target, b.target, pairAB.target);
      await a.mint(pairAB.target, 1_000_000); await b.mint(pairAB.target, 1_000_000); await pairAB.sync();
      const poolBC = await deploy("MockDirectCLPool", [b.target, c.target, UNI_CALLBACK]);
      const poolAC = await deploy("MockDirectCLPool", [a.target, c.target, UNI_CALLBACK]);
      await clFactory.setPool(b.target, c.target, 500, poolBC.target);
      await clFactory.setPool(a.target, c.target, 3000, poolAC.target);
      await c.mint(poolBC.target, 1_000_000); await c.mint(poolAC.target, 1_000_000);
      const s = await executorWith(async (ex) => ({
        2: await deploy("AchV2PairAdapterV2", [ex, [v2Factory.target], [997], [1000]]),
        3: await deploy("AchV3PoolAdapterV2", [ex, [clFactory.target], [1], [UNI_CALLBACK]]),
      }));
      await fund(s.user, s.ex, a, 100000);
      const r = route([[6000n, [[2, b.target, v2Payload(v2Factory.target)], [3, c.target, clPayload(clFactory.target, 500)]]], [4000n, [[3, c.target, clPayload(clFactory.target, 3000)]]]]);
      const gross = v2Out(6000n, 1_000_000n, 1_000_000n, 997n, 1000n) * 2n + 8000n;
      const fee = (gross * 25n) / 10000n;
      await rejected(s.run(a.target, c.target, 10000n, r, { min: gross }), "Slippage");
      await s.run(a.target, c.target, 10000n, r, { min: gross - fee });
      assert.equal(await c.balanceOf(s.user.address), gross - fee);
      assert.equal(await c.balanceOf(s.safe.address), fee);
      for (const t of [a, b, c]) for (const holder of [s.ex, s.adapters[2], s.adapters[3]]) assert.equal(await t.balanceOf(holder.target), 0n);
    });
  });
});
