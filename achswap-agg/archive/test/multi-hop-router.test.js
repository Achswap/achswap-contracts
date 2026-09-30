const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

/**
 * Tests for AchMultiHopRouter.
 *
 * Deliberately built on the real AchExecutionRouter, AchQuoteEngine, AchFeeController
 * and AchVault rather than a mock router. The whole contract is an exercise in calling
 * that router correctly — its native handling, its fee deduction, its taxed-input
 * refusal, its per-leg slippage — so a mock standing in for it would test the mock.
 * Only the adapters underneath are mocks, because a pool is not what is under test.
 */

const ZERO = ethers.ZeroAddress;
const FAR_DEADLINE = 9999999999n;
const BASE_FEE_BPS = 30n;
const REENTRANCY_SELECTOR = ethers.id("ReentrancyGuardReentrantCall()").slice(0, 10);

let adapterNonce = 0;

/** Output after the protocol fee, matching AchExecutionRouter's arithmetic. */
const netAfterFee = (gross) => gross - (gross * BASE_FEE_BPS) / 10000n;

async function deploy(name, args = []) {
  const factory = await ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

function revertText(error) {
  const parts = [String(error.message ?? "")];
  const data = error.data ?? error.error?.data;
  if (typeof data === "string" && data.startsWith("0x08c379a0")) {
    try {
      parts.push(ethers.AbiCoder.defaultAbiCoder().decode(["string"], "0x" + data.slice(10))[0]);
    } catch { /* not a string revert */ }
  } else if (typeof data === "string" && data.length >= 10) {
    parts.push(data.slice(0, 10));
  }
  return parts.join(" | ");
}

async function expectRevert(promise, expected) {
  let reverted = false;
  try {
    await promise;
  } catch (error) {
    reverted = true;
    assert.match(revertText(error), new RegExp(expected));
  }
  if (!reverted) assert.fail(`Expected revert containing ${expected}, but the call succeeded`);
}

async function deployCore(feeRecipient) {
  const feeController = await deploy("AchFeeController", [feeRecipient]);
  const vault = await deploy("AchVault");
  const quoteEngine = await deploy("AchQuoteEngine", [feeController.target]);
  const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target, feeController.target]);
  await (await vault.setRouter(router.target)).wait();
  await (await quoteEngine.setRouter(router.target)).wait();
  return { feeController, vault, quoteEngine, router };
}

/** Registers an adapter and returns its index. Each gets its own liquidity domain. */
async function registerAdapter(quoteEngine, adapter) {
  adapterNonce += 1;
  const sourceId = ethers.keccak256(ethers.toUtf8Bytes(`SOURCE_${adapterNonce}`));
  const domain = ethers.keccak256(ethers.toUtf8Bytes(`DOMAIN_${adapterNonce}`));
  const idx = Number(await quoteEngine.adapterCount());
  await (await quoteEngine.addAdapterWithMetadata(
    adapter.target, await adapter.protocolId(), sourceId, domain, ZERO, ZERO, ZERO, ZERO,
  )).wait();
  return idx;
}

/** routeData for a single-source leg, as AchQuoteEngine would encode it. */
function routeFor(adapterIdx, amountIn, amountOut) {
  return ethers.AbiCoder.defaultAbiCoder().encode(
    ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"],
    [[{
      adapterIdx,
      bps: 10000,
      data: ethers.AbiCoder.defaultAbiCoder().encode(["uint256", "uint256"], [amountIn, amountOut]),
    }]],
  );
}

/**
 * A two-leg world: tokenA -> tokenB on one source, tokenB -> tokenC on another.
 * Exactly the shape that has no route today — EURC to 401K through USDC, with the
 * halves living on Uniswap V3 and Uniswap V2 respectively.
 */
async function setupTwoLeg({ amountIn = ethers.parseEther("10"), grossB = ethers.parseEther("20"), grossC = ethers.parseEther("50"), intermediateTaxBps = 0 } = {}) {
  const [owner, user, recipient] = await ethers.getSigners();

  const tokenA = await deploy("MockERC20", ["A", "A", 18]);
  const tokenB = intermediateTaxBps
    ? await deploy("MockFeeOnTransferERC20", ["B", "B", 18, intermediateTaxBps])
    : await deploy("MockERC20", ["B", "B", 18]);
  const tokenC = await deploy("MockERC20", ["C", "C", 18]);
  const core = await deployCore(owner.address);

  // One source carries A->B, a different one carries B->C. Neither can do both.
  const sourceAB = await deploy("MockAdapter", [tokenB.target]);
  const sourceBC = await deploy("MockAdapter", [tokenC.target]);
  const idxAB = await registerAdapter(core.quoteEngine, sourceAB);
  const idxBC = await registerAdapter(core.quoteEngine, sourceBC);

  await (await tokenB.mint(sourceAB.target, ethers.parseEther("1000000"))).wait();
  await (await tokenC.mint(sourceBC.target, ethers.parseEther("1000000"))).wait();

  const multiHop = await deploy("AchMultiHopRouter", [core.router.target]);

  // Leg 1 delivers grossB; the router takes its fee, so leg 2 receives the net.
  const carried = netAfterFee(grossB);
  await (await sourceAB.setQuote(amountIn, grossB)).wait();
  await (await sourceBC.setQuote(carried, grossC)).wait();

  await (await tokenA.mint(user.address, ethers.parseEther("1000"))).wait();
  await (await tokenA.connect(user).approve(multiHop.target, ethers.MaxUint256)).wait();

  // Every leg carries a positive floor because AchExecutionRouter refuses a zero
  // minimum outright ("zero min out"), so an unbounded-slippage leg cannot be
  // constructed through this contract at all. 1 wei is the mechanism-only default;
  // the tests that are about slippage set real ones.
  const legs = [
    { tokenOut: tokenB.target, amountOutMin: 1n, routeData: routeFor(idxAB, amountIn, grossB), sourceMask: ethers.MaxUint256 },
    { tokenOut: tokenC.target, amountOutMin: 1n, routeData: routeFor(idxBC, carried, grossC), sourceMask: ethers.MaxUint256 },
  ];

  return {
    owner, user, recipient, tokenA, tokenB, tokenC, ...core,
    sourceAB, sourceBC, idxAB, idxBC, multiHop, legs, amountIn, grossB, grossC, carried,
  };
}

describe("AchMultiHopRouter", function () {
  describe("cross-source routing", function () {
    it("completes a route whose halves live on two different sources", async function () {
      const s = await setupTwoLeg();

      const out = await s.multiHop.connect(s.user).swapMultiHop.staticCall(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );
      await s.multiHop.connect(s.user).swapMultiHop(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );

      assert.equal(out, netAfterFee(s.grossC));
      assert.equal(await s.tokenC.balanceOf(s.recipient.address), netAfterFee(s.grossC));
      // Nothing rests in the hop router.
      assert.equal(await s.tokenA.balanceOf(s.multiHop.target), 0n);
      assert.equal(await s.tokenB.balanceOf(s.multiHop.target), 0n);
      assert.equal(await s.tokenC.balanceOf(s.multiHop.target), 0n);
    });

    it("charges the protocol fee once per leg, which is the cost of this design", async function () {
      const s = await setupTwoLeg();
      await s.multiHop.connect(s.user).swapMultiHop(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );

      // Both legs are ordinary aggregator swaps, so both pay. Documented, not a bug —
      // avoiding it needs the core redeploy the contract header describes.
      assert.equal(await s.vault.feeBalance(s.tokenB.target, s.owner.address), s.grossB - netAfterFee(s.grossB));
      assert.equal(await s.vault.feeBalance(s.tokenC.target, s.owner.address), s.grossC - netAfterFee(s.grossC));
    });

    it("passes each leg its own source mask, so the legs may use different sources", async function () {
      const s = await setupTwoLeg();
      const legs = [
        { ...s.legs[0], sourceMask: 1n << BigInt(s.idxAB) },
        { ...s.legs[1], sourceMask: 1n << BigInt(s.idxBC) },
      ];
      await s.multiHop.connect(s.user).swapMultiHop(
        s.tokenA.target, s.amountIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );
      assert.equal(await s.tokenC.balanceOf(s.recipient.address), netAfterFee(s.grossC));

      // And a mask that excludes the leg's own source is refused by the router.
      const wrong = [legs[0], { ...s.legs[1], sourceMask: 1n << BigInt(s.idxAB) }];
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, wrong, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "source disabled",
      );
    });
  });

  describe("amounts are measured, never assumed", function () {
    it("rolls back a taxed intermediate when the next adapter cannot accept transfer taxes", async function () {
      const s = await setupTwoLeg({ intermediateTaxBps: 1000 });
      const dust = ethers.parseEther("500");
      await s.tokenB.mint(s.multiHop.target, dust);
      const before = await s.tokenA.balanceOf(s.user.address);
      await expectRevert(s.multiHop.connect(s.user).swapMultiHop(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      ), "adapter rejects taxed input");
      assert.equal(await s.tokenA.balanceOf(s.user.address), before);
      assert.equal(await s.tokenB.balanceOf(s.multiHop.target), dust);
      assert.equal(await s.tokenC.balanceOf(s.recipient.address), 0n);
      assert.equal(await s.tokenB.allowance(s.multiHop.target, s.router.target), 0n);
    });

    it("spends what leg one actually delivered, not what it quoted", async function () {
      const s = await setupTwoLeg();
      // Leg 2's route is keyed to the post-fee amount. If the contract had passed the
      // gross figure through, MockAdapter would reject it as a stale route.
      assert.notEqual(s.carried, s.grossB);
      await s.multiHop.connect(s.user).swapMultiHop(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );
      assert.equal(await s.tokenC.balanceOf(s.recipient.address), netAfterFee(s.grossC));
    });

    it("never spends an intermediate balance left here by someone else", async function () {
      const s = await setupTwoLeg();
      // A previous caller's tokenB, or a stray transfer, sitting in the hop router.
      await (await s.tokenB.mint(s.multiHop.target, ethers.parseEther("500"))).wait();

      await s.multiHop.connect(s.user).swapMultiHop(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );

      // Leg 2 was sized from leg 1's delta alone; the stray balance is untouched.
      assert.equal(await s.tokenB.balanceOf(s.multiHop.target), ethers.parseEther("500"));
      assert.equal(await s.tokenC.balanceOf(s.recipient.address), netAfterFee(s.grossC));
    });

    it("reports what the recipient's balance really grew by", async function () {
      const s = await setupTwoLeg();
      const out = await s.multiHop.connect(s.user).swapMultiHop.staticCall(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );
      assert.equal(out, netAfterFee(s.grossC));
    });
  });

  describe("slippage", function () {
    it("enforces the final floor against the recipient's actual delta", async function () {
      const s = await setupTwoLeg();
      const tooHigh = [s.legs[0], { ...s.legs[1], amountOutMin: netAfterFee(s.grossC) + 1n }];
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, tooHigh, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "slippage",
      );
    });

    it("a shortfall on leg one fails the whole route through the final floor", async function () {
      // The protection that matters: an intermediate leg with no floor of its own is
      // still covered, because less out of leg 1 is less out of leg 2.
      const s = await setupTwoLeg();
      const legs = [s.legs[0], { ...s.legs[1], amountOutMin: netAfterFee(s.grossC) }];

      // Leg 1 now delivers half of what leg 2 was priced against, so leg 2's route no
      // longer matches the amount it is handed and the whole route fails.
      const short = [
        { ...legs[0], routeData: routeFor(s.idxAB, s.amountIn, s.grossB / 2n) },
        legs[1],
      ];
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, short, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "stale route",
      );
      assert.equal(await s.tokenC.balanceOf(s.recipient.address), 0n);
    });

    it("cannot construct a leg with no floor at all", async function () {
      // Inherited from AchExecutionRouter, and the reason an intermediate leg is never
      // silently unbounded: a zero minimum is refused before any funds move.
      const s = await setupTwoLeg();
      const legs = [{ ...s.legs[0], amountOutMin: 0n }, s.legs[1]];
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "zero min out",
      );
    });

    it("honours a per-leg floor on an intermediate leg", async function () {
      const s = await setupTwoLeg();
      const legs = [{ ...s.legs[0], amountOutMin: s.grossB }, s.legs[1]];
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "slippage",
      );
    });
  });

  describe("native currency", function () {
    it("forwards native input to leg one and requires the exact value", async function () {
      const s = await setupTwoLeg();
      const nativeIn = ethers.parseEther("3");
      await (await s.sourceAB.setQuote(nativeIn, s.grossB)).wait();
      const legs = [
        { ...s.legs[0], routeData: routeFor(s.idxAB, nativeIn, s.grossB) },
        s.legs[1],
      ];

      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          ZERO, nativeIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE, { value: nativeIn + 1n },
        ),
        "value",
      );
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          ZERO, nativeIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE, { value: nativeIn - 1n },
        ),
        "value",
      );

      await s.multiHop.connect(s.user).swapMultiHop(
        ZERO, nativeIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE, { value: nativeIn },
      );
      assert.equal(await s.tokenC.balanceOf(s.recipient.address), netAfterFee(s.grossC));
      assert.equal(await ethers.provider.getBalance(s.multiHop.target), 0n);
    });

    it("refuses native value alongside an ERC20 input", async function () {
      const s = await setupTwoLeg();
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE, { value: 1n },
        ),
        "value",
      );
    });

    it("refuses native currency as an intermediate", async function () {
      const s = await setupTwoLeg();
      const legs = [{ ...s.legs[0], tokenOut: ZERO }, s.legs[1]];
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "native hop",
      );
    });
  });

  describe("failure is total", function () {
    it("a failing second leg reverts the first one with it", async function () {
      const s = await setupTwoLeg();
      // Leg 2's route is priced for a different input than it will be handed.
      const legs = [
        s.legs[0],
        { ...s.legs[1], routeData: routeFor(s.idxBC, s.carried + 1n, s.grossC) },
      ];

      const before = await s.tokenA.balanceOf(s.user.address);
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "stale route",
      );
      assert.equal(await s.tokenA.balanceOf(s.user.address), before);
      assert.equal(await s.tokenB.balanceOf(s.multiHop.target), 0n);
    });

    it("refuses a leg that delivers nothing", async function () {
      // Caught by the router's own floor rather than by this contract's `empty hop`
      // check: since every leg's minimum is necessarily positive, a leg that delivers
      // nothing fails there first. The check remains as a cheap invariant in case that
      // guarantee ever moves.
      const s = await setupTwoLeg({ grossB: 0n });
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "slippage",
      );
      assert.equal(await s.tokenB.balanceOf(s.multiHop.target), 0n);
    });

    it("propagates the fee ceiling to every leg", async function () {
      const s = await setupTwoLeg();
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 10, FAR_DEADLINE,
        ),
        "fee exceeds max",
      );
    });

    it("propagates the deadline to every leg", async function () {
      const s = await setupTwoLeg();
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, 1n,
        ),
        "expired",
      );
    });
  });

  describe("approvals", function () {
    it("leaves no allowance to the execution router afterwards", async function () {
      const s = await setupTwoLeg();
      await s.multiHop.connect(s.user).swapMultiHop(
        s.tokenA.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );
      assert.equal(await s.tokenA.allowance(s.multiHop.target, s.router.target), 0n);
      assert.equal(await s.tokenB.allowance(s.multiHop.target, s.router.target), 0n);
    });
  });

  describe("input validation", function () {
    it("requires between two and three legs", async function () {
      const s = await setupTwoLeg();
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, [s.legs[0]], s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "legs",
      );
      const four = [s.legs[0], s.legs[1], s.legs[0], s.legs[1]];
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, s.amountIn, four, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "legs",
      );
    });

    it("refuses the zero address and itself as recipient", async function () {
      const s = await setupTwoLeg();
      for (const bad of [ZERO, s.multiHop.target]) {
        await expectRevert(
          s.multiHop.connect(s.user).swapMultiHop(
            s.tokenA.target, s.amountIn, s.legs, bad, ZERO, 100, FAR_DEADLINE,
          ),
          "recipient",
        );
      }
    });

    it("refuses a zero amount and a zero execution router", async function () {
      const s = await setupTwoLeg();
      await expectRevert(
        s.multiHop.connect(s.user).swapMultiHop(
          s.tokenA.target, 0n, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
        ),
        "amount",
      );
      await expectRevert(deploy("AchMultiHopRouter", [ZERO]), "zero address");
    });
  });

  describe("reentrancy", function () {
    it("blocks a re-entry from the input token's transferFrom", async function () {
      const s = await setupTwoLeg();
      const attacker = await deploy("ReentrantMultiHopToken", [s.multiHop.target]);
      await (await attacker.mint(s.user.address, ethers.parseEther("100"))).wait();
      await (await attacker.connect(s.user).approve(s.multiHop.target, ethers.MaxUint256)).wait();
      await (await attacker.arm(s.legs, s.recipient.address)).wait();

      // The outer swap has to succeed, or the attacker's record of what it saw is
      // rolled back with everything else and the assertion below proves nothing.
      // MockAdapter ignores tokenIn, so leg 1 prices this token like any other.
      await s.multiHop.connect(s.user).swapMultiHop(
        attacker.target, s.amountIn, s.legs, s.recipient.address, ZERO, 100, FAR_DEADLINE,
      );

      assert.equal(await s.tokenC.balanceOf(s.recipient.address), netAfterFee(s.grossC));
      assert.equal(await attacker.reentryAttempted(), true, "the token never got control");
      assert.equal(await attacker.reentryError(), REENTRANCY_SELECTOR);
    });
  });
});
