const hre = require("hardhat");

/**
 * Measures AchExecutionRouter.swap gas against mock adapters.
 *
 * The mocks do almost no work, so what this isolates is the router's own overhead —
 * route decoding, registry validation, balance accounting and fee settlement — rather
 * than the cost of whatever pool a real adapter reaches. That is the part worth
 * optimising, and the part a regression would otherwise hide inside pool variance.
 */
const abi = hre.ethers.AbiCoder.defaultAbiCoder();
const ZERO = hre.ethers.ZeroAddress;
const FAR_DEADLINE = 9999999999n;

async function deploy(name, args = []) {
  const factory = await hre.ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

async function main() {
  const [owner, user] = await hre.ethers.getSigners();

  const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
  const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
  const feeController = await deploy("AchFeeController", [owner.address]);
  const vault = await deploy("AchVault");
  const quoteEngine = await deploy("AchQuoteEngine", [feeController.target]);
  const router = await deploy("AchExecutionRouter", [
    quoteEngine.target, vault.target, feeController.target,
  ]);
  await (await vault.setRouter(router.target)).wait();
  await (await quoteEngine.setRouter(router.target)).wait();

  const adapters = [];
  for (let i = 0; i < 3; i++) {
    const adapter = await deploy("MockAdapter", [tokenOut.target]);
    await (await quoteEngine.addAdapterWithMetadata(
      adapter.target, await adapter.protocolId(),
      hre.ethers.encodeBytes32String(`SRC_${i}`),
      hre.ethers.keccak256(hre.ethers.toUtf8Bytes(`DOMAIN_${i}`)),
      ZERO, ZERO, ZERO, ZERO,
    )).wait();
    adapters.push(adapter);
  }

  const amount = hre.ethers.parseEther("10");
  await (await tokenIn.mint(user.address, hre.ethers.parseEther("100000"))).wait();
  for (const adapter of adapters) {
    await (await tokenOut.mint(adapter.target, hre.ethers.parseEther("100000"))).wait();
  }
  await (await tokenIn.connect(user).approve(router.target, hre.ethers.MaxUint256)).wait();

  // MockAdapter.execute asserts its routeData matches the exact amount it is handed,
  // so each segment carries its own (amountIn, amountOut) and the split arithmetic
  // here has to mirror the router's: every segment takes bps/10000 except the last,
  // which takes the remainder.
  async function routeFor(count) {
    const share = Math.floor(10000 / count);
    const segments = [];
    let remaining = amount;
    for (let i = 0; i < count; i++) {
      const bps = i === count - 1 ? 10000 - share * (count - 1) : share;
      const segmentIn = i === count - 1 ? remaining : (amount * BigInt(bps)) / 10000n;
      remaining -= segmentIn;
      const segmentOut = segmentIn / 2n;
      await (await adapters[i].setQuote(segmentIn, segmentOut)).wait();
      segments.push([i, bps, abi.encode(["uint256", "uint256"], [segmentIn, segmentOut])]);
    }
    return abi.encode(["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], [segments]);
  }

  console.log(`Fee: ${await feeController.feeBps()} bps  (max ${await feeController.MAX_FEE_BPS()})\n`);
  console.log("segments   gas");

  const results = {};
  for (const count of [1, 2, 3]) {
    const routeData = await routeFor(count);
    // Warm the storage slots first so the number reflects a steady-state swap rather
    // than the one-off cost of first-touching the vault and recipient balances.
    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amount, 1n, user.address, ZERO, routeData, FAR_DEADLINE,
    )).wait();

    const tx = await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amount, 1n, user.address, ZERO, routeData, FAR_DEADLINE,
    );
    const receipt = await tx.wait();
    results[count] = receipt.gasUsed;
    console.log(`   ${count}      ${receipt.gasUsed}`);
  }

  console.log(`\nper extra segment: ${results[2] - results[1]} gas`);

  // Holder discounts add one staticcall per active tier to every swap. Measure it
  // directly, so switching the feature on is a known cost rather than a guess.
  const pass = await deploy("MockERC20", ["Fee Pass", "PASS", 18]);
  await (await pass.mint(user.address, 1n)).wait();
  const oneSegment = await routeFor(1);
  console.log("\ndiscount tiers   gas (1 segment)");
  for (const tiers of [1, 2, 4]) {
    const existing = Number(await feeController.discountTierCount());
    for (let i = existing; i < tiers; i++) {
      await (await feeController.addDiscountTier(pass.target, 0, 0, 1n, 5000)).wait();
    }
    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amount, 1n, user.address, ZERO, oneSegment, FAR_DEADLINE,
    )).wait();
    const tx = await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amount, 1n, user.address, ZERO, oneSegment, FAR_DEADLINE,
    );
    const receipt = await tx.wait();
    console.log(`      ${tiers}          ${receipt.gasUsed}  (+${receipt.gasUsed - results[1]} vs none)`);
  }
  return results;
}

main().catch((error) => { console.error(error); process.exitCode = 1; });
