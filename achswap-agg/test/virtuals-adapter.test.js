const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const BRANCH = "tuple(uint256 amountIn,tuple(uint16 adapterId,address tokenOut,bytes data)[] steps)[]";
const E18 = 10n ** 18n;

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
const payload = (bonding) => abi.encode(["address"], [bonding]);

describe("AchVirtualsBondingAdapter", function () {
  async function setup(executorAddress) {
    const [executor, stranger, vault] = await ethers.getSigners();
    const asset = await deploy("MockERC20", ["Virtual Protocol", "VIRTUAL", 18]);
    const token = await deploy("MockERC20", ["Launch", "LAUNCH", 18]);
    const other = await deploy("MockERC20", ["Other", "OTHER", 18]);
    const factory = await deploy("MockVirtualsFactory");
    const router = await deploy("MockVirtualsRouter", [asset.target, vault.address]);
    const bonding = await deploy("MockVirtualsBonding", [router.target]);
    const pair = await deploy("MockVirtualsPair");
    await factory.setPair(token.target, asset.target, pair.target);
    // A curve with a large virtual asset reserve and a small real one, like Virtuals' launches.
    await router.setCurve(token.target, 1_000_000_000n * E18, 6_000n * E18);
    await token.mint(router.target, 1_000_000_000n * E18);
    await asset.mint(router.target, 200n * E18);
    await bonding.setTrading(token.target, true);
    const adapter = await deploy("AchVirtualsBondingAdapter",
      [executorAddress ?? executor.address, bonding.target, router.target, factory.target, asset.target]);
    return { executor, stranger, vault, asset, token, other, factory, router, bonding, pair, adapter };
  }

  it("buys and sells exactly the input through Bonding, approving only the router, for the input, reset afterwards", async function () {
    const s = await setup();
    await s.asset.mint(s.adapter.target, 100n * E18);
    const expectedBuy = await s.router.quoteBuy(s.token.target, 10n * E18);
    await s.adapter.execute(s.asset.target, s.token.target, 10n * E18, payload(s.bonding.target), s.executor.address);
    assert.equal(await s.token.balanceOf(s.executor.address), expectedBuy);
    assert.equal(await s.asset.balanceOf(s.vault.address), 10n * E18 / 100n, "the 1% buy tax came out of the input");
    assert.equal(await s.asset.allowance(s.adapter.target, s.router.target), 0n);
    assert.equal(await s.asset.allowance(s.adapter.target, s.bonding.target), 0n, "Bonding itself is never approved");

    // Sell back what was bought, from the adapter's own funding.
    await s.token.mint(s.adapter.target, expectedBuy);
    const expectedSell = await s.router.quoteSell(s.token.target, expectedBuy);
    await s.adapter.execute(s.token.target, s.asset.target, expectedBuy, payload(s.bonding.target), s.executor.address);
    assert.equal(await s.asset.balanceOf(s.executor.address), expectedSell);
    assert.equal(await s.token.allowance(s.adapter.target, s.router.target), 0n);
    assert.equal(await s.asset.balanceOf(s.adapter.target), 90n * E18, "nothing left behind but the unspent funding");
    assert.equal(await s.token.balanceOf(s.adapter.target), 0n);
    assert.equal(await s.adapter.pairFor(s.token.target, s.asset.target), s.pair.target);
    assert.equal(await s.adapter.pairFor(s.asset.target, s.token.target), s.pair.target);
    assert.equal(await s.adapter.bonding(), s.bonding.target);
    assert.equal(await s.adapter.fRouter(), s.router.target);
  });

  it("rejects callers, recipients, payloads, tokens without a curve, value and missing funding", async function () {
    const s = await setup();
    await s.asset.mint(s.adapter.target, 100n * E18);
    const ok = payload(s.bonding.target);
    await rejected(s.adapter.connect(s.stranger).execute(s.asset.target, s.token.target, 1n, ok, s.executor.address), "not executor");
    await rejected(s.adapter.execute(s.asset.target, s.token.target, 1n, ok, s.stranger.address), "recipient");
    await rejected(s.adapter.execute(s.asset.target, s.token.target, 1n, payload(s.router.target), s.executor.address), "payload");
    await rejected(s.adapter.execute(s.asset.target, s.token.target, 1n, abi.encode(["address", "uint8"], [s.bonding.target, 0]), s.executor.address), "payload");
    await rejected(s.adapter.execute(s.asset.target, s.other.target, 1n, ok, s.executor.address), "pair");
    await rejected(s.adapter.execute(s.token.target, s.other.target, 1n, ok, s.executor.address), "pair");
    await rejected(s.adapter.execute(s.asset.target, s.asset.target, 1n, ok, s.executor.address), "invalid swap");
    await rejected(s.adapter.execute(s.asset.target, s.token.target, 1n, ok, s.executor.address, { value: 1 }), "ERC20 only");
    await rejected(s.adapter.execute(s.asset.target, s.token.target, 101n * E18, ok, s.executor.address), "funding");
  });

  it("refuses a token Bonding does not trade, and a router that pulls less than the input or pays nothing", async function () {
    const s = await setup();
    await s.asset.mint(s.adapter.target, 100n * E18);
    const ok = payload(s.bonding.target);
    await s.bonding.setTrading(s.token.target, false);
    await rejected(s.adapter.execute(s.asset.target, s.token.target, E18, ok, s.executor.address), "InvalidTokenStatus");
    await s.bonding.setTrading(s.token.target, true);
    await s.router.setMode(1);
    await rejected(s.adapter.execute(s.asset.target, s.token.target, E18, ok, s.executor.address), "partial input");
    await s.router.setMode(2);
    await rejected(s.adapter.execute(s.asset.target, s.token.target, E18, ok, s.executor.address), "zero output");
    await s.router.setMode(3);
    await rejected(s.adapter.execute(s.asset.target, s.token.target, E18, ok, s.executor.address), "SlippageTooHigh");
    assert.equal(await s.asset.balanceOf(s.adapter.target), 100n * E18, "every refusal is atomic");
  });

  it("settles through AchRouteExecutor: VIRTUAL into a launch token, one protocol fee, nothing held", async function () {
    const [, user, safe] = await ethers.getSigners();
    const ex = await deploy("AchRouteExecutor", [safe.address, 25, ZERO, 1]);
    const s = await setup(ex.target);
    await ex.addInitialAdapter(1, s.adapter.target);
    await ex.activate();
    await s.asset.mint(user.address, 50n * E18);
    await s.asset.connect(user).approve(ex.target, ethers.MaxUint256);
    const amountIn = 20n * E18;
    const route = abi.encode(["uint8", BRANCH], [1, [[amountIn, [[1, s.token.target, payload(s.bonding.target)]]]]]);
    const gross = await s.router.quoteBuy(s.token.target, amountIn);
    const fee = gross * 25n / 10000n;
    const request = [s.asset.target, s.token.target, user.address, amountIn, gross - fee, 9999999999n, 1n];
    await rejected(ex.connect(user).execute([...request.slice(0, 4), gross - fee + 1n, ...request.slice(5)], [ZERO, 0], route), "Slippage|0x7dd37f70");
    await ex.connect(user).execute(request, [ZERO, 0], route);
    assert.equal(await s.token.balanceOf(user.address), gross - fee);
    assert.equal(await s.token.balanceOf(safe.address), fee);
    for (const t of [s.asset, s.token]) {
      assert.equal(await t.balanceOf(ex.target), 0n);
      assert.equal(await t.balanceOf(s.adapter.target), 0n);
    }
    assert.equal(await s.asset.balanceOf(user.address), 30n * E18);
  });
});
