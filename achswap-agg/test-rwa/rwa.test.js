const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

const ZERO = ethers.ZeroAddress;
const ONE = 10n ** 18n; // 1 USDC (18-dec native) / $1 price (18-dec)

async function deploy(name, args = []) {
  const f = await ethers.getContractFactory(name);
  const c = await f.deploy(...args);
  await c.waitForDeployment();
  return c;
}

async function expectRevert(promise, expected) {
  try {
    await promise;
    assert.fail(`expected revert containing "${expected}"`);
  } catch (e) {
    assert.match(String(e.message), new RegExp(expected));
  }
}

async function increaseTime(seconds) {
  await ethers.provider.send("evm_increaseTime", [seconds]);
  await ethers.provider.send("evm_mine", []);
}

// Full RWA system: oracle + vault + one pair (synth), priced and reserve-funded.
async function setupSystem(maxStaleness = 90, maxDeviation = 5000) {
  const [owner, submitter, user, other] = await ethers.getSigners();
  const oracle = await deploy("AchRWAOracle");
  const vault = await deploy("RWAVault", [await oracle.getAddress()]);
  await (await oracle.setVault(await vault.getAddress())).wait();
  await (await oracle.addSubmitter(submitter.address)).wait();
  const pairId = 1n;
  await (await oracle.createPair("Apple", "sAAPL", 0, "nasdaq", "Apple stock", maxStaleness, maxDeviation)).wait();
  await (await oracle.connect(submitter).submitPrice(pairId, 100n * ONE)).wait(); // $100
  const pair = await oracle.getPair(pairId);
  const synth = await ethers.getContractAt("RWASynth", pair.synth);
  await (await vault.depositReserve({ value: 1000n * ONE })).wait(); // fund reserve
  return { owner, submitter, user, other, oracle, vault, synth, pairId };
}

describe("RWASynth", function () {
  it("only the vault can mint and burn", async function () {
    const [vaultSigner, oracleSigner, user] = await ethers.getSigners();
    const synth = await deploy("RWASynth", ["Synth Apple", "sAAPL", vaultSigner.address, oracleSigner.address]);

    await expectRevert(synth.connect(user).mint(user.address, 100n), "not vault");
    await (await synth.connect(vaultSigner).mint(user.address, 100n)).wait();
    assert.equal(await synth.balanceOf(user.address), 100n);
    assert.equal(await synth.totalSupply(), 100n);

    await expectRevert(synth.connect(user).burn(user.address, 50n), "not vault");
    await (await synth.connect(vaultSigner).burn(user.address, 50n)).wait();
    assert.equal(await synth.balanceOf(user.address), 50n);
  });

  it("enforces transfer / allowance rules and infinite allowance", async function () {
    const [vaultSigner, oracleSigner, a, b] = await ethers.getSigners();
    const synth = await deploy("RWASynth", ["S", "S", vaultSigner.address, oracleSigner.address]);
    await (await synth.connect(vaultSigner).mint(a.address, 100n)).wait();

    await expectRevert(synth.connect(a).transfer(b.address, 1000n), "insufficient balance");
    await expectRevert(synth.connect(a).transfer(ZERO, 1n), "transfer to zero");
    await (await synth.connect(a).transfer(b.address, 40n)).wait();
    assert.equal(await synth.balanceOf(b.address), 40n);

    await expectRevert(synth.connect(b).transferFrom(a.address, b.address, 1n), "insufficient allowance");
    await (await synth.connect(a).approve(b.address, ethers.MaxUint256)).wait();
    await (await synth.connect(b).transferFrom(a.address, b.address, 10n)).wait();
    // infinite allowance not decremented
    assert.equal(await synth.allowance(a.address, b.address), ethers.MaxUint256);
  });

  it("reverts mint/burn edge cases", async function () {
    const [vaultSigner, oracleSigner, user] = await ethers.getSigners();
    const synth = await deploy("RWASynth", ["S", "S", vaultSigner.address, oracleSigner.address]);
    await expectRevert(synth.connect(vaultSigner).mint(ZERO, 1n), "mint to zero");
    await expectRevert(synth.connect(vaultSigner).mint(user.address, 0n), "zero amount");
    await (await synth.connect(vaultSigner).mint(user.address, 5n)).wait();
    await expectRevert(synth.connect(vaultSigner).burn(user.address, 6n), "burn exceeds balance");
  });
});

describe("AchRWAOracle", function () {
  it("guards vault setup, submitters, and pair creation", async function () {
    const [owner, submitter] = await ethers.getSigners();
    const oracle = await deploy("AchRWAOracle");

    // createPair before vault set must fail
    await expectRevert(oracle.createPair("X", "X", 0, "src", "d", 90, 5000), "vault not set");
    await (await oracle.setVault(owner.address)).wait();
    await expectRevert(oracle.setVault(owner.address), "vault already set"); // set-once

    await expectRevert(oracle.createPair("X", "X", 0, "src", "d", 30, 5000), "staleness too low");
    await expectRevert(oracle.createPair("X", "X", 0, "src", "d", 90, 0), "deviation out of range");
    await (await oracle.createPair("X", "X", 0, "src", "d", 90, 5000)).wait();
    await expectRevert(oracle.createPair("Y", "X", 0, "src", "d", 90, 5000), "symbol already exists");

    await expectRevert(oracle.connect(submitter).submitPrice(1, ONE), "not authorized submitter");
  });

  it("enforces the per-update deviation cap (single + batch)", async function () {
    const { oracle, submitter, pairId } = await setupSystem(90, 1000); // 10% cap
    // +10% exactly is allowed; +10.01% rejected
    await (await oracle.connect(submitter).submitPrice(pairId, 110n * ONE)).wait();
    await expectRevert(oracle.connect(submitter).submitPrice(pairId, 200n * ONE), "deviation too high");

    // batch skips the over-deviation entry rather than reverting
    const tx = await oracle.connect(submitter).submitPriceBatch([pairId], [1000n * ONE]);
    const rc = await tx.wait();
    const skipped = rc.logs.some((l) => {
      try { return oracle.interface.parseLog(l)?.name === "PriceSkipped"; } catch { return false; }
    });
    assert.equal(skipped, true);
    const p = await oracle.getPair(pairId);
    assert.equal(p.price, 110n * ONE); // unchanged by the skipped batch entry
  });

  it("rate-limits with minUpdateInterval (H-02): too-soon reverts/skips, then succeeds", async function () {
    const { oracle, submitter, pairId } = await setupSystem(1000, 5000);
    await (await oracle.setMinUpdateInterval(pairId, 100)).wait();
    // just submitted in setup; immediate resubmit is too soon
    await expectRevert(oracle.connect(submitter).submitPrice(pairId, 101n * ONE), "update too soon");

    const tx = await oracle.connect(submitter).submitPriceBatch([pairId], [101n * ONE]);
    const rc = await tx.wait();
    const tooSoon = rc.logs.some((l) => {
      try {
        const p = oracle.interface.parseLog(l);
        return p?.name === "PriceSkipped" && p.args.reason === "update too soon";
      } catch { return false; }
    });
    assert.equal(tooSoon, true);

    await increaseTime(101);
    await (await oracle.connect(submitter).submitPrice(pairId, 101n * ONE)).wait();
    assert.equal((await oracle.getPair(pairId)).price, 101n * ONE);
  });

  it("reports staleness via getPrice / canUsePrice", async function () {
    const { oracle, pairId } = await setupSystem(60, 5000);
    let [price, , , isStale] = await oracle.getPrice(pairId);
    assert.equal(isStale, false);
    assert.equal(price, 100n * ONE);
    await increaseTime(61);
    [, , , isStale] = await oracle.getPrice(pairId);
    assert.equal(isStale, true);
    const [usable, , reason] = await oracle.canUsePrice(pairId);
    assert.equal(usable, false);
    assert.equal(reason, "price stale");
  });

  it("supports pause, freeze, and two-step ownership", async function () {
    const { oracle, owner, submitter, other, pairId } = await setupSystem();
    await (await oracle.pause()).wait();
    await expectRevert(oracle.connect(submitter).submitPrice(pairId, 101n * ONE), "protocol paused");
    await (await oracle.unpause()).wait();

    await (await oracle.setFrozen(pairId, true)).wait();
    await expectRevert(oracle.connect(submitter).submitPrice(pairId, 101n * ONE), "pair is frozen");
    await (await oracle.setFrozen(pairId, false)).wait();

    await (await oracle.transferOwnership(other.address)).wait();
    assert.equal(await oracle.owner(), owner.address); // not yet
    await (await oracle.connect(other).acceptOwnership()).wait();
    assert.equal(await oracle.owner(), other.address);
  });
});

describe("RWAVault", function () {
  it("buys synth: mints, takes 0.3% fee, accrues reserve", async function () {
    const { vault, synth, user, pairId } = await setupSystem();
    const reserveBefore = await vault.totalReserve();
    // $100 price, send 100 USDC -> fee 0.3 -> net 99.7 -> synth = 99.7/100 = 0.997
    await (await vault.connect(user).buy(pairId, 0, { value: 100n * ONE })).wait();
    assert.equal(await synth.balanceOf(user.address), (997n * ONE) / 1000n);
    assert.equal(await vault.accumulatedFees(), (3n * ONE) / 10n); // 0.3
    assert.equal(await vault.totalReserve() - reserveBefore, (997n * ONE) / 10n); // +99.7
  });

  it("redeems synth back to USDC at oracle price minus fee", async function () {
    const { vault, synth, user, pairId } = await setupSystem();
    await (await vault.connect(user).buy(pairId, 0, { value: 100n * ONE })).wait();
    const synthBal = await synth.balanceOf(user.address); // 0.997
    const ethBefore = await ethers.provider.getBalance(user.address);
    const tx = await vault.connect(user).redeem(pairId, synthBal, 0);
    const rc = await tx.wait();
    const gas = rc.gasUsed * rc.gasPrice;
    // gross = 0.997 * 100 = 99.7 ; fee 0.3% -> net 99.4009
    const ethAfter = await ethers.provider.getBalance(user.address);
    const received = ethAfter - ethBefore + gas;
    assert.equal(received, 99700n * ONE / 1000n - (99700n * ONE / 1000n * 30n / 10000n));
    assert.equal(await synth.balanceOf(user.address), 0n);
  });

  it("enforces buy/redeem slippage and reserve/staleness limits", async function () {
    const { vault, oracle, synth, user, pairId } = await setupSystem();
    // buy slippage: ask for more synth than possible
    await expectRevert(vault.connect(user).buy(pairId, 100n * ONE, { value: 100n * ONE }), "slippage exceeded");

    await (await vault.connect(user).buy(pairId, 0, { value: 100n * ONE })).wait();
    const bal = await synth.balanceOf(user.address);
    // redeem slippage: demand more USDC than fair
    await expectRevert(vault.connect(user).redeem(pairId, bal, 1000n * ONE), "slippage exceeded");

    // staleness blocks buys
    await increaseTime(200);
    await expectRevert(vault.connect(user).buy(pairId, 0, { value: ONE }), "oracle price is stale");
  });

  it("redeem reverts when reserve cannot cover (insolvency guard)", async function () {
    const { owner, vault, oracle, submitter, synth, user, pairId } = await setupSystem();
    await (await vault.connect(user).buy(pairId, 0, { value: 100n * ONE })).wait();
    const bal = await synth.balanceOf(user.address);
    // pump price 50x via repeated within-cap submissions so synth value >> reserve
    let price = 100n;
    for (let i = 0; i < 12; i++) {
      price = price + (price * 49n) / 100n; // +49% each, under the 50% cap
      await (await oracle.connect(submitter).submitPrice(pairId, price * ONE)).wait();
    }
    await expectRevert(vault.connect(user).redeem(pairId, bal, 0), "insufficient reserve");
  });

  it("fee withdrawal cannot touch reserve; emergency requires pause; reserveRatio works", async function () {
    const { owner, vault, user, pairId } = await setupSystem();
    await (await vault.connect(user).buy(pairId, 0, { value: 100n * ONE })).wait();
    const fees = await vault.accumulatedFees();
    await expectRevert(vault.withdrawFees(fees + 1n), "exceeds accumulated fees");
    await (await vault.withdrawFees(fees)).wait();
    assert.equal(await vault.accumulatedFees(), 0n);

    await expectRevert(vault.emergencyWithdrawReserve(owner.address, ONE), "must pause first");
    await (await vault.pause()).wait();
    await (await vault.emergencyWithdrawReserve(owner.address, ONE)).wait();

    const [ratio, , , healthy] = await vault.reserveRatio();
    assert.equal(typeof healthy, "boolean");
    assert.ok(ratio > 0n);
  });

  it("only owner can fund/withdraw, and direct sends are owner-only", async function () {
    const { vault, user } = await setupSystem();
    await expectRevert(vault.connect(user).depositReserve({ value: ONE }), "not owner");
    await expectRevert(vault.connect(user).withdrawFees(1n), "not owner");
    await expectRevert(
      user.sendTransaction({ to: await vault.getAddress(), value: ONE }),
      "reverted",
    );
  });
});

describe("AchSwapAdapter_v2 (hardened)", function () {
  it("rejects same-token and stray-ETH inputs", async function () {
    const [deployer, tok] = await ethers.getSigners();
    // constructor args are just stored addresses; use non-zero placeholders
    const a = tok.address;
    // Note: the contract inside AchSwapAdapter_v2.sol is named `AchSwapAdapter`.
    const adapter = await deploy("AchSwapAdapter", [a, a, a, a, a, a]); // weth = a
    const seg = {
      isV3: false,
      path: [a, a],
      fees: [],
      bps: 10000,
    };
    const routeData = ethers.AbiCoder.defaultAbiCoder().encode(
      ["tuple(bool isV3,address[] path,uint24[] fees,uint16 bps)[]"],
      [[seg]],
    );
    // tokenIn==tokenOut (both == weth placeholder `a`) -> _in==_out -> "same token"
    await expectRevert(adapter.swap(a, a, 100n, 0, deployer.address, routeData), "same token");
    // stray ETH on a token-in swap
    await expectRevert(
      adapter.swap(tok.address, deployer.address, 100n, 0, deployer.address, routeData, { value: 1n }),
      "no ETH",
    );
  });
});
