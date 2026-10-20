const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

const ZERO = ethers.ZeroAddress;
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const USDC_SCALE = 1000000000000n;

// Exactly what a wallet is asked to sign (frontend will use the same shape).
const PERMIT_WITNESS_TYPES = {
  PermitWitnessTransferFrom: [
    { name: "permitted", type: "TokenPermissions" },
    { name: "spender", type: "address" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
    { name: "witness", type: "SponsoredSwap" },
  ],
  TokenPermissions: [
    { name: "token", type: "address" },
    { name: "amount", type: "uint256" },
  ],
  SponsoredSwap: [
    { name: "target", type: "address" },
    { name: "spender", type: "address" },
    { name: "tokenOut", type: "address" },
    { name: "minAmountOut", type: "uint256" },
    { name: "recipient", type: "address" },
    { name: "value", type: "uint256" },
    { name: "callDataHash", type: "bytes32" },
  ],
};

async function deploy(name, args = []) {
  const f = await ethers.getContractFactory(name);
  const c = await f.deploy(...args);
  await c.waitForDeployment();
  return c;
}

async function chainId() {
  return (await ethers.provider.getNetwork()).chainId;
}

function typedMessage(order, executorAddress) {
  return {
    permitted: { token: order.tokenIn, amount: order.amountIn },
    spender: executorAddress,
    nonce: order.nonce,
    deadline: order.deadline,
    witness: {
      target: order.target,
      spender: order.spender,
      tokenOut: order.tokenOut,
      minAmountOut: order.minAmountOut,
      recipient: order.recipient,
      value: order.value,
      callDataHash: ethers.keccak256(order.callData),
    },
  };
}

async function permit2Domain(permit2Address, overrideChainId) {
  return { name: "Permit2", chainId: overrideChainId ?? (await chainId()), verifyingContract: permit2Address };
}

async function signOrder(signer, order, { permit2, executor, chain } = {}) {
  return signer.signTypedData(
    await permit2Domain(permit2, chain),
    PERMIT_WITNESS_TYPES,
    typedMessage(order, executor),
  );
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

describe("AchSponsoredExecutorV3 — one-signature Permit2 witness", function () {
  let owner, user, relayer, attacker, recipient;
  let permit2, executor;
  let tokenIn, tokenIn2, tokenOut, tokenOut2;
  let honest, honest2;
  let nonceSeq = 0n;
  const nextNonce = () => (nonceSeq += 1n) + (BigInt(Date.now()) << 64n);

  async function sign(order, opts = {}) {
    return signOrder(opts.signer ?? user, order, {
      permit2: opts.permit2 ?? permit2.target,
      executor: opts.executor ?? executor.target,
      chain: opts.chain,
    });
  }

  async function deadline(offset = 3600) {
    const b = await ethers.provider.getBlock("latest");
    return BigInt(b.timestamp + offset);
  }

  function swapCall(target, { tIn = tokenIn.target, tOut = tokenOut.target, amount, to = recipient.address, min = 1n } = {}) {
    return target.interface.encodeFunctionData("swap", [tIn, tOut, amount, to, min]);
  }

  async function baseOrder(over = {}) {
    const amountIn = over.amountIn ?? ethers.parseUnits("100", 18);
    return {
      user: user.address,
      tokenIn: tokenIn.target,
      amountIn,
      nonce: nextNonce(),
      deadline: await deadline(),
      target: honest.target,
      spender: honest.target,
      tokenOut: tokenOut.target,
      minAmountOut: 1n,
      recipient: recipient.address,
      value: 0n,
      callData: swapCall(honest, { amount: amountIn }),
      ...over,
    };
  }

  async function run(order, signature, from = relayer) {
    return (await executor.connect(from).execute(order, signature)).wait();
  }

  async function invariantClean(tag) {
    for (const t of [tokenIn, tokenIn2, tokenOut, tokenOut2]) {
      assert.equal(await t.balanceOf(executor.target), 0n, `${tag}: token dust`);
    }
    for (const s of [honest, honest2]) {
      assert.equal(await tokenIn.allowance(executor.target, s.target), 0n, `${tag}: leftover approval`);
    }
    assert.equal(await ethers.provider.getBalance(executor.target), 0n, `${tag}: native dust`);
  }

  beforeEach(async function () {
    [owner, user, relayer, attacker, recipient] = await ethers.getSigners();
    permit2 = await deploy("MockPermit2Witness");
    executor = await deploy("AchSponsoredExecutorV3", [permit2.target]);

    tokenIn = await deploy("MockERC20", ["Input", "INP", 18]);
    tokenIn2 = await deploy("MockERC20", ["Input2", "INP2", 18]);
    tokenOut = await deploy("MockERC20", ["Output", "OUT", 18]);
    tokenOut2 = await deploy("MockERC20", ["Output2", "OUT2", 18]);
    honest = await deploy("MockHonestTarget");
    honest2 = await deploy("MockHonestTarget");
    for (const r of [honest, honest2]) {
      await tokenOut.mint(r.target, ethers.parseUnits("1000000", 18));
      await tokenOut2.mint(r.target, ethers.parseUnits("1000000", 18));
    }

    for (const t of [tokenIn, tokenIn2]) await (await executor.addInputToken(t.target)).wait();
    for (const r of [honest, honest2]) {
      await (await executor.addTarget(r.target)).wait();
      await (await executor.addApprovalTarget(r.target)).wait();
    }
    await (await executor.addRelayer(relayer.address)).wait();

    for (const t of [tokenIn, tokenIn2]) {
      await t.mint(user.address, ethers.parseUnits("100000", 18));
      await t.connect(user).approve(permit2.target, ethers.MaxUint256);
    }
    await owner.sendTransaction({ to: permit2.target, value: ethers.parseEther("100") });
  });

  /* ── Signature binding ── */

  it("happy path: one signature executes the exact signed swap", async function () {
    const order = await baseOrder();
    const sig = await sign(order);
    const userBefore = await tokenIn.balanceOf(user.address);
    await run(order, sig);
    assert.equal(await tokenOut.balanceOf(recipient.address), order.amountIn * 2n);
    assert.equal(userBefore - (await tokenIn.balanceOf(user.address)), order.amountIn);
    await invariantClean("happy");
  });

  it("on-chain signingDigest equals the wallet's EIP-712 digest (type string matches)", async function () {
    const order = await baseOrder();
    const walletDigest = ethers.TypedDataEncoder.hash(
      await permit2Domain(permit2.target),
      PERMIT_WITNESS_TYPES,
      typedMessage(order, executor.target),
    );
    assert.equal(await executor.signingDigest(order), walletDigest);
    const typeString = ethers.TypedDataEncoder.from(PERMIT_WITNESS_TYPES).encodeType("PermitWitnessTransferFrom");
    const stub = "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,";
    assert.equal(stub + (await executor.WITNESS_TYPE_STRING()), typeString);
    // Recovering the wallet signature from the on-chain digest yields the user.
    assert.equal(ethers.recoverAddress(walletDigest, await sign(order)), user.address);
  });

  it("changing ANY field after signing is rejected", async function () {
    const cases = {
      tokenIn: (o) => ({ tokenIn: tokenIn2.target, callData: swapCall(honest, { tIn: tokenIn2.target, amount: o.amountIn }) }),
      amountIn: (o) => ({ amountIn: o.amountIn + 1n }),
      nonce: (o) => ({ nonce: o.nonce + 1n }),
      deadline: (o) => ({ deadline: o.deadline + 1n }),
      target: () => ({ target: honest2.target }),
      spender: () => ({ spender: honest2.target }),
      tokenOut: () => ({ tokenOut: tokenOut2.target }),
      minAmountOut: () => ({ minAmountOut: 2n }),
      recipient: () => ({ recipient: attacker.address }),
      callData: (o) => ({ callData: swapCall(honest, { amount: o.amountIn, to: attacker.address }) }),
      user: () => ({ user: attacker.address }),
    };
    for (const [field, change] of Object.entries(cases)) {
      const order = await baseOrder();
      const sig = await sign(order);
      await expectRevert(run({ ...order, ...change(order) }, sig), "InvalidSigner|InvalidNonce");
      // The untouched order still works: nothing was consumed by the failed attempt.
      await run(order, sig);
      assert.ok(true, field);
    }
    await invariantClean("tamper");
  });

  it("value cannot be changed by the relayer (USDC native-forward)", async function () {
    await (await executor.addInputToken(USDC_NATIVE)).wait();
    const t = await deploy("MockHonestTarget");
    await (await executor.addTarget(t.target)).wait();
    await tokenOut.mint(t.target, ethers.parseUnits("1000000", 18));
    const amount6 = 5_000_000n;
    const order = await baseOrder({
      tokenIn: USDC_NATIVE, amountIn: amount6, target: t.target, spender: ZERO,
      value: amount6 * USDC_SCALE,
      callData: t.interface.encodeFunctionData("swapNative", [tokenOut.target, recipient.address, 1n]),
    });
    const sig = await sign(order);
    await expectRevert(run({ ...order, value: 1n }, sig), "BadValue");
    await run(order, sig);
    assert.equal(await tokenOut.balanceOf(recipient.address), amount6 * USDC_SCALE * 2n);
    await invariantClean("usdc-forward");
  });

  it("signatures from another signer, executor, chain or Permit2 are rejected", async function () {
    const order = await baseOrder();
    await expectRevert(run(order, await sign(order, { signer: attacker })), "InvalidSigner");
    await expectRevert(run(order, await sign(order, { executor: attacker.address })), "InvalidSigner");
    await expectRevert(run(order, await sign(order, { chain: 1n })), "InvalidSigner");
    await expectRevert(run(order, await sign(order, { permit2: attacker.address })), "InvalidSigner");
    await run(order, await sign(order));
  });

  it("empty, short or garbage signatures are rejected", async function () {
    const order = await baseOrder();
    await expectRevert(run(order, "0x"), "InvalidSignatureLength");
    await expectRevert(run(order, "0x" + "11".repeat(30)), "InvalidSignatureLength");
    await expectRevert(run(order, "0x" + "00".repeat(65)), "InvalidSignature");
  });

  it("replay of the same signature fails", async function () {
    const order = await baseOrder();
    const sig = await sign(order);
    await run(order, sig);
    await expectRevert(run(order, sig), "InvalidNonce");
  });

  it("user can cancel a signed swap through Permit2 nonce invalidation", async function () {
    const order = await baseOrder();
    const sig = await sign(order);
    const wordPos = order.nonce >> 8n;
    const mask = 1n << (order.nonce & 255n);
    await (await permit2.connect(user).invalidateUnorderedNonces(wordPos, mask)).wait();
    await expectRevert(run(order, sig), "InvalidNonce");
  });

  it("expired authorization fails", async function () {
    const order = await baseOrder({ deadline: (await deadline(0)) - 10n });
    await expectRevert(run(order, await sign(order)), "DeadlineExpired");
  });

  /* ── Allowlists and access control ── */

  it("non-allowlisted input, target and spender are rejected even when signed", async function () {
    const rogue = await deploy("MockERC20", ["Rogue", "RG", 18]);
    const rogueRouter = await deploy("MockHonestTarget");
    const cases = [
      [{ tokenIn: rogue.target }, "TokenNotAllowed"],
      [{ target: rogueRouter.target }, "TargetNotAllowed"],
      [{ spender: rogueRouter.target }, "SpenderNotAllowed"],
    ];
    for (const [over, err] of cases) {
      const order = await baseOrder(over);
      await expectRevert(run(order, await sign(order)), err);
    }
  });

  it("output is not allowlisted: any signed token settles, 0x3600 must be native", async function () {
    // tokenOut is in the witness, so only the user picks it. A token the owner
    // never listed settles like any other.
    const fresh = await deploy("MockERC20", ["Fresh", "FRSH", 18]);
    await fresh.mint(honest.target, ethers.parseUnits("1000000", 18));
    const amountIn = ethers.parseUnits("5", 18);
    const order = await baseOrder({
      amountIn, tokenOut: fresh.target, minAmountOut: amountIn * 2n,
      callData: swapCall(honest, { tOut: fresh.target, amount: amountIn }),
    });
    await run(order, await sign(order));
    assert.equal(await fresh.balanceOf(recipient.address), amountIn * 2n);
    assert.equal(await fresh.balanceOf(executor.target), 0n);
    await invariantClean("unlisted-output");

    // USDC output is address(0); the 6-decimal view is refused before any pull.
    const usdcOut = await baseOrder({ tokenOut: USDC_NATIVE });
    await expectRevert(run(usdcOut, await sign(usdcOut)), "InvalidOutputToken");
  });

  it("unauthorized relayer fails with enforcement on; the signature still binds when off", async function () {
    const order = await baseOrder();
    const sig = await sign(order);
    await expectRevert(run(order, sig, attacker), "RelayerNotAllowed");
    await (await executor.setRelayerEnforcement(false)).wait();
    await expectRevert(run({ ...order, recipient: attacker.address }, sig, attacker), "InvalidSigner");
    await run(order, sig, attacker);
    assert.equal(await tokenOut.balanceOf(recipient.address), order.amountIn * 2n);
  });

  it("execute is not payable: a relayer cannot fund or attach value", async function () {
    const order = await baseOrder();
    const sig = await sign(order);
    await expectRevert(executor.connect(relayer).execute(order, sig, { value: 1n }), "non-payable|revert");
  });

  it("admin surface is owner-only and rejects dangerous entries", async function () {
    const r = attacker.address;
    const e = executor.connect(relayer);
    for (const call of [
      e.addInputToken(r), e.removeInputToken(tokenIn.target),
      e.addTarget(r), e.removeTarget(honest.target), e.addApprovalTarget(r), e.removeApprovalTarget(honest.target),
      e.addRelayer(r), e.removeRelayer(relayer.address), e.setRelayerEnforcement(false), e.pause(), e.unpause(),
      e.rescueTokens(tokenIn.target, 1n), e.rescueETH(),
    ]) {
      await expectRevert(call, "OwnableUnauthorizedAccount");
    }
    await expectRevert(executor.addInputToken(ZERO), "TokenNotAllowed");
    await expectRevert(executor.addTarget(permit2.target), "TargetNotAllowed");
    await expectRevert(executor.addTarget(executor.target), "TargetNotAllowed");
    await expectRevert(executor.addApprovalTarget(permit2.target), "SpenderNotAllowed");
  });

  it("paused executor rejects everything", async function () {
    const order = await baseOrder();
    const sig = await sign(order);
    await (await executor.pause()).wait();
    await expectRevert(run(order, sig), "EnforcedPause");
    await (await executor.unpause()).wait();
    await run(order, sig);
  });

  it("input and output must differ (including USDC_NATIVE vs native output)", async function () {
    await (await executor.addInputToken(USDC_NATIVE)).wait();
    const same = await baseOrder({ tokenOut: tokenIn.target });
    await expectRevert(run(same, await sign(same)), "SameToken");
    const usdc = await baseOrder({ tokenIn: USDC_NATIVE, amountIn: 1_000_000n, tokenOut: ZERO, spender: ZERO, value: 1_000_000n * USDC_SCALE });
    await expectRevert(run(usdc, await sign(usdc)), "SameToken");
  });

  it("zero amounts, bad recipient and empty calldata are rejected", async function () {
    for (const [over, err] of [
      [{ amountIn: 0n }, "ZeroAmount"],
      [{ minAmountOut: 0n }, "ZeroAmount"],
      [{ recipient: ZERO }, "InvalidRecipient"],
      [{ callData: "0x" }, "EmptyCallData"],
    ]) {
      const order = await baseOrder(over);
      await expectRevert(run(order, await sign(order)), err);
    }
    const self = await baseOrder();
    self.recipient = executor.target;
    await expectRevert(run(self, await sign(self)), "InvalidRecipient");
  });

  /* ── Hostile routers and tokens ── */

  it("malicious router cannot drain more than signed or misdirect output", async function () {
    const mal = await deploy("MockMaliciousTarget", [attacker.address]);
    await (await executor.addTarget(mal.target)).wait();
    await (await executor.addApprovalTarget(mal.target)).wait();
    await (await mal.setExecutor(executor.target)).wait();
    await tokenOut.mint(mal.target, ethers.parseUnits("1000", 18));
    const amountIn = ethers.parseUnits("20", 18);
    const userBefore = await tokenIn.balanceOf(user.address);

    await (await mal.setMode(1)).wait(); // DrainExtra
    const drain = await baseOrder({ amountIn, target: mal.target, spender: mal.target, callData: swapCall(mal, { amount: amountIn }) });
    await expectRevert(run(drain, await sign(drain)), "ExternalCallFailed");

    await (await mal.setMode(4)).wait(); // SendToAttacker
    const misdirect = await baseOrder({ amountIn, target: mal.target, spender: mal.target, minAmountOut: amountIn, callData: swapCall(mal, { amount: amountIn }) });
    await expectRevert(run(misdirect, await sign(misdirect)), "MinimumOutputNotMet");

    assert.equal(await tokenIn.balanceOf(user.address), userBefore, "user untouched after reverts");
    await invariantClean("malicious");
  });

  it("reentrancy through a hostile input token is blocked; admin callbacks fail", async function () {
    const evil = await deploy("MockReentrantERC20");
    await (await executor.addInputToken(evil.target)).wait();
    await evil.mint(user.address, ethers.parseUnits("1000", 18));
    await evil.connect(user).approve(permit2.target, ethers.MaxUint256);
    const amountIn = ethers.parseUnits("10", 18);
    const inner = await baseOrder({ tokenIn: evil.target, amountIn, callData: swapCall(honest, { tIn: evil.target, amount: amountIn }) });
    const reenter = executor.interface.encodeFunctionData("execute", [inner, await sign(inner)]);
    await (await evil.arm(executor.target, reenter)).wait();
    const outer = await baseOrder({ tokenIn: evil.target, amountIn, callData: swapCall(honest, { tIn: evil.target, amount: amountIn }) });
    // The token re-enters during the router's pull; the token itself requires
    // that re-entry to fail, so success here proves the guard held.
    await run(outer, await sign(outer));
    await (await evil.disarm()).wait();

    const mal = await deploy("MockMaliciousTarget", [attacker.address]);
    await (await executor.addTarget(mal.target)).wait();
    await (await executor.addApprovalTarget(mal.target)).wait();
    await (await mal.setExecutor(executor.target)).wait();
    await (await mal.setMode(3)).wait(); // CallbackIntoExecutor (rescueTokens)
    await tokenOut.mint(mal.target, ethers.parseUnits("100", 18));
    const amount2 = ethers.parseUnits("5", 18);
    const cb = await baseOrder({ amountIn: amount2, target: mal.target, spender: mal.target, callData: swapCall(mal, { amount: amount2 }) });
    await run(cb, await sign(cb));
  });

  it("failed router call strands nothing and consumes nothing", async function () {
    const failing = await deploy("MockFailingTarget");
    await (await executor.addTarget(failing.target)).wait();
    const userBefore = await tokenIn.balanceOf(user.address);
    const order = await baseOrder({ target: failing.target, spender: ZERO, callData: failing.interface.encodeFunctionData("swap") });
    const sig = await sign(order);
    await expectRevert(run(order, sig), "ExternalCallFailed");
    assert.equal(await tokenIn.balanceOf(user.address), userBefore);
    // The nonce was not consumed (whole tx reverted): cancel still works.
    await (await permit2.connect(user).invalidateUnorderedNonces(order.nonce >> 8n, 1n << (order.nonce & 255n))).wait();
    await invariantClean("failing");
  });

  it("garbage return data cannot fake success", async function () {
    const garbage = await deploy("MockGarbageReturnTarget");
    await (await executor.addTarget(garbage.target)).wait();
    await (await executor.addApprovalTarget(garbage.target)).wait();
    const amountIn = ethers.parseUnits("7", 18);
    const order = await baseOrder({
      amountIn, target: garbage.target, spender: garbage.target,
      callData: garbage.interface.encodeFunctionData("swap", [tokenIn.target, amountIn]),
    });
    await expectRevert(run(order, await sign(order)), "MinimumOutputNotMet");
  });

  /* ── Settlement ── */

  it("unused input is refunded to the user, not the recipient", async function () {
    const amountIn = ethers.parseUnits("100", 18);
    const used = ethers.parseUnits("60", 18);
    const order = await baseOrder({ amountIn, callData: swapCall(honest, { amount: used }) });
    const before = await tokenIn.balanceOf(user.address);
    await run(order, await sign(order));
    assert.equal(before - (await tokenIn.balanceOf(user.address)), used);
    assert.equal(await tokenIn.balanceOf(recipient.address), 0n);
    await invariantClean("refund");
  });

  it("separate approval target (spender != target) works and is cleaned", async function () {
    const helper = await deploy("MockPullHelper");
    const sep = await deploy("MockSeparateSpenderTarget", [helper.target]);
    await (await executor.addTarget(sep.target)).wait();
    await (await executor.addApprovalTarget(helper.target)).wait();
    await tokenOut.mint(sep.target, ethers.parseUnits("1000", 18));
    const amountIn = ethers.parseUnits("25", 18);
    const order = await baseOrder({ amountIn, target: sep.target, spender: helper.target, callData: swapCall(sep, { amount: amountIn }) });
    await run(order, await sign(order));
    assert.equal(await tokenIn.allowance(executor.target, helper.target), 0n);
    await invariantClean("separate-spender");
  });

  it("ERC20 input -> native output settles to the recipient", async function () {
    await ethers.provider.send("hardhat_setBalance", [honest.target, "0x" + ethers.parseEther("1000").toString(16)]);
    const amountIn = ethers.parseUnits("3", 18);
    const order = await baseOrder({
      amountIn, tokenOut: ZERO, minAmountOut: amountIn * 2n,
      callData: honest.interface.encodeFunctionData("swapToNative", [tokenIn.target, amountIn, recipient.address, 1n]),
    });
    const before = await ethers.provider.getBalance(recipient.address);
    await run(order, await sign(order));
    assert.equal((await ethers.provider.getBalance(recipient.address)) - before, amountIn * 2n);
    await invariantClean("native-out");
  });

  it("USDC allowance mode: spender pulls 0x3600 units with zero value", async function () {
    const six = await deploy("MockERC20", ["Canon", "USDC", 6]);
    await ethers.provider.send("hardhat_setCode", [USDC_NATIVE, await ethers.provider.getCode(six.target)]);
    const canon = await ethers.getContractAt("MockERC20", USDC_NATIVE);
    await (await executor.addInputToken(USDC_NATIVE)).wait();
    const amount6 = 2_000_000n;
    // Local stand-in for Arc's unified balance: the executor's 6-dec units are
    // minted directly; the mock Permit2's native leg is refunded as unused input.
    await (await canon.mint(executor.target, amount6)).wait();
    const order = await baseOrder({
      tokenIn: USDC_NATIVE, amountIn: amount6,
      callData: swapCall(honest, { tIn: USDC_NATIVE, amount: amount6 }),
    });
    await expectRevert(run({ ...order, value: amount6 * USDC_SCALE }, await sign({ ...order, value: amount6 * USDC_SCALE })), "BadValue");
    await run(order, await sign(order));
    assert.equal(await tokenOut.balanceOf(recipient.address), amount6 * 2n);
    assert.equal(await canon.allowance(executor.target, honest.target), 0n);
    assert.equal(await ethers.provider.getBalance(executor.target), 0n);
  });

  it("USDC native-forward: wrong value scale is rejected", async function () {
    await (await executor.addInputToken(USDC_NATIVE)).wait();
    const amount6 = 1_000_000n;
    for (const value of [amount6, amount6 * USDC_SCALE - 1n, 0n]) {
      const order = await baseOrder({ tokenIn: USDC_NATIVE, amountIn: amount6, spender: ZERO, value });
      await expectRevert(run(order, await sign(order)), "BadValue");
    }
  });

  /* ── Fuzz ── */

  it("fuzz: honest executions succeed, random tampering never does (no dust, no allowance)", async function () {
    const rand = mulberry32(0xac45);
    const fields = ["amountIn", "minAmountOut", "recipient", "tokenOut", "target", "callData", "nonce", "deadline"];
    for (let i = 0; i < 25; i += 1) {
      const amountIn = BigInt(1 + Math.floor(rand() * 1e6)) * 10n ** 12n;
      const order = await baseOrder({ amountIn, minAmountOut: amountIn, callData: swapCall(honest, { amount: amountIn }) });
      const sig = await sign(order);
      const field = fields[Math.floor(rand() * fields.length)];
      const bad = { ...order };
      if (field === "amountIn") bad.amountIn = amountIn + 1n;
      if (field === "minAmountOut") bad.minAmountOut = 1n;
      if (field === "recipient") bad.recipient = attacker.address;
      if (field === "tokenOut") bad.tokenOut = tokenOut2.target;
      if (field === "target") bad.target = honest2.target;
      if (field === "callData") bad.callData = swapCall(honest, { amount: amountIn, to: attacker.address });
      if (field === "nonce") bad.nonce = order.nonce + 1n;
      if (field === "deadline") bad.deadline = order.deadline + 1n;
      await expectRevert(run(bad, sig), "InvalidSigner|InvalidNonce");
      await run(order, sig);
    }
    await invariantClean("fuzz");
  });
});
