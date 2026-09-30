const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const BRANCH = "tuple(uint256 amountIn,tuple(uint16 adapterId,address tokenOut,bytes data)[] steps)[]";
// Lunya's swap callback selector, as its pools call it on Arc mainnet.
const LUNYA_CALLBACK = "0xd9c40d3a";
const UNI_CALLBACK = ethers.id("uniswapV3SwapCallback(int256,int256,bytes)").slice(0, 10);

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
const payload = (factory, poolType) => abi.encode(["address", "uint8"], [factory, poolType]);

describe("AchLunyaPoolExecutionAdapter", function () {
  async function setup() {
    const [executor, stranger] = await ethers.getSigners();
    const [a, b] = await Promise.all([0, 1].map((i) => deploy("MockERC20", ["T" + i, "T" + i, 6])));
    const factory = await deploy("MockLunyaFactory");
    const cl = await deploy("MockDirectCLPool", [a.target, b.target, LUNYA_CALLBACK]);
    const cp = await deploy("MockDirectCLPool", [a.target, b.target, LUNYA_CALLBACK]);
    await factory.setPool(a.target, b.target, 0, cl.target);
    await factory.setPool(b.target, a.target, 1, cp.target);
    for (const pool of [cl, cp]) { await a.mint(pool.target, 100000); await b.mint(pool.target, 100000); }
    const adapter = await deploy("AchLunyaPoolExecutionAdapter", [executor.address, factory.target, LUNYA_CALLBACK]);
    await a.mint(adapter.target, 10017);
    await b.mint(adapter.target, 10017);
    return { executor, stranger, a, b, factory, cl, cp, adapter };
  }

  it("swaps exactly the input on the factory's pools, both directions and pool types, repeatedly", async function () {
    const s = await setup();
    await s.adapter.execute(s.a.target, s.b.target, 1000, payload(s.factory.target, 0), s.executor.address);
    assert.equal(await s.b.balanceOf(s.executor.address), 2000n);
    // A second step in the same flow must not see the first step's context.
    await s.adapter.execute(s.b.target, s.a.target, 700, payload(s.factory.target, 0), s.executor.address);
    assert.equal(await s.a.balanceOf(s.executor.address), 1400n);
    await s.adapter.execute(s.a.target, s.b.target, 500, payload(s.factory.target, 1), s.executor.address);
    assert.equal(await s.b.balanceOf(s.executor.address), 3000n);
    assert.equal(await s.a.balanceOf(s.adapter.target), 8517n);
    assert.equal(await s.b.balanceOf(s.adapter.target), 9317n);
    assert.equal(await s.adapter.poolFor(s.b.target, s.a.target, s.factory.target, 0), s.cl.target);
    assert.equal(await s.adapter.factory(), s.factory.target);
    assert.equal(await s.adapter.callbackSelector(), LUNYA_CALLBACK);
  });

  it("rejects callers, recipients, other factories, unknown pool types, payloads and value", async function () {
    const s = await setup();
    const ok = payload(s.factory.target, 0);
    await rejected(s.adapter.connect(s.stranger).execute(s.a.target, s.b.target, 10, ok, s.executor.address), "not executor");
    await rejected(s.adapter.execute(s.a.target, s.b.target, 10, ok, s.stranger.address), "recipient");
    const rogue = await deploy("MockLunyaFactory");
    await rogue.setPool(s.a.target, s.b.target, 0, s.cl.target);
    await rejected(s.adapter.execute(s.a.target, s.b.target, 10, payload(rogue.target, 0), s.executor.address), "pool");
    await rejected(s.adapter.execute(s.a.target, s.b.target, 10, payload(s.factory.target, 2), s.executor.address), "pool");
    await rejected(s.adapter.execute(s.a.target, s.b.target, 10, payload(s.factory.target, 3), s.executor.address), "pool");
    await rejected(s.adapter.execute(s.a.target, s.b.target, 10, abi.encode(["address"], [s.factory.target]), s.executor.address), "payload");
    await rejected(s.adapter.execute(s.a.target, s.b.target, 10, ok, s.executor.address, { value: 1 }), "ERC20 only");
    await rejected(s.adapter.execute(s.a.target, s.b.target, 20000, ok, s.executor.address), "funding");
  });

  it("pays only the active pool, once, under Lunya's selector, for the full input", async function () {
    const s = await setup();
    const data = payload(s.factory.target, 0);
    for (const [mode, reason] of [[1, "partial fill"], [2, "missing callback"], [3, "callback replay"],
      [4, "callback selector"], [5, "partial fill"], [6, "partial fill"]]) {
      await s.cl.setMode(mode);
      await rejected(s.adapter.execute(s.a.target, s.b.target, 1000, data, s.executor.address), reason);
      assert.equal(await s.a.balanceOf(s.adapter.target), 10017n);
      assert.equal(await s.b.balanceOf(s.executor.address), 0n);
    }
    await s.cl.setMode(0);
    const callback = abi.encode(["int256", "int256", "bytes"], [1000, -2000, "0x"]);
    await rejected(s.stranger.sendTransaction({ to: s.adapter.target, data: LUNYA_CALLBACK + callback.slice(2) }), "callback sender");
    await network.provider.send("hardhat_setBalance", [s.cl.target, "0x100000000000000000"]);
    await network.provider.send("hardhat_impersonateAccount", [s.cl.target]);
    const poolSigner = await ethers.getSigner(s.cl.target);
    await rejected(poolSigner.sendTransaction({ to: s.adapter.target, data: LUNYA_CALLBACK + callback.slice(2) }), "callback sender");
    await network.provider.send("hardhat_stopImpersonatingAccount", [s.cl.target]);
    // A pool calling back under another fork's selector is refused even while its swap runs.
    const uni = await deploy("MockDirectCLPool", [s.a.target, s.b.target, UNI_CALLBACK]);
    await s.factory.setPool(s.a.target, s.b.target, 1, uni.target);
    await s.b.mint(uni.target, 100000);
    await rejected(s.adapter.execute(s.a.target, s.b.target, 1000, payload(s.factory.target, 1), s.executor.address), "callback selector");
    await s.adapter.execute(s.a.target, s.b.target, 1000, data, s.executor.address);
    assert.equal(await s.b.balanceOf(s.executor.address), 2000n);
  });

  it("validates its fixed configuration", async function () {
    const [executor] = await ethers.getSigners();
    const f = await deploy("MockLunyaFactory");
    await rejected(deploy("AchLunyaPoolExecutionAdapter", [executor.address, executor.address, LUNYA_CALLBACK]), "factory");
    await rejected(deploy("AchLunyaPoolExecutionAdapter", [executor.address, f.target, "0x00000000"]), "selector");
    await rejected(deploy("AchLunyaPoolExecutionAdapter", [ZERO, f.target, LUNYA_CALLBACK]), ".");
  });

  it("settles a split route through Lunya and a V3 pool on the route executor with one fee", async function () {
    const [, user, safe] = await ethers.getSigners();
    const [a, b] = await Promise.all([0, 1].map((i) => deploy("MockERC20", ["T" + i, "T" + i, 6])));
    const ex = await deploy("AchRouteExecutor", [safe.address, 25, ZERO, 1]);
    const lunyaFactory = await deploy("MockLunyaFactory");
    const v3Factory = await deploy("MockV3Factory");
    const lunyaPool = await deploy("MockDirectCLPool", [a.target, b.target, LUNYA_CALLBACK]);
    const v3Pool = await deploy("MockDirectCLPool", [a.target, b.target, UNI_CALLBACK]);
    await lunyaFactory.setPool(a.target, b.target, 0, lunyaPool.target);
    await v3Factory.setPool(a.target, b.target, 500, v3Pool.target);
    await b.mint(lunyaPool.target, 1_000_000); await b.mint(v3Pool.target, 1_000_000);
    const lunya = await deploy("AchLunyaPoolExecutionAdapter", [ex.target, lunyaFactory.target, LUNYA_CALLBACK]);
    const v3 = await deploy("AchV3PoolExecutionAdapter", [ex.target, [v3Factory.target], [1], [UNI_CALLBACK]]);
    await ex.addInitialAdapter(17, lunya.target);
    await ex.addInitialAdapter(15, v3.target);
    await ex.activate();
    await a.mint(user.address, 100000);
    await a.connect(user).approve(ex.target, ethers.MaxUint256);
    const route = abi.encode(["uint8", BRANCH], [1, [
      [7000n, [[17, b.target, payload(lunyaFactory.target, 0)]]],
      [3000n, [[15, b.target, abi.encode(["address", "int24"], [v3Factory.target, 500])]]],
    ]]);
    const gross = 20000n;
    const fee = gross * 25n / 10000n;
    await ex.connect(user).execute([a.target, b.target, user.address, 10000n, gross - fee, 9999999999n, 1n], [ZERO, 0], route);
    assert.equal(await b.balanceOf(user.address), gross - fee);
    assert.equal(await b.balanceOf(safe.address), fee);
    for (const t of [a, b]) for (const holder of [ex, lunya, v3]) assert.equal(await t.balanceOf(holder.target), 0n);
  });
});
