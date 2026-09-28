const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

const ZERO = ethers.ZeroAddress;
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const USDC_SCALE = 1000000000000n;

const SPONSORED_TYPES = {
  SponsoredCall: [
    { name: "user", type: "address" },
    { name: "tokenIn", type: "address" },
    { name: "amountIn", type: "uint256" },
    { name: "target", type: "address" },
    { name: "spender", type: "address" },
    { name: "tokenOut", type: "address" },
    { name: "minAmountOut", type: "uint256" },
    { name: "recipient", type: "address" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
    { name: "value", type: "uint256" },
    { name: "callDataHash", type: "bytes32" },
    { name: "permitNonce", type: "uint256" },
    { name: "permitDeadline", type: "uint256" },
  ],
};

async function deploy(name, args = []) {
  const f = await ethers.getContractFactory(name);
  const c = await f.deploy(...args);
  await c.waitForDeployment();
  return c;
}

async function latestDeadline(offset = 3600) {
  const b = await ethers.provider.getBlock("latest");
  return BigInt(b.timestamp + offset);
}

async function domainFor(executor) {
  const net = await ethers.provider.getNetwork();
  return {
    name: "AchSponsoredExecutor",
    version: "1",
    chainId: net.chainId,
    verifyingContract: executor.target,
  };
}

async function signCall(executor, signer, request, permitNonce, permitDeadline, domainOverride) {
  const domain = domainOverride || (await domainFor(executor));
  return signer.signTypedData(domain, SPONSORED_TYPES, {
    user: request.user,
    tokenIn: request.tokenIn,
    amountIn: request.amountIn,
    target: request.target,
    spender: request.spender,
    tokenOut: request.tokenOut,
    minAmountOut: request.minAmountOut,
    recipient: request.recipient,
    nonce: request.nonce,
    deadline: request.deadline,
    value: request.value,
    callDataHash: ethers.keccak256(request.callData),
    permitNonce,
    permitDeadline,
  });
}

async function expectRevert(promise, expected) {
  let reverted = false;
  try {
    await promise;
  } catch (e) {
    reverted = true;
    assert.match(String(e.message), new RegExp(expected), `wrong revert: ${e.message}`);
  }
  if (!reverted) assert.fail(`Expected revert ${expected}, but succeeded`);
}

// Deterministic PRNG for reproducible fuzz.
function mulberry32(seed) {
  let a = seed >>> 0;
  return function () {
    a |= 0;
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("AchSponsoredExecutor — generic gasless sponsorship", function () {
  let owner, user, relayer, attacker, recipient;
  let permit2, executor;
  let tokenIn, tokenOut, wusdcLike, usdc6;
  let honest;

  // Fresh nonce per test to avoid cross-test replay.
  let nonceCounter = 1n;
  function nextNonce() {
    nonceCounter += 1n;
    return nonceCounter * 1000000n + BigInt(Math.floor(Math.random() * 1000));
  }

  beforeEach(async function () {
    [owner, user, relayer, attacker, recipient] = await ethers.getSigners();
    nonceCounter = BigInt(Date.now() % 100000);
    permit2 = await deploy("MockPermit2");
    executor = await deploy("AchSponsoredExecutor", [permit2.target]);

    tokenIn = await deploy("MockERC20", ["Input", "INP", 18]);
    tokenOut = await deploy("MockERC20", ["Output", "OUT", 18]);
    wusdcLike = await deploy("MockWUSDC");
    usdc6 = await deploy("MockERC20", ["USDC6", "USDC6", 6]);
    honest = await deploy("MockHonestTarget");
    // Fund honest router with output liquidity.
    await tokenOut.mint(honest.target, ethers.parseUnits("1000000", 18));
    await wusdcLike.mint(honest.target, ethers.parseUnits("1000", 18));

    // Owner curates whitelists; relayer never touches these (tested below).
    await (await executor.addGaslessToken(tokenIn.target)).wait();
    await (await executor.addGaslessToken(usdc6.target)).wait();
    await (await executor.addTarget(honest.target)).wait();
    await (await executor.addApprovalTarget(honest.target)).wait();
    await (await executor.addRelayer(relayer.address)).wait();

    // User funds + Permit2 allowance for ERC20 pulls.
    await tokenIn.mint(user.address, ethers.parseUnits("10000", 18));
    await tokenIn.connect(user).approve(permit2.target, ethers.MaxUint256);
    await usdc6.mint(user.address, 100000000000n); // 100k USDC6
    await usdc6.connect(user).approve(permit2.target, ethers.MaxUint256);
    // Fund mock Permit2 with native so USDC_NATIVE pulls can deliver.
    await owner.sendTransaction({ to: permit2.target, value: ethers.parseEther("50") });
  });

  function baseRequest(over = {}) {
    return {
      user: user.address,
      tokenIn: tokenIn.target,
      amountIn: ethers.parseUnits("100", 18),
      target: honest.target,
      spender: honest.target,
      tokenOut: tokenOut.target,
      minAmountOut: 1n,
      recipient: recipient.address,
      nonce: nextNonce(),
      deadline: 9999999999n,
      value: 0n,
      callData: "0x",
      ...over,
    };
  }

  function honestCalldata(amountIn, minOut = 1n) {
    return honest.interface.encodeFunctionData("swap", [
      tokenIn.target,
      tokenOut.target,
      amountIn,
      recipient.address,
      minOut,
    ]);
  }

  async function invariantClean(tag) {
    // Executor must never retain input/output dust or leftover approvals.
    assert.equal(await tokenIn.balanceOf(executor.target), 0n, `${tag}: tokenIn dust`);
    assert.equal(await tokenOut.balanceOf(executor.target), 0n, `${tag}: tokenOut dust`);
    assert.equal(await tokenIn.allowance(executor.target, honest.target), 0n, `${tag}: leftover approval`);
    assert.equal(await ethers.provider.getBalance(executor.target), 0n, `${tag}: native dust`);
  }

  it("happy path: supported token + supported target succeeds", async function () {
    const amountIn = ethers.parseUnits("100", 18);
    const minOut = amountIn; // 2x rate => 200 out
    const req = baseRequest({ amountIn, minAmountOut: minOut, callData: honestCalldata(amountIn, minOut) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 1n, dl);
    const before = await tokenOut.balanceOf(recipient.address);
    const out = await executor.connect(relayer).execute.staticCall(req, { nonce: 1n, deadline: dl, signature: "0x" }, sig);
    await (await executor.connect(relayer).execute(req, { nonce: 1n, deadline: dl, signature: "0x" }, sig)).wait();
    const after = await tokenOut.balanceOf(recipient.address);
    assert.equal(after - before, amountIn * 2n);
    assert.equal(out, after - before);
    await invariantClean("happy");
  });

  it("unsupported token fails", async function () {
    const evil = await deploy("MockERC20", ["Evil", "EVL", 18]);
    await evil.mint(user.address, 1000n);
    await evil.connect(user).approve(permit2.target, ethers.MaxUint256);
    const req = baseRequest({ tokenIn: evil.target, callData: "0x1234" });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 1n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 1n, deadline: dl, signature: "0x" }, sig),
      "TokenNotAllowed"
    );
  });

  it("unsupported target fails", async function () {
    const rogue = await deploy("MockHonestTarget");
    const req = baseRequest({ target: rogue.target, callData: honestCalldata(100n) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 1n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 1n, deadline: dl, signature: "0x" }, sig),
      "TargetNotAllowed"
    );
  });

  it("unsupported approval target fails", async function () {
    const rogueSpender = await deploy("MockHonestTarget");
    const req = baseRequest({ spender: rogueSpender.target, callData: honestCalldata(100n) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 1n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 1n, deadline: dl, signature: "0x" }, sig),
      "SpenderNotAllowed"
    );
  });

  it("unauthorized relayer fails when enforcement is on; succeeds when off", async function () {
    const amountIn = ethers.parseUnits("10", 18);
    const req = baseRequest({ amountIn, callData: honestCalldata(amountIn) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 1n, dl);
    await expectRevert(
      executor.connect(attacker).execute(req, { nonce: 1n, deadline: dl, signature: "0x" }, sig),
      "RelayerNotAllowed"
    );
    await (await executor.setRelayerEnforcement(false)).wait();
    await (await executor.connect(attacker).execute(req, { nonce: 1n, deadline: dl, signature: "0x" }, sig)).wait();
    // Re-enable for other tests (fresh fixture anyway).
    await invariantClean("relayer-toggle");
  });

  it("relayer cannot modify whitelists", async function () {
    await expectRevert(executor.connect(relayer).addGaslessToken(attacker.address), "OwnableUnauthorizedAccount");
    await expectRevert(executor.connect(relayer).addTarget(attacker.address), "OwnableUnauthorizedAccount");
    await expectRevert(executor.connect(relayer).addApprovalTarget(attacker.address), "OwnableUnauthorizedAccount");
    await expectRevert(executor.connect(relayer).addRelayer(attacker.address), "OwnableUnauthorizedAccount");
    await expectRevert(executor.connect(relayer).pause(), "OwnableUnauthorizedAccount");
  });

  it("tampering with any signed field fails (amount/recipient/target/calldata/spender)", async function () {
    const amountIn = ethers.parseUnits("50", 18);
    const signed = baseRequest({ amountIn, callData: honestCalldata(amountIn) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, signed, 11n, dl);
    const permit = { nonce: 11n, deadline: dl, signature: "0x" };

    // amount
    await expectRevert(
      executor.connect(relayer).execute({ ...signed, amountIn: amountIn * 2n }, permit, sig),
      "BadSignature"
    );
    // recipient
    await expectRevert(
      executor.connect(relayer).execute({ ...signed, recipient: attacker.address }, permit, sig),
      "BadSignature"
    );
    // spender -> unlisted gives SpenderNotAllowed; listed-but-different gives BadSignature
    const other = await deploy("MockHonestTarget");
    await (await executor.addTarget(other.target)).wait();
    await (await executor.addApprovalTarget(other.target)).wait();
    await expectRevert(
      executor.connect(relayer).execute({ ...signed, spender: other.target }, permit, sig),
      "BadSignature"
    );
    // target switch
    await expectRevert(
      executor.connect(relayer).execute({ ...signed, target: other.target }, permit, sig),
      "BadSignature"
    );
    // calldata switch (1 wei min change)
    const evilCalldata = honest.interface.encodeFunctionData("swap", [
      tokenIn.target, tokenOut.target, amountIn, attacker.address, 1n,
    ]);
    await expectRevert(
      executor.connect(relayer).execute({ ...signed, callData: evilCalldata }, permit, sig),
      "BadSignature"
    );
    // tokenOut switch
    await expectRevert(
      executor.connect(relayer).execute({ ...signed, tokenOut: wusdcLike.target }, permit, sig),
      "BadSignature"
    );
    // value switch
    await expectRevert(
      executor.connect(relayer).execute({ ...signed, value: 1n }, permit, sig),
      "BadValue|BadSignature"
    );
    // original still works
    await (await executor.connect(relayer).execute(signed, permit, sig)).wait();
    await invariantClean("tamper");
  });

  it("replay fails (same nonce twice)", async function () {
    const amountIn = ethers.parseUnits("5", 18);
    const req = baseRequest({ amountIn, callData: honestCalldata(amountIn) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 21n, dl);
    const permit = { nonce: 21n, deadline: dl, signature: "0x" };
    await (await executor.connect(relayer).execute(req, permit, sig)).wait();
    await expectRevert(executor.connect(relayer).execute(req, permit, sig), "NonceUsed");
  });

  it("expired authorization fails", async function () {
    const amountIn = ethers.parseUnits("5", 18);
    const past = (await latestDeadline(-7200));
    const req = baseRequest({ amountIn, deadline: past, callData: honestCalldata(amountIn) });
    const sig = await signCall(executor, user, req, 31n, past);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 31n, deadline: past, signature: "0x" }, sig),
      "DeadlineExpired"
    );
  });

  it("wrong chain and wrong verifying contract fail", async function () {
    const amountIn = ethers.parseUnits("5", 18);
    const req = baseRequest({ amountIn, callData: honestCalldata(amountIn) });
    const dl = await latestDeadline();
    const net = await ethers.provider.getNetwork();
    const wrongChain = { name: "AchSponsoredExecutor", version: "1", chainId: net.chainId + 1n, verifyingContract: executor.target };
    const sigChain = await signCall(executor, user, req, 41n, dl, wrongChain);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 41n, deadline: dl, signature: "0x" }, sigChain),
      "BadSignature"
    );
    const wrongContract = { name: "AchSponsoredExecutor", version: "1", chainId: net.chainId, verifyingContract: attacker.address };
    const sigContract = await signCall(executor, user, req, 42n, dl, wrongContract);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 42n, deadline: dl, signature: "0x" }, sigContract),
      "BadSignature"
    );
  });

  it("malicious router cannot drain additional tokens", async function () {
    const mal = await deploy("MockMaliciousTarget", [attacker.address]);
    await (await executor.addTarget(mal.target)).wait();
    await (await executor.addApprovalTarget(mal.target)).wait();
    await (await mal.setExecutor(executor.target)).wait();
    await tokenOut.mint(mal.target, ethers.parseUnits("1000", 18));
    const amountIn = ethers.parseUnits("20", 18);
    const userBefore = await tokenIn.balanceOf(user.address);

    // DrainExtra (mode 1): tries to pull 10x approval.
    await (await mal.setMode(1)).wait();
    const drainCall = mal.interface.encodeFunctionData("swap", [tokenIn.target, tokenOut.target, amountIn, recipient.address, 1n]);
    const req = baseRequest({ amountIn, target: mal.target, spender: mal.target, callData: drainCall });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 51n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 51n, deadline: dl, signature: "0x" }, sig),
      "allow|allowance|ExternalCallFailed"
    );
    assert.equal(await tokenIn.balanceOf(user.address), userBefore, "user input untouched after revert");
    await invariantClean("drain");

    // SendToAttacker (mode 4): pays attacker instead of recipient -> min check must revert.
    await (await mal.setMode(4)).wait();
    const evilPay = mal.interface.encodeFunctionData("swap", [tokenIn.target, tokenOut.target, amountIn, attacker.address, 1n]);
    // User would never sign attacker-directed calldata; simulate relayer swapping
    // calldata without re-signing (must fail sig) AND user signing honest min for
    // recipient while router misdirects (must fail min).
    const req2 = baseRequest({
      amountIn, target: mal.target, spender: mal.target,
      minAmountOut: amountIn, callData: evilPay,
    });
    const sig2 = await signCall(executor, user, req2, 52n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req2, { nonce: 52n, deadline: dl, signature: "0x" }, sig2),
      "MinimumOutputNotMet"
    );
    assert.equal(await tokenIn.balanceOf(user.address), userBefore, "no drain on misdirect");
  });

  it("malicious token cannot exploit reentrancy; admin callbacks blocked", async function () {
    const evil = await deploy("MockReentrantERC20");
    await (await executor.addGaslessToken(evil.target)).wait();
    await evil.mint(user.address, ethers.parseUnits("1000", 18));
    await evil.connect(user).approve(permit2.target, ethers.MaxUint256);
    const amountIn = ethers.parseUnits("10", 18);
    // Arm reentry: during transferFrom, token tries to re-enter execute() with garbage.
    const fakeReq = baseRequest({ tokenIn: evil.target, amountIn, callData: honestCalldata(amountIn) });
    const reenter = executor.interface.encodeFunctionData("execute", [
      fakeReq, { nonce: 999n, deadline: 9999999999n, signature: "0x" }, "0x",
    ]);
    await (await evil.arm(executor.target, reenter)).wait();
    const mal = await deploy("MockMaliciousTarget", [attacker.address]);
    // Use honest target for the outer call so only the TOKEN is malicious.
    const req = {
      user: user.address, tokenIn: evil.target, amountIn,
      target: honest.target, spender: honest.target,
      tokenOut: tokenOut.target, minAmountOut: 1n,
      recipient: recipient.address, nonce: nextNonce(), deadline: 9999999999n,
      value: 0n,
      callData: honest.interface.encodeFunctionData("swap", [evil.target, tokenOut.target, amountIn, recipient.address, 1n]),
    };
    // Honest router needs evil input: fund it via user approval path is enough since
    // transferFrom pulls from executor after Permit2. But honest router holds no evil
    // output logic issue: it pulls evil from executor (reenter attempt happens here,
    // must fail closed) then pays tokenOut 2x.
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 61n, dl);
    await (await executor.connect(relayer).execute(req, { nonce: 61n, deadline: dl, signature: "0x" }, sig)).wait();
    await (await evil.disarm()).wait();
    // Callback-into-executor admin attempt must fail closed too.
    await (await executor.addTarget(mal.target)).wait();
    await (await executor.addApprovalTarget(mal.target)).wait();
    await (await mal.setExecutor(executor.target)).wait();
    await (await mal.setMode(2)).wait();
    await tokenOut.mint(mal.target, ethers.parseUnits("100", 18));
    const amount2 = ethers.parseUnits("5", 18);
    const cbCall = mal.interface.encodeFunctionData("swap", [tokenIn.target, tokenOut.target, amount2, recipient.address, 1n]);
    const req2 = baseRequest({ amountIn: amount2, target: mal.target, spender: mal.target, callData: cbCall });
    const sig2 = await signCall(executor, user, req2, 62n, dl);
    await (await executor.connect(relayer).execute(req2, { nonce: 62n, deadline: dl, signature: "0x" }, sig2)).wait();
  });

  it("failed router call does not strand funds", async function () {
    const failing = await deploy("MockFailingTarget");
    await (await executor.addTarget(failing.target)).wait();
    const amountIn = ethers.parseUnits("7", 18);
    const userBefore = await tokenIn.balanceOf(user.address);
    const req = baseRequest({
      amountIn, target: failing.target, spender: ZERO,
      callData: failing.interface.encodeFunctionData("swap"),
    });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 71n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 71n, deadline: dl, signature: "0x" }, sig),
      "ExternalCallFailed"
    );
    assert.equal(await tokenIn.balanceOf(user.address), userBefore);
    await invariantClean("failing");
  });

  it("garbage return data cannot fake success: min enforced on balances", async function () {
    const garbage = await deploy("MockGarbageReturnTarget");
    await (await executor.addTarget(garbage.target)).wait();
    await (await executor.addApprovalTarget(garbage.target)).wait();
    const amountIn = ethers.parseUnits("7", 18);
    const call = garbage.interface.encodeFunctionData("swap", [tokenIn.target, amountIn]);
    const req = baseRequest({ amountIn, target: garbage.target, spender: garbage.target, minAmountOut: 1n, callData: call });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 72n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req, { nonce: 72n, deadline: dl, signature: "0x" }, sig),
      "MinimumOutputNotMet"
    );
  });

  it("temporary allowances are cleaned to zero", async function () {
    const amountIn = ethers.parseUnits("12", 18);
    const req = baseRequest({ amountIn, callData: honestCalldata(amountIn) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 81n, dl);
    await (await executor.connect(relayer).execute(req, { nonce: 81n, deadline: dl, signature: "0x" }, sig)).wait();
    assert.equal(await tokenIn.allowance(executor.target, honest.target), 0n);
  });

  it("separate approval target (spender != target) works when both whitelisted", async function () {
    const helper = await deploy("MockPullHelper");
    const sep = await deploy("MockSeparateSpenderTarget", [helper.target]);
    await (await executor.addTarget(sep.target)).wait();
    await (await executor.addApprovalTarget(helper.target)).wait();
    await tokenOut.mint(sep.target, ethers.parseUnits("1000", 18));
    const amountIn = ethers.parseUnits("25", 18);
    const call = sep.interface.encodeFunctionData("swap", [tokenIn.target, tokenOut.target, amountIn, recipient.address, 1n]);
    const req = baseRequest({ amountIn, target: sep.target, spender: helper.target, callData: call });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 82n, dl);
    await (await executor.connect(relayer).execute(req, { nonce: 82n, deadline: dl, signature: "0x" }, sig)).wait();
    assert.equal(await tokenIn.allowance(executor.target, helper.target), 0n);
    await invariantClean("separate-spender");
  });

  it("Arc USDC allowance mode: whitelisted spender pulls 0x3600 units, value stays 0", async function () {
    // Kyber/LI.FI pattern: the router pulls canonical-USDC units by allowance
    // instead of taking native value. Give the 0x3600 marker real ERC20 code
    // on this local chain (on Arc it is a precompile; the mock Permit2 still
    // delivers the native leg exactly like production).
    const six = await deploy("MockERC20", ["Canon", "USDC", 6]);
    const runtime = await ethers.provider.getCode(six.target);
    await ethers.provider.send("hardhat_setCode", [USDC_NATIVE, runtime]);
    const canon = await ethers.getContractAt("MockERC20", USDC_NATIVE);
    await (await executor.addGaslessToken(USDC_NATIVE)).wait();
    const target = await deploy("MockHonestTarget");
    await (await executor.addTarget(target.target)).wait();
    await (await executor.addApprovalTarget(target.target)).wait();
    await tokenOut.mint(target.target, ethers.parseUnits("1000", 18));

    const amount6 = 2000000n; // 2.0 USDC in 6-dec units
    // Simulate Arc's unified 0x3600/native balance: the executor's pulled
    // native is spendable as 6-decimal units too. Mint exactly what the
    // router will pull so no dust remains either way.
    await (await canon.mint(executor.target, amount6)).wait();
    const call = target.interface.encodeFunctionData("swap", [USDC_NATIVE, tokenOut.target, amount6, recipient.address, 1n]);
    const req = {
      user: user.address, tokenIn: USDC_NATIVE, amountIn: amount6,
      target: target.target, spender: target.target, tokenOut: tokenOut.target,
      minAmountOut: 1n, recipient: recipient.address, nonce: nextNonce(),
      deadline: 9999999999n, value: 0n, callData: call,
    };
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 201n, dl);
    const before = await tokenOut.balanceOf(recipient.address);
    await (await executor.connect(relayer).execute(req, { nonce: 201n, deadline: dl, signature: "0x" }, sig)).wait();
    assert.equal(await tokenOut.balanceOf(recipient.address) - before, amount6 * 2n);
    assert.equal(await ethers.provider.getBalance(executor.target), 0n);
    // Native-forward mode still enforced when spender is zero.
    const badReq = { ...req, nonce: nextNonce(), value: amount6 };
    const badSig = await signCall(executor, user, { ...badReq, spender: ZERO }, 202n, dl);
    await expectRevert(
      executor.connect(relayer).execute(
        { ...badReq, spender: ZERO }, { nonce: 202n, deadline: dl, signature: "0x" }, badSig
      ),
      "BadValue"
    );
  });

  it("Arc native USDC path works (6-dec amountIn -> 18-dec value)", async function () {
    await (await executor.addGaslessToken(USDC_NATIVE)).wait();
    const nativeTarget = await deploy("MockHonestTarget");
    await (await executor.addTarget(nativeTarget.target)).wait();
    await tokenOut.mint(nativeTarget.target, ethers.parseUnits("1000000", 18));
    const amount6 = 10000000n; // 10.0 USDC (6 decimals)
    const value18 = amount6 * USDC_SCALE;
    const minOut = 1n;
    const call = nativeTarget.interface.encodeFunctionData("swapNative", [tokenOut.target, recipient.address, minOut]);
    const req = {
      user: user.address, tokenIn: USDC_NATIVE, amountIn: amount6,
      target: nativeTarget.target, spender: ZERO, tokenOut: tokenOut.target,
      minAmountOut: minOut, recipient: recipient.address, nonce: nextNonce(),
      deadline: 9999999999n, value: value18, callData: call,
    };
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 91n, dl);
    const before = await tokenOut.balanceOf(recipient.address);
    await (await executor.connect(relayer).execute(req, { nonce: 91n, deadline: dl, signature: "0x" }, sig)).wait();
    const after = await tokenOut.balanceOf(recipient.address);
    assert.equal(after - before, (value18 * 20000n) / 10000n);
    assert.equal(await ethers.provider.getBalance(executor.target), 0n);
  });

  it("ERC20 USDC path works (plain 6-decimal ERC20, no scaling)", async function () {
    const erc20Target = await deploy("MockHonestTarget");
    await (await executor.addTarget(erc20Target.target)).wait();
    await (await executor.addApprovalTarget(erc20Target.target)).wait();
    const out6 = await deploy("MockERC20", ["OUT6", "OUT6", 6]);
    await out6.mint(erc20Target.target, 1000000000000n);
    const amountIn = 5000000n; // 5 USDC6
    const call = erc20Target.interface.encodeFunctionData("swap", [usdc6.target, out6.target, amountIn, recipient.address, 1n]);
    const req = {
      user: user.address, tokenIn: usdc6.target, amountIn,
      target: erc20Target.target, spender: erc20Target.target, tokenOut: out6.target,
      minAmountOut: 1n, recipient: recipient.address, nonce: nextNonce(),
      deadline: 9999999999n, value: 0n, callData: call,
    };
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 92n, dl);
    const before = await out6.balanceOf(recipient.address);
    await (await executor.connect(relayer).execute(req, { nonce: 92n, deadline: dl, signature: "0x" }, sig)).wait();
    assert.equal(await out6.balanceOf(recipient.address) - before, amountIn * 2n);
  });

  it("18/6 decimal confusion is impossible (wrong scale reverts)", async function () {
    await (await executor.addGaslessToken(USDC_NATIVE)).wait();
    const t = await deploy("MockHonestTarget");
    await (await executor.addTarget(t.target)).wait();
    const amount6 = 1000000n; // 1.0 USDC
    // Attacker/user mistake: forward 6-dec value instead of scaled 18-dec.
    const badCall = t.interface.encodeFunctionData("swapNative", [tokenOut.target, recipient.address, 1n]);
    const badReq = {
      user: user.address, tokenIn: USDC_NATIVE, amountIn: amount6,
      target: t.target, spender: ZERO, tokenOut: tokenOut.target,
      minAmountOut: 1n, recipient: recipient.address, nonce: nextNonce(),
      deadline: 9999999999n, value: amount6, callData: badCall, // NOT scaled
    };
    const dl = await latestDeadline();
    const badSig = await signCall(executor, user, badReq, 93n, dl);
    await expectRevert(
      executor.connect(relayer).execute(badReq, { nonce: 93n, deadline: dl, signature: "0x" }, badSig),
      "BadValue"
    );
    // tokenOut == USDC_NATIVE is rejected outright.
    const badOut = baseRequest({ tokenOut: USDC_NATIVE, callData: honestCalldata(1n) });
    const sigOut = await signCall(executor, user, badOut, 94n, dl);
    await expectRevert(
      executor.connect(relayer).execute(badOut, { nonce: 94n, deadline: dl, signature: "0x" }, sigOut),
      "InvalidOutputToken"
    );
    // Raw native needs exact msg.value match.
    await (await executor.addGaslessToken(ZERO)).wait();
    const rawCall = t.interface.encodeFunctionData("swapNative", [tokenOut.target, recipient.address, 1n]);
    const rawReq = {
      user: user.address, tokenIn: ZERO, amountIn: 1000n,
      target: t.target, spender: ZERO, tokenOut: tokenOut.target,
      minAmountOut: 1n, recipient: recipient.address, nonce: nextNonce(),
      deadline: 9999999999n, value: 1000n, callData: rawCall,
    };
    const rawSig = await signCall(executor, user, rawReq, 95n, dl);
    await expectRevert(
      executor.connect(relayer).execute(rawReq, { nonce: 95n, deadline: dl, signature: "0x" }, rawSig, { value: 999n }),
      "BadValue"
    );
  });

  it("raw native input path works end-to-end", async function () {
    await (await executor.addGaslessToken(ZERO)).wait();
    const t = await deploy("MockHonestTarget");
    await (await executor.addTarget(t.target)).wait();
    await tokenOut.mint(t.target, ethers.parseUnits("1000", 18));
    const amount = ethers.parseEther("0.5");
    const call = t.interface.encodeFunctionData("swapNative", [tokenOut.target, recipient.address, 1n]);
    const req = {
      user: user.address, tokenIn: ZERO, amountIn: amount,
      target: t.target, spender: ZERO, tokenOut: tokenOut.target,
      minAmountOut: 1n, recipient: recipient.address, nonce: nextNonce(),
      deadline: 9999999999n, value: amount, callData: call,
    };
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 96n, dl);
    const before = await tokenOut.balanceOf(recipient.address);
    await (await executor.connect(relayer).execute(req, { nonce: 96n, deadline: dl, signature: "0x" }, sig, { value: amount })).wait();
    assert.equal(await tokenOut.balanceOf(recipient.address) - before, (amount * 20000n) / 10000n);
  });

  it("partner TOKEN_X added through whitelist works; removal is immediate", async function () {
    const tokenX = await deploy("MockERC20", ["Partner", "TOKENX", 18]);
    const routerX = await deploy("MockHonestTarget");
    await tokenOut.mint(routerX.target, ethers.parseUnits("1000", 18));
    await tokenX.mint(user.address, ethers.parseUnits("100", 18));
    await tokenX.connect(user).approve(permit2.target, ethers.MaxUint256);
    const amountIn = ethers.parseUnits("10", 18);
    const callX = routerX.interface.encodeFunctionData("swap", [tokenX.target, tokenOut.target, amountIn, recipient.address, 1n]);
    const reqX = {
      user: user.address, tokenIn: tokenX.target, amountIn,
      target: routerX.target, spender: routerX.target, tokenOut: tokenOut.target,
      minAmountOut: 1n, recipient: recipient.address, nonce: nextNonce(),
      deadline: 9999999999n, value: 0n, callData: callX,
    };
    const dl = await latestDeadline();
    // Not yet allowlisted -> fails.
    const sig0 = await signCall(executor, user, reqX, 101n, dl);
    await expectRevert(
      executor.connect(relayer).execute(reqX, { nonce: 101n, deadline: dl, signature: "0x" }, sig0),
      "TokenNotAllowed"
    );
    // Owner lists token + target + spender -> works.
    await (await executor.addGaslessToken(tokenX.target)).wait();
    await (await executor.addTarget(routerX.target)).wait();
    await (await executor.addApprovalTarget(routerX.target)).wait();
    const req1 = { ...reqX, nonce: nextNonce() };
    const sig1 = await signCall(executor, user, req1, 102n, dl);
    await (await executor.connect(relayer).execute(req1, { nonce: 102n, deadline: dl, signature: "0x" }, sig1)).wait();
    // Owner removes token -> immediately ineligible.
    await (await executor.removeGaslessToken(tokenX.target)).wait();
    const req2 = { ...reqX, nonce: nextNonce() };
    const sig2 = await signCall(executor, user, req2, 103n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req2, { nonce: 103n, deadline: dl, signature: "0x" }, sig2),
      "TokenNotAllowed"
    );
    // Owner removes router -> immediately unusable even for still-listed tokens.
    await (await executor.addGaslessToken(tokenX.target)).wait();
    await (await executor.removeTarget(routerX.target)).wait();
    const req3 = { ...reqX, nonce: nextNonce() };
    const sig3 = await signCall(executor, user, req3, 104n, dl);
    await expectRevert(
      executor.connect(relayer).execute(req3, { nonce: 104n, deadline: dl, signature: "0x" }, sig3),
      "TargetNotAllowed"
    );
  });

  it("compromised relayer alone cannot steal user funds", async function () {
    // Attacker holds the stolen relayer key: msg.sender IS the allowlisted relayer.
    const compromised = relayer;
    const amountIn = ethers.parseUnits("100", 18);
    const userBefore = await tokenIn.balanceOf(user.address);
    const signed = baseRequest({ amountIn, callData: honestCalldata(amountIn) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, signed, 111n, dl);
    // 1. Cannot raise amount.
    await expectRevert(
      executor.connect(compromised).execute({ ...signed, amountIn: amountIn * 10n }, { nonce: 111n, deadline: dl, signature: "0x" }, sig),
      "BadSignature"
    );
    // 2. Cannot redirect recipient.
    await expectRevert(
      executor.connect(compromised).execute({ ...signed, recipient: attacker.address }, { nonce: 111n, deadline: dl, signature: "0x" }, sig),
      "BadSignature"
    );
    // 3. Cannot swap Permit2 credentials (bound in the EIP-712 hash).
    await expectRevert(
      executor.connect(compromised).execute(signed, { nonce: 999n, deadline: dl, signature: "0x" }, sig),
      "BadSignature"
    );
    // 4. Cannot replay after the legitimate submission.
    await (await executor.connect(compromised).execute(signed, { nonce: 111n, deadline: dl, signature: "0x" }, sig)).wait();
    await expectRevert(
      executor.connect(compromised).execute(signed, { nonce: 111n, deadline: dl, signature: "0x" }, sig),
      "NonceUsed"
    );
    // Only the single authorized amount left the user.
    assert.equal(await tokenIn.balanceOf(user.address), userBefore - amountIn);
    await invariantClean("compromise");
  });

  it("unlimited Permit2 allowance cannot be overspent beyond the signed amount", async function () {
    // User already gave MaxUint256 to Permit2 in fixture. Signed amount caps the pull.
    const amountIn = ethers.parseUnits("3", 18);
    const req = baseRequest({ amountIn, callData: honestCalldata(amountIn) });
    const dl = await latestDeadline();
    const sig = await signCall(executor, user, req, 121n, dl);
    const userBefore = await tokenIn.balanceOf(user.address);
    await (await executor.connect(relayer).execute(req, { nonce: 121n, deadline: dl, signature: "0x" }, sig)).wait();
    assert.equal(await tokenIn.balanceOf(user.address), userBefore - amountIn);
    // Attacker cannot reuse the allowance without a fresh user signature.
    const forged = baseRequest({ amountIn: amountIn * 100n, callData: honestCalldata(amountIn * 100n) });
    await expectRevert(
      executor.connect(attacker).execute(forged, { nonce: 122n, deadline: dl, signature: sig }, sig),
      "RelayerNotAllowed|BadSignature"
    );
  });

  it("fuzz: randomized honest executions + tamper rejections (invariant: no dust, no allowance)", async function () {
    const rand = mulberry32(0xA53EED);
    const dl = await latestDeadline();
    let okCount = 0;
    for (let i = 0; i < 25; i++) {
      const amt = BigInt(1 + Math.floor(rand() * 500)) * 10n ** 16n; // 0.01 .. ~5 tokens
      await tokenIn.mint(user.address, amt);
      const minOut = BigInt(Math.floor(rand() * 2)) + 1n;
      const call = honestCalldata(amt, minOut);
      const nonce = 1000n + BigInt(i);
      const req = baseRequest({ amountIn: amt, minAmountOut: minOut, nonce, callData: call });
      const pNonce = 5000n + BigInt(i);
      const sig = await signCall(executor, user, req, pNonce, dl);
      // Randomly tamper one run out of five; those must revert.
      if (i % 5 === 4) {
        const bad = { ...req, minAmountOut: (amt * 2n) + 10n ** 30n }; // impossible min
        await expectRevert(
          executor.connect(relayer).execute(bad, { nonce: pNonce, deadline: dl, signature: "0x" }, sig),
          "BadSignature"
        );
        continue;
      }
      await (await executor.connect(relayer).execute(req, { nonce: pNonce, deadline: dl, signature: "0x" }, sig)).wait();
      okCount++;
      assert.equal(await tokenIn.allowance(executor.target, honest.target), 0n, `iter ${i} allowance`);
    }
    assert.ok(okCount >= 15, "fuzz executed enough honest swaps");
    await invariantClean("fuzz");
  });

  it("invariant: whitelist admin surface is owner-only across enumeration", async function () {
    for (const fn of ["addGaslessToken", "addTarget", "addApprovalTarget", "addRelayer"]) {
      await expectRevert(executor.connect(attacker)[fn](attacker.address), "OwnableUnauthorizedAccount");
    }
    const [tokens, targets, spenders, relayers] = await Promise.all([
      executor.getGaslessTokens(), executor.getExecutionTargets(),
      executor.getApprovalTargets(), executor.getRelayers(),
    ]);
    assert.ok(tokens.includes(tokenIn.target));
    assert.ok(targets.includes(honest.target));
    assert.ok(spenders.includes(honest.target));
    assert.ok(relayers.includes(relayer.address));
  });
});
