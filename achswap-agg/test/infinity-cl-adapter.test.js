const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");
const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const KEY = "tuple(address currency0,address currency1,address hooks,address poolManager,uint24 fee,bytes32 parameters)";
const word = (v, n) => BigInt(v).toString(16).padStart(n * 2, "0");
const payload = (key, limit = 0n) => abi.encode([KEY, "uint160"], [key, limit]);
function route(amount, out, data, adapterId = 8) {
  return "0x0201" + word(amount, 16) + "01" + word(adapterId, 2) + out.slice(2) + word((data.length - 2) / 2, 2) + data.slice(2);
}
async function deploy(name, args = []) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment(); return c;
}
async function rejects(action, reason) {
  await assert.rejects(action, error => {
    let text = String(error.message);
    const data = typeof error.data === "string" ? error.data : error.data?.data;
    if (data?.startsWith("0x08c379a0")) text += " " + abi.decode(["string"], "0x" + data.slice(10))[0];
    assert.match(text, new RegExp(reason)); return true;
  });
}
async function setup() {
  const [owner, user, safe, stranger] = await ethers.getSigners();
  const tokens = await Promise.all([deploy("MockERC20", ["A", "A", 6]), deploy("MockERC20", ["B", "B", 18])]);
  tokens.sort((a, b) => BigInt(a.target) < BigInt(b.target) ? -1 : 1);
  const [a, b] = tokens;
  const ex = await deploy("AchRouteExecutorV2", [safe.address, 25, a.target, 10n ** 12n]);
  const vault = await deploy("InfinityVaultMock");
  const manager = await deploy("InfinityCLManagerMock", [vault.target]);
  await vault.setManager(manager.target);
  const adapter = await deploy("AchInfinityCLAdapterV2", [ex.target, manager.target, vault.target]);
  await ex.addInitialAdapter(8, adapter.target); await ex.activate();
  for (const token of tokens) {
    await token.mint(user.address, 1_000_000); await token.mint(vault.target, 10_000_000);
    await token.connect(user).approve(ex.target, ethers.MaxUint256);
  }
  const key = [a.target, b.target, ZERO, manager.target, 90, "0x" + word(1n << 16n, 32)];
  const run = (input = a, output = b, amount = 1000n, data = payload(key), min = 1n, partner = [ZERO, 0]) =>
    ex.connect(user).execute([input.target, output.target, user.address, amount, min, 9999999999n, 1], partner, route(amount, output.target, data));
  return { owner, user, safe, stranger, a, b, ex, vault, manager, adapter, key, run };
}
describe("AchInfinityCLAdapterV2", function () {
  it("settles real vault transfer deltas in both directions and pays the executor's protocol/partner fees", async () => {
    const s = await setup();
    await s.run(s.a, s.b, 1000n, payload(s.key), 1975n, [s.stranger.address, 100]);
    assert.equal(await s.a.balanceOf(s.user.address), 999000n);
    assert.equal(await s.b.balanceOf(s.user.address), 1001975n);
    assert.equal(await s.b.balanceOf(s.safe.address), 5n);
    assert.equal(await s.b.balanceOf(s.stranger.address), 20n);
    await s.run(s.b, s.a, 500n, payload(s.key));
    assert.equal(await s.a.balanceOf(s.user.address), 999998n);
    assert.equal(await s.manager.swapCount(), 2n);
    assert.equal(await s.manager.lastPoolId(), ethers.keccak256(abi.encode([KEY], [s.key])));
    for (const token of [s.a, s.b]) {
      assert.equal(await token.balanceOf(s.adapter.target), 0n);
      assert.equal(await token.balanceOf(s.ex.target), 0n);
      assert.equal(await s.vault.currencyDelta(s.adapter.target, token.target), 0n);
    }
    assert.equal(await s.vault.unsettled(), 0n);
  });
  it("handles exact-input sizes and applies caller price limits without leaving approvals", async () => {
    const s = await setup();
    let expected = 1_000_000n;
    for (const amount of [1n, 2n, 19n, 1000n, 99999n]) {
      await s.run(s.a, s.b, amount, payload(s.key, 5000000000n));
      expected += amount * 2n - amount * 2n * 25n / 10000n;
      assert.equal(await s.b.balanceOf(s.user.address), expected);
      assert.equal(await s.manager.lastLimit(), 5000000000n);
    }
    assert.equal(await s.a.allowance(s.adapter.target, s.vault.target), 0n);
  });
  it("rejects another caller and unsolicited callbacks", async () => {
    const s = await setup();
    await rejects(s.adapter.connect(s.stranger).swap(s.a.target, s.b.target, 1, payload(s.key)), "not executor");
    await rejects(s.adapter.lockAcquired("0x"), "not vault");
    await network.provider.send("hardhat_setBalance", [s.vault.target, "0x100000000000000000"]);
    await network.provider.send("hardhat_impersonateAccount", [s.vault.target]);
    try { await rejects(s.adapter.connect(await ethers.getSigner(s.vault.target)).lockAcquired("0x"), "callback context"); }
    finally { await network.provider.send("hardhat_stopImpersonatingAccount", [s.vault.target]); }
  });
  it("rejects manager/key substitution, hooks, dynamic fees, unsupported currencies and parameters before payment", async () => {
    const s = await setup();
    const cases = [
      [[ZERO, ...s.key.slice(1)], "currencies"],
      [[s.b.target, s.a.target, ...s.key.slice(2)], "currencies"],
      [[...s.key.slice(0, 3), s.vault.target, ...s.key.slice(4)], "manager"],
      [[...s.key.slice(0, 2), s.stranger.address, ...s.key.slice(3)], "hook or fee"],
      [[...s.key.slice(0, 4), 0x800000, s.key[5]], "hook or fee"],
      [[...s.key.slice(0, 4), 1000000, s.key[5]], "hook or fee"],
      [[...s.key.slice(0, 5), ethers.ZeroHash], "parameters"],
      [[...s.key.slice(0, 5), "0x" + word(65537n, 32)], "parameters"],
      [[...s.key.slice(0, 5), "0x" + word(32768n << 16n, 32)], "parameters"],
      [[...s.key.slice(0, 5), "0x" + word((1n << 40n) | (1n << 16n), 32)], "parameters"],
    ];
    for (const [key, reason] of cases) await rejects(s.run(s.a, s.b, 1000n, payload(key)), reason);
    await rejects(s.run(s.a, s.a, 1000n, payload(s.key)), "InvalidRoute|tokens");
    await rejects(s.run(s.a, s.b, 1000n, payload(s.key) + "00"), "payload");
    await rejects(s.run(s.a, s.b, 1000n, "0x"), "payload");
    await rejects(s.run(s.a, s.b, 1000n, payload(s.key, 4295128739n)), "price limit");
    assert.equal(await s.a.balanceOf(s.user.address), 1000000n);
    assert.equal(await s.manager.swapCount(), 0n);
  });
  it("rolls back partial fills, wrong signs, zero output, overpayment and vault delta mismatches", async () => {
    const s = await setup();
    for (const [mode, reason] of [[1, "partial fill"], [2, "partial fill"], [3, "vault delta"], [4, "partial fill"], [5, "partial fill"]]) {
      await s.manager.setMode(mode); await rejects(s.run(), reason);
      assert.equal(await s.a.balanceOf(s.user.address), 1000000n);
      assert.equal(await s.b.balanceOf(s.user.address), 1000000n);
    }
    await s.manager.setMode(0); await s.run();
  });
  it("rolls back tampered, absent and replayed callbacks and settlement failures", async () => {
    const s = await setup();
    for (const [mode, reason] of [[1, "callback context"], [2, "missing callback"], [3, "callback context"], [5, "settlement"], [6, "unsettled"], [7, "Slippage|InvalidRoute|UnsupportedToken"]]) {
      await s.vault.setMode(mode); await rejects(s.run(), reason);
      assert.equal(await s.a.balanceOf(s.user.address), 1000000n);
    }
    await s.vault.setMode(0); await s.run();
  });
  it("enforces the recipient's net minimum atomically", async () => {
    const s = await setup();
    await rejects(s.run(s.a, s.b, 1000n, payload(s.key), 1996n), "Slippage");
    assert.equal(await s.a.balanceOf(s.user.address), 1000000n);
    assert.equal(await s.manager.swapCount(), 0n);
  });
  it("validates its immutable manager/vault/executor configuration", async () => {
    const s = await setup();
    await rejects(deploy("AchInfinityCLAdapterV2", [ZERO, s.manager.target, s.vault.target]), "zero executor");
    await rejects(deploy("AchInfinityCLAdapterV2", [s.ex.target, s.owner.address, s.vault.target]), "contracts");
    await rejects(deploy("AchInfinityCLAdapterV2", [s.ex.target, s.manager.target, s.owner.address]), "contracts");
    const other = await deploy("InfinityVaultMock");
    await rejects(deploy("AchInfinityCLAdapterV2", [s.ex.target, s.manager.target, other.target]), "manager vault");
  });
  it("clears transient context between two Infinity steps in one transaction", async () => {
    const s = await setup();
    const c = await deploy("MockERC20", ["C", "C", 18]);
    await c.mint(s.vault.target, 1000000n);
    const pair = [s.b.target, c.target].sort((a, b) => BigInt(a) < BigInt(b) ? -1 : 1);
    const second = payload([...pair, ZERO, s.manager.target, 90, s.key[5]]);
    const step = (out, body) => word(8, 2) + out.slice(2) + word((body.length - 2) / 2, 2) + body.slice(2);
    const packed = "0x0201" + word(1000, 16) + "02" + step(s.b.target, payload(s.key)) + step(c.target, second);
    await s.ex.connect(s.user).execute([s.a.target, c.target, s.user.address, 1000, 3990, 9999999999n, 1], [ZERO, 0], packed);
    assert.equal(await c.balanceOf(s.user.address), 3990n);
    assert.equal(await s.manager.swapCount(), 2n);
    assert.equal(await s.vault.unsettled(), 0n);
  });
  it("rejects a transfer tax into the vault without losing the user's input", async () => {
    const s = await setup();
    const taxed = await deploy("InfinityVaultTaxToken");
    await taxed.mint(s.user.address, 10000);
    await taxed.setTaxedRecipient(s.vault.target);
    await taxed.connect(s.user).approve(s.ex.target, 10000);
    const pair = [taxed.target, s.b.target].sort((a, b) => BigInt(a) < BigInt(b) ? -1 : 1);
    const body = payload([...pair, ZERO, s.manager.target, 90, s.key[5]]);
    await rejects(s.run(taxed, s.b, 1000n, body), "settlement");
    assert.equal(await taxed.balanceOf(s.user.address), 10000n);
    assert.equal(await taxed.balanceOf(s.vault.target), 0n);
    assert.equal(await s.vault.unsettled(), 0n);
  });
});
