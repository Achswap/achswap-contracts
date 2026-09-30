const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const keyType = "tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)";
const BRANCH = "tuple(uint256 amountIn,tuple(uint16 adapterId,address tokenOut,bytes data)[] steps)[]";
const selectorOf = (sig) => ethers.id(sig).slice(0, 10);
const UNI_CALLBACK = selectorOf("uniswapV3SwapCallback(int256,int256,bytes)");
const ACH_CALLBACK = selectorOf("AchSwapV3SwapCallback(int256,int256,bytes)");

async function deploy(name, args = []) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment();
  return c;
}
async function rejected(promise, text) {
  await assert.rejects(promise, (error) => {
    let reason = error.message;
    if (typeof error.data === "string" && error.data.startsWith("0x08c379a0")) {
      reason += " " + abi.decode(["string"], "0x" + error.data.slice(10))[0];
    }
    assert.match(reason, new RegExp(text));
    return true;
  });
}
async function tokens(n = 3) {
  return Promise.all([...Array(n)].map((_, i) => deploy("MockERC20", ["T" + i, "T" + i, 6])));
}
const clPayload = (factory, key) => abi.encode(["address", "int24"], [factory, key]);
const v2Payload = (factory) => abi.encode(["address"], [factory]);
function v2Out(amountIn, reserveIn, reserveOut, m, d) {
  const withFee = amountIn * m;
  return withFee * reserveOut / (reserveIn * d + withFee);
}

describe("Direct-pool execution adapters", function () {
  describe("AchV3PoolExecutionAdapter", function () {
    async function setup() {
      const [executor, stranger] = await ethers.getSigners();
      const [a, b] = await tokens(2);
      const feeFactory = await deploy("MockV3Factory");
      const spacingFactory = await deploy("MockSpacingPoolFactory");
      const uniPool = await deploy("MockDirectCLPool", [a.target, b.target, UNI_CALLBACK]);
      const achPool = await deploy("MockDirectCLPool", [a.target, b.target, ACH_CALLBACK]);
      await feeFactory.setPool(a.target, b.target, 500, uniPool.target);
      await spacingFactory.setPool(a.target, b.target, 50, achPool.target);
      for (const pool of [uniPool, achPool]) { await a.mint(pool.target, 100000); await b.mint(pool.target, 100000); }
      const adapter = await deploy("AchV3PoolExecutionAdapter", [executor.address,
        [feeFactory.target, spacingFactory.target], [1, 2], [UNI_CALLBACK, ACH_CALLBACK]]);
      await a.mint(adapter.target, 10017);
      await b.mint(adapter.target, 10017);
      return { executor, stranger, a, b, feeFactory, spacingFactory, uniPool, achPool, adapter };
    }

    it("swaps exactly the input on fee-keyed and spacing-keyed pools, both directions, repeatedly", async function () {
      const s = await setup();
      await s.adapter.execute(s.a.target, s.b.target, 1000, clPayload(s.feeFactory.target, 500), s.executor.address);
      assert.equal(await s.b.balanceOf(s.executor.address), 2000n);
      assert.equal(await s.a.balanceOf(s.adapter.target), 9017n);
      // A second step in the same flow must not see the first step's context.
      await s.adapter.execute(s.a.target, s.b.target, 500, clPayload(s.spacingFactory.target, 50), s.executor.address);
      assert.equal(await s.b.balanceOf(s.executor.address), 3000n);
      await s.adapter.execute(s.b.target, s.a.target, 700, clPayload(s.spacingFactory.target, 50), s.executor.address);
      assert.equal(await s.a.balanceOf(s.executor.address), 1400n);
      assert.equal(await s.b.balanceOf(s.adapter.target), 9317n);
      assert.equal(await s.adapter.poolFor(s.b.target, s.a.target, s.feeFactory.target, 500), s.uniPool.target);
      assert.deepEqual([...(await s.adapter.factories())], [s.feeFactory.target, s.spacingFactory.target]);
    });

    it("rejects callers, recipients, unconfigured factories, unknown keys, payloads and value", async function () {
      const s = await setup();
      const ok = clPayload(s.feeFactory.target, 500);
      await rejected(s.adapter.connect(s.stranger).execute(s.a.target, s.b.target, 10, ok, s.executor.address), "not executor");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, ok, s.stranger.address), "recipient");
      const rogue = await deploy("MockV3Factory");
      await rogue.setPool(s.a.target, s.b.target, 500, s.uniPool.target);
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, clPayload(rogue.target, 500), s.executor.address), "pool");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, clPayload(s.feeFactory.target, 3000), s.executor.address), "pool");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, clPayload(s.feeFactory.target, 1000000), s.executor.address), "pool");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, clPayload(s.spacingFactory.target, 0), s.executor.address), "pool");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, v2Payload(s.feeFactory.target), s.executor.address), "payload");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, ok, s.executor.address, { value: 1 }), "ERC20 only");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 20000, ok, s.executor.address), "funding");
    });

    it("pays only the active pool, once, under its selector, for the full input", async function () {
      const s = await setup();
      const data = clPayload(s.feeFactory.target, 500);
      for (const [mode, reason] of [[1, "partial fill"], [2, "missing callback"], [3, "callback replay"],
        [4, "callback selector"], [5, "partial fill"], [6, "partial fill"]]) {
        await s.uniPool.setMode(mode);
        await rejected(s.adapter.execute(s.a.target, s.b.target, 1000, data, s.executor.address), reason);
        assert.equal(await s.a.balanceOf(s.adapter.target), 10017n);
        assert.equal(await s.b.balanceOf(s.executor.address), 0n);
      }
      await s.uniPool.setMode(0);
      const callback = s.uniPool.interface.getAbiCoder().encode(["int256", "int256", "bytes"], [1000, -2000, "0x"]);
      // Outside a swap, or from anyone but the pool, the callback is dead.
      await rejected(s.stranger.sendTransaction({ to: s.adapter.target, data: UNI_CALLBACK + callback.slice(2) }), "callback sender");
      await network.provider.send("hardhat_setBalance", [s.uniPool.target, "0x100000000000000000"]);
      await network.provider.send("hardhat_impersonateAccount", [s.uniPool.target]);
      const poolSigner = await ethers.getSigner(s.uniPool.target);
      await rejected(poolSigner.sendTransaction({ to: s.adapter.target, data: UNI_CALLBACK + callback.slice(2) }), "callback sender");
      await network.provider.send("hardhat_stopImpersonatingAccount", [s.uniPool.target]);
      await s.adapter.execute(s.a.target, s.b.target, 1000, data, s.executor.address);
      assert.equal(await s.b.balanceOf(s.executor.address), 2000n);
    });

    it("validates its fixed configuration", async function () {
      const [executor] = await ethers.getSigners();
      const f = await deploy("MockV3Factory");
      const g = await deploy("MockSpacingPoolFactory");
      const make = (args) => deploy("AchV3PoolExecutionAdapter", [executor.address, ...args]);
      await rejected(make([[], [], []]), "config length");
      await rejected(make([[f.target], [1, 2], [UNI_CALLBACK]]), "config length");
      await rejected(make([[executor.address], [1], [UNI_CALLBACK]]), "factory");
      await rejected(make([[f.target], [3], [UNI_CALLBACK]]), "key mode");
      await rejected(make([[f.target], [1], ["0x00000000"]]), "selector");
      await rejected(make([[f.target, f.target], [1, 1], [UNI_CALLBACK, UNI_CALLBACK]]), "duplicate factory");
      const adapter = await make([[f.target, g.target], [1, 2], [UNI_CALLBACK, ACH_CALLBACK]]);
      const config = await adapter.factoryConfig(g.target);
      assert.equal(config.keyMode, 2n);
      assert.equal(config.callbackSelector, ACH_CALLBACK);
    });
  });

  describe("AchV2PairExecutionAdapter", function () {
    async function setup(pairFee = [997, 1000], adapterFee = pairFee) {
      const [executor, stranger] = await ethers.getSigners();
      const [a, b] = await tokens(2);
      const factory = await deploy("MockV2Factory");
      const pair = await deploy("MockDirectV2Pair", [a.target, b.target, ...pairFee]);
      await factory.setPair(a.target, b.target, pair.target);
      await a.mint(pair.target, 1_000_000); await b.mint(pair.target, 2_500_000); await pair.sync();
      const adapter = await deploy("AchV2PairExecutionAdapter", [executor.address, [factory.target], [adapterFee[0]], [adapterFee[1]]]);
      await a.mint(adapter.target, 100017); await b.mint(adapter.target, 100017);
      return { executor, stranger, a, b, factory, pair, adapter };
    }

    for (const fee of [[997, 1000], [9975, 10000], [998, 1000]]) {
      it(`pays the pair's own max output for fee ${fee[0]}/${fee[1]} in both directions`, async function () {
        const s = await setup(fee);
        const reserveA = 1_000_000n, reserveB = 2_500_000n;
        const outB = v2Out(50000n, reserveA, reserveB, BigInt(fee[0]), BigInt(fee[1]));
        await s.adapter.execute(s.a.target, s.b.target, 50000, v2Payload(s.factory.target), s.executor.address);
        assert.equal(await s.b.balanceOf(s.executor.address), outB);
        assert.equal(await s.a.balanceOf(s.adapter.target), 50017n);
        const outA = v2Out(30000n, reserveB - outB, reserveA + 50000n, BigInt(fee[0]), BigInt(fee[1]));
        await s.adapter.execute(s.b.target, s.a.target, 30000, v2Payload(s.factory.target), s.executor.address);
        assert.equal(await s.a.balanceOf(s.executor.address), outA);
      });
    }

    it("an understated fee makes the pair revert instead of overpaying", async function () {
      const s = await setup([997, 1000], [998, 1000]);
      await rejected(s.adapter.execute(s.a.target, s.b.target, 50000, v2Payload(s.factory.target), s.executor.address), "K");
      assert.equal(await s.a.balanceOf(s.adapter.target), 100017n);
    });

    it("rejects unconfigured factories, missing pairs, payloads, taxed hops and callers", async function () {
      const s = await setup();
      const [c] = await tokens(1);
      const rogue = await deploy("MockV2Factory");
      await rogue.setPair(s.a.target, s.b.target, s.pair.target);
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, v2Payload(rogue.target), s.executor.address), "factory");
      await rejected(s.adapter.execute(s.a.target, c.target, 10, v2Payload(s.factory.target), s.executor.address), "pool");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, clPayload(s.factory.target, 1), s.executor.address), "payload");
      await rejected(s.adapter.connect(s.stranger).execute(s.a.target, s.b.target, 10, v2Payload(s.factory.target), s.executor.address), "not executor");
      await rejected(s.adapter.execute(s.a.target, s.b.target, 10, v2Payload(s.factory.target), s.executor.address, { value: 1 }), "ERC20 only");
      const taxed = await deploy("MockTaxedToken");
      const taxedPair = await deploy("MockDirectV2Pair", [taxed.target, s.b.target, 997, 1000]);
      await s.factory.setPair(taxed.target, s.b.target, taxedPair.target);
      await taxed.mint(taxedPair.target, 1_000_000); await s.b.mint(taxedPair.target, 1_000_000); await taxedPair.sync();
      await taxed.mint(s.adapter.target, 10000);
      await rejected(s.adapter.execute(taxed.target, s.b.target, 1000, v2Payload(s.factory.target), s.executor.address), "transfer");
    });

    it("validates its fixed fee configuration", async function () {
      const [executor] = await ethers.getSigners();
      const f = await deploy("MockV2Factory");
      const make = (m, d, fs = [f.target]) => deploy("AchV2PairExecutionAdapter", [executor.address, fs, m, d]);
      await rejected(make([], []), "config length");
      await rejected(make([997], [999]), "denominator");
      await rejected(make([1000], [1000]), "fee");
      await rejected(make([899], [1000]), "fee");
      await rejected(make([99995], [100000]), "fee");
      await rejected(make([997, 997], [1000, 1000], [f.target, f.target]), "duplicate factory");
      const adapter = await make([9975], [10000]);
      const fee = await adapter.feeConfig(f.target);
      assert.equal(fee.multiplier, 9975n);
      assert.equal(fee.denominator, 10000n);
    });
  });

  describe("AchV4HookExecutionAdapter", function () {
    it("executes hooked keys by default and applies an owner denial immediately", async function () {
      const [executor, stranger] = await ethers.getSigners();
      const [a, b, hook] = await tokens();
      const manager = await deploy("MockPoolManager");
      const adapter = await deploy("AchV4HookExecutionAdapter", [executor.address, manager.target, executor.address]);
      await rejected(adapter.renounceOwnership(), "ownership required");
      await a.mint(adapter.target, 3017);
      await b.mint(manager.target, 10000);
      const sorted = BigInt(a.target) < BigInt(b.target);
      const key = [sorted ? a.target : b.target, sorted ? b.target : a.target, 10000, 200, hook.target];
      const payload = (hookData = "0x") => abi.encode([keyType, "bool", "uint160", "bytes"], [key, sorted, 0, hookData]);
      await adapter.execute(a.target, b.target, 1000, payload("0x1234"), executor.address);
      assert.equal(await b.balanceOf(executor.address), 2000n);
      await rejected(adapter.connect(stranger).setHookDenied(hook.target, true), "OwnableUnauthorizedAccount");
      await rejected(adapter.setHookDenied(ZERO, true), "hook");
      await adapter.setHookDenied(hook.target, true);
      await rejected(adapter.execute(a.target, b.target, 1000, payload(), executor.address), "hook denied");
      await adapter.setHookDenied(hook.target, false);
      await manager.setFillBps(9000);
      await rejected(adapter.execute(a.target, b.target, 1000, payload(), executor.address), "partial fill");
      await manager.setFillBps(10000);
      await rejected(adapter.execute(a.target, b.target, 1000, payload("0x" + "01".repeat(1025)), executor.address), "hook data");
      await adapter.execute(a.target, b.target, 1000, payload(), executor.address);
      assert.equal(await a.balanceOf(adapter.target), 1017n);
      assert.equal(await b.balanceOf(executor.address), 4000n);
      const hookless = abi.encode([keyType, "bool", "uint160", "bytes"], [[key[0], key[1], 500, 10, ZERO], sorted, 0, "0x01"]);
      await rejected(adapter.execute(a.target, b.target, 1000, hookless, executor.address), "hook data");
      await rejected(adapter.unlockCallback("0x"), "not manager");
    });

    it("rejects changed, missing and replayed callbacks and an unsettled manager exit", async function () {
      const [executor] = await ethers.getSigners();
      const [a, b] = await tokens(2);
      const manager = await deploy("ExecutionV4ManagerMock");
      const adapter = await deploy("AchV4HookExecutionAdapter", [executor.address, manager.target, executor.address]);
      await a.mint(adapter.target, 1017);
      await b.mint(manager.target, 10000);
      const sorted = BigInt(a.target) < BigInt(b.target);
      const key = [sorted ? a.target : b.target, sorted ? b.target : a.target, 500, 10, ZERO];
      const data = abi.encode([keyType, "bool", "uint160", "bytes"], [key, sorted, 0, "0x"]);
      for (const [mode, reason] of [[1, "callback context"], [2, "missing callback"], [3, "callback context"], [4, "currency not settled"]]) {
        await manager.setMode(mode);
        await rejected(adapter.execute(a.target, b.target, 1000, data, executor.address), reason);
        assert.equal(await a.balanceOf(adapter.target), 1017n);
      }
      await manager.setMode(0);
      await adapter.execute(a.target, b.target, 1000, data, executor.address);
      assert.equal(await b.balanceOf(executor.address), 2000n);
    });
  });

  describe("AchRouteExecutor with direct-pool adapters", function () {
    it("settles a split, multi-hop route across V2 pair and CL pool adapters with one fee", async function () {
      const [owner, user, safe] = await ethers.getSigners();
      const [a, b, c] = await tokens(3);
      const ex = await deploy("AchRouteExecutor", [safe.address, 25, ZERO, 1]);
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
      const v2 = await deploy("AchV2PairExecutionAdapter", [ex.target, [v2Factory.target], [997], [1000]]);
      const cl = await deploy("AchV3PoolExecutionAdapter", [ex.target, [clFactory.target], [1], [UNI_CALLBACK]]);
      await ex.addInitialAdapter(1, v2.target);
      await ex.addInitialAdapter(2, cl.target);
      await ex.activate();
      await a.mint(user.address, 100000);
      await a.connect(user).approve(ex.target, ethers.MaxUint256);

      const route = abi.encode(["uint8", BRANCH], [1, [
        [6000n, [[1, b.target, v2Payload(v2Factory.target)], [2, c.target, clPayload(clFactory.target, 500)]]],
        [4000n, [[2, c.target, clPayload(clFactory.target, 3000)]]],
      ]]);
      const hopB = v2Out(6000n, 1_000_000n, 1_000_000n, 997n, 1000n);
      const gross = hopB * 2n + 8000n;
      const fee = gross * 25n / 10000n;
      const req = [a.target, c.target, user.address, 10000n, gross - fee, 9999999999n, 1n];
      await ex.connect(user).execute(req, [ZERO, 0], route);
      assert.equal(await c.balanceOf(user.address), gross - fee);
      assert.equal(await c.balanceOf(safe.address), fee);
      for (const t of [a, b, c]) {
        assert.equal(await t.balanceOf(ex.target), 0n);
        assert.equal(await t.balanceOf(v2.target), 0n);
        assert.equal(await t.balanceOf(cl.target), 0n);
      }
      // One unit more than the route can pay reverts atomically.
      await rejected(ex.connect(user).execute([...req.slice(0, 4), gross, ...req.slice(5)], [ZERO, 0], route), "Slippage|0x7dd37f70");
      assert.equal(await a.balanceOf(user.address), 90000n);
      void owner;
    });
  });
});
