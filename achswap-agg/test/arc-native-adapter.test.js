const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

/**
 * Tests for AchArcNativeUsdcAdapter.
 *
 * The adapter's whole job is arithmetic across a boundary that only exists on Arc, so
 * the interesting cases are the ones where the two representations could drift: dust
 * below a whole 6-decimal unit, a downstream that spends less than it was offered, and
 * a balance that was already sitting here when the call arrived. See MockArcUsdc for
 * how the dual-interface balance is reproduced.
 */

const SCALE = 10n ** 12n;
const FAR_DEADLINE = 9999999999n;
const REENTRANCY_SELECTOR = ethers.id("ReentrancyGuardReentrantCall()").slice(0, 10);

/** 6-decimal USDC as the 18-decimal native value that buys it. */
const native = (usdc6) => BigInt(usdc6) * SCALE;

async function deploy(name, args = []) {
  const factory = await ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

/**
 * Assert a call reverts for `expected`.
 *
 * The reason has to be read from `error.data` as well as the message. For several of
 * the mocks here Hardhat reports only "couldn't infer the reason" while the ABI-encoded
 * Error(string) sits in `data` intact — matching on the message alone turned a correct
 * revert into a test failure. Custom errors contribute their selector, which is how the
 * reentrancy guard is recognised.
 */
function revertText(error) {
  const parts = [String(error.message ?? "")];
  const data = error.data ?? error.error?.data;
  if (typeof data === "string" && data.startsWith("0x08c379a0")) {
    try {
      parts.push(ethers.AbiCoder.defaultAbiCoder().decode(["string"], "0x" + data.slice(10))[0]);
    } catch { /* not a string revert after all */ }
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

/** Native spent on gas, so a caller's balance delta can be read as a refund. */
async function gasCost(tx) {
  const receipt = await tx.wait();
  return receipt.gasUsed * receipt.gasPrice;
}

async function setup() {
  const [owner, user, recipient] = await ethers.getSigners();

  const usdc = await deploy("MockArcUsdc");
  const tokenOut = await deploy("MockERC20", ["Token Out", "OUT", 18]);
  const paired = await deploy("MockERC20", ["Paired", "PAIR", 18]);
  const lpToken = await deploy("MockERC20", ["LP", "LP", 18]);

  const v2Router = await deploy("MockV2LiquidityRouter");
  const v3Router = await deploy("MockV3ExactInputRouter");
  const positionManager = await deploy("MockPositionManager");
  const aggregator = await deploy("MockAggregatorRouter");
  await v2Router.setLpToken(lpToken.target);

  const adapter = await deploy("AchArcNativeUsdcAdapter", [
    usdc.target, v2Router.target, v3Router.target, positionManager.target, aggregator.target,
  ]);

  return { owner, user, recipient, usdc, tokenOut, paired, lpToken, v2Router, v3Router, positionManager, aggregator, adapter };
}

/** A V3 path: tokenIn | fee | tokenOut. */
function v3Path(tokenIn, fee, tokenOut) {
  return ethers.concat([tokenIn, ethers.toBeHex(fee, 3), tokenOut]);
}

describe("AchArcNativeUsdcAdapter", function () {
  describe("decimal conversion", function () {
    it("converts msg.value to whole 6-decimal units", async function () {
      const { user, usdc, tokenOut, adapter, v2Router } = await setup();
      const path = [usdc.target, tokenOut.target];

      await adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: native(1_500_000n) });

      // 1.5 USDC in, 1:1 rate out. The router received the 6-decimal figure.
      assert.equal(await usdc.balanceOf(v2Router.target), 1_500_000n);
      assert.equal(await tokenOut.balanceOf(user.address), 1_500_000n);
    });

    it("rejects a value carrying sub-unit dust rather than truncating it", async function () {
      const { user, usdc, tokenOut, adapter } = await setup();
      const path = [usdc.target, tokenOut.target];

      // One wei above a whole unit. Truncating would silently eat it.
      await expectRevert(
        adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: native(1_000_000n) + 1n }),
        "value",
      );
      // And one wei below.
      await expectRevert(
        adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: native(1_000_000n) - 1n }),
        "value",
      );
    });

    it("rejects a value smaller than one 6-decimal unit", async function () {
      const { user, usdc, tokenOut, adapter } = await setup();
      const path = [usdc.target, tokenOut.target];

      await expectRevert(
        adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: SCALE - 1n }),
        "value",
      );
      await expectRevert(
        adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: 0n }),
        "value",
      );
    });
  });

  describe("swaps", function () {
    it("V2: output reaches the named recipient, not the caller", async function () {
      const { user, recipient, usdc, tokenOut, adapter, v2Router } = await setup();
      const path = [usdc.target, tokenOut.target];

      await adapter.connect(user).swapV2(0, path, recipient.address, FAR_DEADLINE, { value: native(2_000_000n) });

      assert.equal(await tokenOut.balanceOf(recipient.address), 2_000_000n);
      assert.equal(await tokenOut.balanceOf(user.address), 0n);
      assert.equal(await v2Router.lastRecipient(), recipient.address);
    });

    it("V2: the caller's slippage minimum and deadline reach the router unchanged", async function () {
      const { user, usdc, tokenOut, adapter, v2Router } = await setup();
      const path = [usdc.target, tokenOut.target];
      await v2Router.setRateBps(9000); // 10% worse than quoted

      await expectRevert(
        adapter.connect(user).swapV2(1_000_000n, path, user.address, FAR_DEADLINE, { value: native(1_000_000n) }),
        "INSUFFICIENT_OUTPUT_AMOUNT",
      );

      const deadline = BigInt((await ethers.provider.getBlock("latest")).timestamp + 3600);
      await adapter.connect(user).swapV2(900_000n, path, user.address, deadline, { value: native(1_000_000n) });
      assert.equal(await v2Router.lastDeadline(), deadline);
    });

    it("V2: refuses a path that does not start at USDC", async function () {
      const { user, tokenOut, paired, adapter } = await setup();

      await expectRevert(
        adapter.connect(user).swapV2(0, [paired.target, tokenOut.target], user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        }),
        "path",
      );
    });

    it("V3: pays through exactInput with the caller's path and deadline", async function () {
      const { user, recipient, usdc, tokenOut, adapter, v3Router } = await setup();
      const path = v3Path(usdc.target, 3000, tokenOut.target);
      const deadline = BigInt((await ethers.provider.getBlock("latest")).timestamp + 600);

      const amountOut = await adapter
        .connect(user)
        .swapV3.staticCall(path, 0, recipient.address, deadline, { value: native(750_000n) });
      await adapter.connect(user).swapV3(path, 0, recipient.address, deadline, { value: native(750_000n) });

      assert.equal(amountOut, 750_000n);
      assert.equal(await tokenOut.balanceOf(recipient.address), 750_000n);
      assert.equal(await v3Router.lastPath(), path);
      assert.equal(await v3Router.lastDeadline(), deadline);
    });

    it("V3: refuses a path that does not start at USDC, and a truncated one", async function () {
      const { user, usdc, tokenOut, paired, adapter } = await setup();

      await expectRevert(
        adapter.connect(user).swapV3(v3Path(paired.target, 3000, tokenOut.target), 0, user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        }),
        "path",
      );
      await expectRevert(
        adapter.connect(user).swapV3(usdc.target, 0, user.address, FAR_DEADLINE, { value: native(1_000_000n) }),
        "path",
      );
    });

    it("aggregator: routes as an ERC20 input and passes the fee ceiling through", async function () {
      const { user, recipient, usdc, tokenOut, adapter, aggregator } = await setup();
      const routeData = "0xdeadbeef";

      await adapter
        .connect(user)
        .swapAggregator(tokenOut.target, 0, recipient.address, ethers.ZeroAddress, routeData, 7n, 30, FAR_DEADLINE, {
          value: native(1_000_000n),
        });

      // tokenIn is the ERC20, not address(0): a 6-decimal input frees the engine from
      // having to split on whole 1e12 boundaries.
      assert.equal(await aggregator.lastTokenIn(), usdc.target);
      assert.equal(await aggregator.lastRouteData(), routeData);
      assert.equal(await aggregator.lastSourceMask(), 7n);
      assert.equal(await aggregator.lastMaxFeeBps(), 30n);
      assert.equal(await aggregator.lastDeadline(), FAR_DEADLINE);
      assert.equal(await tokenOut.balanceOf(recipient.address), 1_000_000n);
    });
  });

  describe("liquidity", function () {
    it("V2: LP tokens are minted to the user and both sides are pulled", async function () {
      const { user, usdc, paired, lpToken, adapter, v2Router } = await setup();

      await paired.mint(user.address, ethers.parseEther("10"));
      await paired.connect(user).approve(adapter.target, ethers.parseEther("10"));

      await adapter
        .connect(user)
        .addLiquidityV2(paired.target, ethers.parseEther("4"), 0, 0, user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        });

      assert.equal(await usdc.balanceOf(v2Router.target), 1_000_000n);
      assert.equal(await paired.balanceOf(v2Router.target), ethers.parseEther("4"));
      assert.equal(await lpToken.balanceOf(user.address), ethers.parseEther("4") + 1_000_000n);
      assert.equal(await lpToken.balanceOf(adapter.target), 0n);
    });

    it("V2: refuses USDC as the paired token", async function () {
      const { user, usdc, adapter } = await setup();

      await expectRevert(
        adapter.connect(user).addLiquidityV2(usdc.target, 1n, 0, 0, user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        }),
        "token",
      );
    });

    it("V3: the position NFT is minted to the caller's recipient", async function () {
      const { user, recipient, usdc, paired, adapter, positionManager } = await setup();

      await paired.mint(user.address, ethers.parseEther("10"));
      await paired.connect(user).approve(adapter.target, ethers.parseEther("10"));

      const [token0, token1] =
        usdc.target.toLowerCase() < paired.target.toLowerCase()
          ? [usdc.target, paired.target]
          : [paired.target, usdc.target];
      const usdcIsToken0 = token0 === usdc.target;

      const params = {
        token0,
        token1,
        fee: 3000,
        tickLower: -60,
        tickUpper: 60,
        amount0Desired: usdcIsToken0 ? 1_000_000n : ethers.parseEther("2"),
        amount1Desired: usdcIsToken0 ? ethers.parseEther("2") : 1_000_000n,
        amount0Min: 0,
        amount1Min: 0,
        recipient: recipient.address,
        deadline: FAR_DEADLINE,
      };

      await adapter.connect(user).mintV3(params, { value: native(1_000_000n) });

      assert.equal(await positionManager.ownerOf(1n), recipient.address);
      // Ticks and fee tier are the caller's; the adapter reads neither.
      const seen = await positionManager.lastParams();
      assert.equal(seen.fee, 3000n);
      assert.equal(seen.tickLower, -60n);
      assert.equal(seen.tickUpper, 60n);
    });

    it("V3: refuses a pair with no USDC side, and one with USDC on both", async function () {
      const { user, recipient, usdc, paired, adapter } = await setup();
      const base = {
        fee: 3000, tickLower: -60, tickUpper: 60,
        amount0Desired: 1_000_000n, amount1Desired: 1_000_000n,
        amount0Min: 0, amount1Min: 0,
        recipient: recipient.address, deadline: FAR_DEADLINE,
      };

      await expectRevert(
        adapter.connect(user).mintV3({ ...base, token0: paired.target, token1: paired.target }, {
          value: native(1_000_000n),
        }),
        "usdc side",
      );
      await expectRevert(
        adapter.connect(user).mintV3({ ...base, token0: usdc.target, token1: usdc.target }, {
          value: native(1_000_000n),
        }),
        "usdc side",
      );
    });

    it("V3: refuses a USDC-side amount that disagrees with msg.value", async function () {
      const { user, recipient, usdc, paired, adapter } = await setup();
      const [token0, token1] =
        usdc.target.toLowerCase() < paired.target.toLowerCase()
          ? [usdc.target, paired.target]
          : [paired.target, usdc.target];
      const usdcIsToken0 = token0 === usdc.target;

      await expectRevert(
        adapter.connect(user).mintV3({
          token0, token1, fee: 3000, tickLower: -60, tickUpper: 60,
          // Claims 2 USDC of desired liquidity while sending 1 USDC of value.
          amount0Desired: usdcIsToken0 ? 2_000_000n : ethers.parseEther("2"),
          amount1Desired: usdcIsToken0 ? ethers.parseEther("2") : 2_000_000n,
          amount0Min: 0, amount1Min: 0,
          recipient: recipient.address, deadline: FAR_DEADLINE,
        }, { value: native(1_000_000n) }),
        "amount",
      );
    });
  });

  describe("refunds", function () {
    it("returns the unspent part of a swap as native value in the same transaction", async function () {
      const { user, usdc, tokenOut, adapter, v2Router } = await setup();
      const path = [usdc.target, tokenOut.target];
      await v2Router.setSpendBps(6000); // router takes 60%, 40% is change

      const before = await ethers.provider.getBalance(user.address);
      const tx = await adapter
        .connect(user)
        .swapV2(0, path, user.address, FAR_DEADLINE, { value: native(1_000_000n) });
      const after = await ethers.provider.getBalance(user.address);

      // Paid 1 USDC of value, 0.6 spent, so 0.4 comes back.
      const spent = before - after - (await gasCost(tx));
      assert.equal(spent, native(600_000n));
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
    });

    it("returns V2 add-liquidity change on both sides", async function () {
      const { user, usdc, paired, adapter, v2Router } = await setup();

      // A pool holding 1 PAIR against 1 USDC, so the ratio is 1e18 : 1e6.
      await v2Router.setReserves(ethers.parseEther("1"), 1_000_000n);

      await paired.mint(user.address, ethers.parseEther("10"));
      await paired.connect(user).approve(adapter.target, ethers.parseEther("10"));

      const before = await ethers.provider.getBalance(user.address);
      const tx = await adapter
        .connect(user)
        .addLiquidityV2(paired.target, ethers.parseEther("4"), 0, 0, user.address, FAR_DEADLINE, {
          value: native(4_000_000n),
        });
      const after = await ethers.provider.getBalance(user.address);

      // At that ratio 4 PAIR wants exactly 4 USDC, so this first add consumes both
      // sides whole and there is nothing to return.
      assert.equal(await paired.balanceOf(user.address), ethers.parseEther("6"));
      assert.equal(before - after - (await gasCost(tx)), native(4_000_000n));

      // Offering 3 USDC against 1 PAIR makes USDC the surplus side: 1 is used, 2 back.
      const before2 = await ethers.provider.getBalance(user.address);
      const tx2 = await adapter
        .connect(user)
        .addLiquidityV2(paired.target, ethers.parseEther("1"), 0, 0, user.address, FAR_DEADLINE, {
          value: native(3_000_000n),
        });
      const after2 = await ethers.provider.getBalance(user.address);

      assert.equal(before2 - after2 - (await gasCost(tx2)), native(1_000_000n));
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
      assert.equal(await paired.balanceOf(adapter.target), 0n);
    });

    it("returns V3 mint change on both sides", async function () {
      const { user, usdc, paired, adapter, positionManager } = await setup();
      await positionManager.setUseBps(2500); // three quarters comes back

      await paired.mint(user.address, ethers.parseEther("10"));
      await paired.connect(user).approve(adapter.target, ethers.parseEther("10"));

      const [token0, token1] =
        usdc.target.toLowerCase() < paired.target.toLowerCase()
          ? [usdc.target, paired.target]
          : [paired.target, usdc.target];
      const usdcIsToken0 = token0 === usdc.target;

      const before = await ethers.provider.getBalance(user.address);
      const tx = await adapter.connect(user).mintV3({
        token0, token1, fee: 3000, tickLower: -60, tickUpper: 60,
        amount0Desired: usdcIsToken0 ? 4_000_000n : ethers.parseEther("4"),
        amount1Desired: usdcIsToken0 ? ethers.parseEther("4") : 4_000_000n,
        amount0Min: 0, amount1Min: 0,
        recipient: user.address, deadline: FAR_DEADLINE,
      }, { value: native(4_000_000n) });
      const after = await ethers.provider.getBalance(user.address);

      assert.equal(before - after - (await gasCost(tx)), native(1_000_000n));
      assert.equal(await paired.balanceOf(user.address), ethers.parseEther("9"));
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
      assert.equal(await paired.balanceOf(adapter.target), 0n);
    });

    it("reverts when the caller cannot accept the refund", async function () {
      const { usdc, tokenOut, adapter, v2Router } = await setup();
      await v2Router.setSpendBps(5000);

      const refusing = await deploy("RefusingCaller", [adapter.target]);
      await expectRevert(
        refusing.swap([usdc.target, tokenOut.target], native(1_000_000n), { value: native(1_000_000n) }),
        "refund",
      );
    });
  });

  describe("approvals", function () {
    it("grants exactly the amount needed and clears it afterwards", async function () {
      const { user, usdc, tokenOut, paired, adapter, v2Router, v3Router, positionManager, aggregator } = await setup();
      const path = [usdc.target, tokenOut.target];

      await adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: native(1_000_000n) });
      assert.equal(await usdc.allowance(adapter.target, v2Router.target), 0n);

      await adapter
        .connect(user)
        .swapV3(v3Path(usdc.target, 3000, tokenOut.target), 0, user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        });
      assert.equal(await usdc.allowance(adapter.target, v3Router.target), 0n);

      await adapter
        .connect(user)
        .swapAggregator(tokenOut.target, 0, user.address, ethers.ZeroAddress, "0x", 1n, 30, FAR_DEADLINE, {
          value: native(1_000_000n),
        });
      assert.equal(await usdc.allowance(adapter.target, aggregator.target), 0n);

      await paired.mint(user.address, ethers.parseEther("10"));
      await paired.connect(user).approve(adapter.target, ethers.parseEther("10"));
      await adapter
        .connect(user)
        .addLiquidityV2(paired.target, ethers.parseEther("1"), 0, 0, user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        });
      assert.equal(await usdc.allowance(adapter.target, v2Router.target), 0n);
      assert.equal(await paired.allowance(adapter.target, v2Router.target), 0n);

      const [token0, token1] =
        usdc.target.toLowerCase() < paired.target.toLowerCase()
          ? [usdc.target, paired.target]
          : [paired.target, usdc.target];
      const usdcIsToken0 = token0 === usdc.target;
      await adapter.connect(user).mintV3({
        token0, token1, fee: 3000, tickLower: -60, tickUpper: 60,
        amount0Desired: usdcIsToken0 ? 1_000_000n : ethers.parseEther("1"),
        amount1Desired: usdcIsToken0 ? ethers.parseEther("1") : 1_000_000n,
        amount0Min: 0, amount1Min: 0,
        recipient: user.address, deadline: FAR_DEADLINE,
      }, { value: native(1_000_000n) });
      assert.equal(await usdc.allowance(adapter.target, positionManager.target), 0n);
      assert.equal(await paired.allowance(adapter.target, positionManager.target), 0n);
    });

    it("a router that tries to pull more than it was approved fails", async function () {
      const { user, usdc, tokenOut, adapter, v2Router } = await setup();
      const path = [usdc.target, tokenOut.target];
      await v2Router.setStealBps(1); // 0.01% more than the approval covers

      await expectRevert(
        adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: native(1_000_000n) }),
        "allowance",
      );
    });
  });

  describe("residual funds", function () {
    it("never spends a balance that was already here", async function () {
      const { owner, user, usdc, tokenOut, adapter, v2Router } = await setup();
      const path = [usdc.target, tokenOut.target];

      // Someone sends USDC to the adapter by mistake.
      await usdc.deal(owner.address, 5_000_000n);
      await usdc.connect(owner).transfer(adapter.target, 5_000_000n);
      assert.equal(await usdc.balanceOf(adapter.target), 5_000_000n);

      await adapter.connect(user).swapV2(0, path, user.address, FAR_DEADLINE, { value: native(1_000_000n) });

      // The swap sized itself on msg.value alone, and the stray balance is untouched.
      assert.equal(await usdc.balanceOf(v2Router.target), 1_000_000n);
      assert.equal(await tokenOut.balanceOf(user.address), 1_000_000n);
      assert.equal(await usdc.balanceOf(adapter.target), 5_000_000n);
    });

    it("never refunds a balance that was already here", async function () {
      const { owner, user, usdc, tokenOut, adapter, v2Router } = await setup();
      const path = [usdc.target, tokenOut.target];
      await v2Router.setSpendBps(5000);

      await usdc.deal(owner.address, 5_000_000n);
      await usdc.connect(owner).transfer(adapter.target, 5_000_000n);

      const before = await ethers.provider.getBalance(user.address);
      const tx = await adapter
        .connect(user)
        .swapV2(0, path, user.address, FAR_DEADLINE, { value: native(2_000_000n) });
      const after = await ethers.provider.getBalance(user.address);

      // Half of the caller's 2 USDC comes back — not a wei of the other 5.
      assert.equal(before - after - (await gasCost(tx)), native(1_000_000n));
      assert.equal(await usdc.balanceOf(adapter.target), 5_000_000n);
    });

    it("holds nothing after an ordinary swap", async function () {
      const { user, usdc, tokenOut, paired, adapter } = await setup();

      await adapter
        .connect(user)
        .swapV2(0, [usdc.target, tokenOut.target], user.address, FAR_DEADLINE, { value: native(1_000_000n) });

      assert.equal(await usdc.balanceOf(adapter.target), 0n);
      assert.equal(await tokenOut.balanceOf(adapter.target), 0n);
      assert.equal(await paired.balanceOf(adapter.target), 0n);
    });
  });

  describe("failed downstream calls", function () {
    it("propagates a V2 failure and leaves nothing behind", async function () {
      const { user, usdc, tokenOut, adapter, v2Router } = await setup();
      await v2Router.setShouldRevert(true);

      const before = await ethers.provider.getBalance(user.address);
      await expectRevert(
        adapter.connect(user).swapV2(0, [usdc.target, tokenOut.target], user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        }),
        "MockV2: forced failure",
      );
      const after = await ethers.provider.getBalance(user.address);

      // Only gas was spent; the value never left the caller.
      assert.ok(before - after < native(1_000n));
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
      assert.equal(await usdc.allowance(adapter.target, v2Router.target), 0n);
    });

    it("propagates a V3 failure", async function () {
      const { user, usdc, tokenOut, adapter, v3Router } = await setup();
      await v3Router.setShouldRevert(true);

      await expectRevert(
        adapter.connect(user).swapV3(v3Path(usdc.target, 3000, tokenOut.target), 0, user.address, FAR_DEADLINE, {
          value: native(1_000_000n),
        }),
        "MockV3: forced failure",
      );
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
    });

    it("propagates an aggregator failure", async function () {
      const { user, usdc, tokenOut, adapter, aggregator } = await setup();
      await aggregator.setShouldRevert(true);

      await expectRevert(
        adapter.connect(user).swapAggregator(
          tokenOut.target, 0, user.address, ethers.ZeroAddress, "0x", 1n, 30, FAR_DEADLINE,
          { value: native(1_000_000n) },
        ),
        "MockAgg: forced failure",
      );
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
    });

    it("propagates a mint failure and returns the paired token with it", async function () {
      const { user, usdc, paired, adapter, positionManager } = await setup();
      await positionManager.setShouldRevert(true);

      await paired.mint(user.address, ethers.parseEther("10"));
      await paired.connect(user).approve(adapter.target, ethers.parseEther("10"));

      const [token0, token1] =
        usdc.target.toLowerCase() < paired.target.toLowerCase()
          ? [usdc.target, paired.target]
          : [paired.target, usdc.target];
      const usdcIsToken0 = token0 === usdc.target;

      await expectRevert(
        adapter.connect(user).mintV3({
          token0, token1, fee: 3000, tickLower: -60, tickUpper: 60,
          amount0Desired: usdcIsToken0 ? 1_000_000n : ethers.parseEther("1"),
          amount1Desired: usdcIsToken0 ? ethers.parseEther("1") : 1_000_000n,
          amount0Min: 0, amount1Min: 0,
          recipient: user.address, deadline: FAR_DEADLINE,
        }, { value: native(1_000_000n) }),
        "MockNPM: forced failure",
      );

      // The pull is rolled back with everything else.
      assert.equal(await paired.balanceOf(user.address), ethers.parseEther("10"));
      assert.equal(await paired.balanceOf(adapter.target), 0n);
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
    });
  });

  describe("allowance ordering", function () {
    it("has no allowance outstanding once caller-supplied code runs", async function () {
      const { user, recipient, usdc, adapter, positionManager } = await setup();
      // A V3 mint takes what the tick range fits and leaves the rest, so both sides
      // have change and both refunds run. The paired token's own transfer is the
      // moment caller-chosen code gets control inside the adapter.
      await positionManager.setUseBps(4000);

      const watchful = await deploy("WatchfulToken");
      await watchful.watch(adapter.target, positionManager.target, usdc.target);
      await watchful.mint(user.address, ethers.parseEther("10"));
      await watchful.connect(user).approve(adapter.target, ethers.parseEther("10"));

      const [token0, token1] =
        usdc.target.toLowerCase() < watchful.target.toLowerCase()
          ? [usdc.target, watchful.target]
          : [watchful.target, usdc.target];
      const usdcIsToken0 = token0 === usdc.target;

      await adapter.connect(user).mintV3({
        token0, token1, fee: 3000, tickLower: -60, tickUpper: 60,
        amount0Desired: usdcIsToken0 ? 5_000_000n : ethers.parseEther("5"),
        amount1Desired: usdcIsToken0 ? ethers.parseEther("5") : 5_000_000n,
        amount0Min: 0, amount1Min: 0,
        recipient: recipient.address, deadline: FAR_DEADLINE,
      }, { value: native(5_000_000n) });

      assert.equal(await watchful.observed(), true, "the token never saw the refund");
      // Both partially used, so both would still be standing without the ordering.
      assert.equal(await watchful.usdcAllowanceSeen(), 0n);
      assert.equal(await watchful.selfAllowanceSeen(), 0n);
    });
  });

  describe("reentrancy", function () {
    it("blocks a re-entry from the refund callback", async function () {
      const { usdc, tokenOut, adapter, v2Router } = await setup();
      await v2Router.setSpendBps(5000);

      const attacker = await deploy("ReentrantCaller", [adapter.target]);
      await attacker.attack([usdc.target, tokenOut.target], native(1_000_000n), { value: native(2_000_000n) });

      assert.equal(await attacker.reentryAttempted(), true);
      assert.equal(await attacker.reentryError(), REENTRANCY_SELECTOR);
      // The outer swap still settled correctly.
      assert.equal(await tokenOut.balanceOf(attacker.target), 500_000n);
      assert.equal(await usdc.balanceOf(adapter.target), 0n);
    });
  });

  describe("recipients", function () {
    it("refuses the adapter itself and the zero address", async function () {
      const { user, usdc, tokenOut, adapter } = await setup();
      const path = [usdc.target, tokenOut.target];

      await expectRevert(
        adapter.connect(user).swapV2(0, path, adapter.target, FAR_DEADLINE, { value: native(1_000_000n) }),
        "recipient",
      );
      await expectRevert(
        adapter.connect(user).swapV2(0, path, ethers.ZeroAddress, FAR_DEADLINE, { value: native(1_000_000n) }),
        "recipient",
      );
    });
  });

  describe("configuration", function () {
    it("refuses a zero address for any target", async function () {
      const { usdc, v2Router, v3Router, positionManager, aggregator } = await setup();
      const targets = [usdc.target, v2Router.target, v3Router.target, positionManager.target, aggregator.target];

      for (let i = 0; i < targets.length; i++) {
        const args = [...targets];
        args[i] = ethers.ZeroAddress;
        await expectRevert(deploy("AchArcNativeUsdcAdapter", args), "zero address");
      }
    });
  });
});
