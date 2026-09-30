const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const FAR_DEADLINE = 9999999999n; // far-future swap deadline for tests

// Fee policy the contracts ship with: 0.30% base, 0.01% floor, 1% ceiling.
const BASE_FEE_BPS = 30n;
const MAX_FEE_BPS = 100n;
const MIN_FEE_BPS = 1n;

/**
 * Net output after the protocol fee, matching AchExecutionRouter's arithmetic.
 *
 * Expected amounts are derived from the gross rather than written as literals so
 * that changing the fee policy updates one constant instead of twenty assertions —
 * which is exactly what made the 5-to-30 bps change noisy the first time.
 */
function netAfterFee(gross, feeBps = BASE_FEE_BPS) {
  return gross - (gross * feeBps) / 10000n;
}

/** The protocol fee itself, for asserting what lands in the vault. */
function feeOf(gross, feeBps = BASE_FEE_BPS) {
  return (gross * feeBps) / 10000n;
}
let testAdapterNonce = 0;

async function deploy(name, args = []) {
  const factory = await ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

async function deployCore(feeRecipient) {
  const feeController = await deploy("AchFeeController", [feeRecipient]);
  const vault = await deploy("AchVault");
  const quoteEngine = await deploy("AchQuoteEngine", [feeController.target]);
  const router = await deploy("AchExecutionRouter", [
    quoteEngine.target,
    vault.target,
    feeController.target,
  ]);
  await (await vault.setRouter(router.target)).wait();
  await (await quoteEngine.setRouter(router.target)).wait();
  return { feeController, vault, quoteEngine, router };
}

async function registerTestAdapter(quoteEngine, adapter, liquidityDomain) {
  testAdapterNonce += 1;
  const sourceId = ethers.keccak256(ethers.toUtf8Bytes(`TEST_SOURCE_${testAdapterNonce}`));
  const domain = liquidityDomain || ethers.keccak256(ethers.toUtf8Bytes(`TEST_DOMAIN_${testAdapterNonce}`));
  const protocol = await adapter.protocolId();
  await (await quoteEngine.addAdapterWithMetadata(
    adapter.target, protocol, sourceId, domain, ZERO, ZERO, ZERO, ZERO,
  )).wait();
}

async function deployGasless(v2Router, v3Router, wusdc, permit2, router, v4Router, vault, v2Model = 0, v3Model = 0) {
  const gasless = await deploy("AchSwapGasless", [
    v2Router.target,
    v3Router.target,
    wusdc.target,
    permit2.target,
    router.target,
    v4Router.target,
    v2Model,
    v3Model,
  ]);
  await (await vault.setGaslessCollector(gasless.target)).wait();
  return gasless;
}

async function deployV4Gasless(wusdc, permit2, v4Router, feeRecipient) {
  const v2Router = await deploy("MockV2Router");
  const v3Router = await deploy("MockV3Router");
  const core = await deployCore(feeRecipient);
  const gasless = await deployGasless(
    v2Router, v3Router, wusdc, permit2, core.router, v4Router, core.vault,
  );
  return { gasless, ...core };
}

/**
 * Assert a call reverts with a message containing `expected`.
 *
 * The `assert.fail` for "did not revert" has to live outside the catch. Inside it,
 * its own AssertionError was caught by the very handler meant for the revert, and
 * its message — which quotes `expected` — always matched the regex. Every
 * expectRevert in this file passed whether or not the call actually reverted.
 */
async function expectRevert(promise, expected) {
  let reverted = false;
  try {
    await promise;
  } catch (error) {
    reverted = true;
    assert.match(String(error.message), new RegExp(expected));
  }
  if (!reverted) assert.fail(`Expected revert containing ${expected}, but the call succeeded`);
}

async function latestDeadline() {
  const block = await ethers.provider.getBlock("latest");
  return BigInt(block.timestamp + 3600);
}

async function setupRouter() {
  const [owner, user, relayer] = await ethers.getSigners();
  const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
  const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
  const wusdc = await deploy("MockWUSDC");
  const { feeController, vault, quoteEngine, router } = await deployCore(owner.address);

  const adapterA = await deploy("MockAdapter", [tokenOut.target]);
  const adapterB = await deploy("MockAdapter", [tokenOut.target]);
  await registerTestAdapter(quoteEngine, adapterA);
  await registerTestAdapter(quoteEngine, adapterB);

  return {
    owner, user, relayer, tokenIn, tokenOut, wusdc,
    feeController, vault, quoteEngine, router, adapterA, adapterB,
  };
}

function decodeSegments(routeData) {
  const [segments] = abi.decode(["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], routeData);
  return segments;
}

async function signAggregatorRequest(gasless, signer, request, permitNonce, permitDeadline) {
  const network = await ethers.provider.getNetwork();
  const routeHash = ethers.keccak256(request.routeData);
  return signer.signTypedData(
    {
      name: "AchSwapGasless",
      version: "2",
      chainId: network.chainId,
      verifyingContract: gasless.target,
    },
    {
      AggregatorRequest: [
        { name: "user", type: "address" },
        { name: "tokenIn", type: "address" },
        { name: "tokenOut", type: "address" },
        { name: "amountIn", type: "uint256" },
        { name: "amountOutMin", type: "uint256" },
        { name: "maxFeeBps", type: "uint16" },
        { name: "recipient", type: "address" },
        { name: "referrer", type: "address" },
        { name: "deadline", type: "uint256" },
        { name: "nonce", type: "uint256" },
        { name: "routeHash", type: "bytes32" },
        { name: "permitNonce", type: "uint256" },
        { name: "permitDeadline", type: "uint256" },
      ],
    },
    {
      user: request.user,
      tokenIn: request.tokenIn,
      tokenOut: request.tokenOut,
      amountIn: request.amountIn,
      amountOutMin: request.amountOutMin,
      maxFeeBps: request.maxFeeBps,
      recipient: request.recipient,
      referrer: request.referrer,
      deadline: request.deadline,
      nonce: request.nonce,
      routeHash,
      permitNonce,
      permitDeadline,
    },
  );
}

async function signV4Request(gasless, signer, request, permitNonce, permitDeadline) {
  const network = await ethers.provider.getNetwork();
  const poolKeyTypehash = ethers.keccak256(
    ethers.toUtf8Bytes("V4PoolKey(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)"),
  );
  const poolKeyHash = ethers.keccak256(abi.encode(
    ["bytes32", "address", "address", "uint24", "int24", "address"],
    [
      poolKeyTypehash,
      request.params.key.currency0,
      request.params.key.currency1,
      request.params.key.fee,
      request.params.key.tickSpacing,
      request.params.key.hooks,
    ],
  ));

  return signer.signTypedData(
    {
      name: "AchSwapGasless",
      version: "2",
      chainId: network.chainId,
      verifyingContract: gasless.target,
    },
    {
      V4Request: [
        { name: "user", type: "address" },
        { name: "nonce", type: "uint256" },
        { name: "maxFeeBps", type: "uint16" },
        { name: "poolKeyHash", type: "bytes32" },
        { name: "zeroForOne", type: "bool" },
        { name: "amountIn", type: "uint128" },
        { name: "amountOutMinimum", type: "uint128" },
        { name: "sqrtPriceLimitX96", type: "uint160" },
        { name: "recipient", type: "address" },
        { name: "deadline", type: "uint256" },
        { name: "hookDataHash", type: "bytes32" },
        { name: "permitNonce", type: "uint256" },
        { name: "permitDeadline", type: "uint256" },
      ],
    },
    {
      user: request.user,
      nonce: request.nonce,
      maxFeeBps: request.maxFeeBps,
      poolKeyHash,
      zeroForOne: request.params.zeroForOne,
      amountIn: request.params.amountIn,
      amountOutMinimum: request.params.amountOutMinimum,
      sqrtPriceLimitX96: request.params.sqrtPriceLimitX96,
      recipient: request.params.recipient,
      deadline: request.params.deadline,
      hookDataHash: ethers.keccak256(request.params.hookData),
      permitNonce,
      permitDeadline,
    },
  );
}

async function signSignedExecution(gasless, signer, request, permitNonce, permitDeadline) {
  const network = await ethers.provider.getNetwork();
  return signer.signTypedData(
    {
      name: "AchSwapGasless",
      version: "2",
      chainId: network.chainId,
      verifyingContract: gasless.target,
    },
    {
      SignedExecution: [
        { name: "kind", type: "uint8" },
        { name: "user", type: "address" },
        { name: "tokenIn", type: "address" },
        { name: "tokenOut", type: "address" },
        { name: "amountIn", type: "uint256" },
        { name: "amountOutMin", type: "uint256" },
        { name: "maxFeeBps", type: "uint16" },
        { name: "recipient", type: "address" },
        { name: "referrer", type: "address" },
        { name: "deadline", type: "uint256" },
        { name: "nonce", type: "uint256" },
        { name: "sourceMask", type: "uint256" },
        { name: "dataHash", type: "bytes32" },
        { name: "permitNonce", type: "uint256" },
        { name: "permitDeadline", type: "uint256" },
      ],
    },
    {
      kind: request.kind,
      user: request.user,
      tokenIn: request.tokenIn,
      tokenOut: request.tokenOut,
      amountIn: request.amountIn,
      amountOutMin: request.amountOutMin,
      maxFeeBps: request.maxFeeBps,
      recipient: request.recipient,
      referrer: request.referrer,
      deadline: request.deadline,
      nonce: request.nonce,
      sourceMask: request.sourceMask,
      dataHash: ethers.keccak256(request.data),
      permitNonce,
      permitDeadline,
    },
  );
}

describe("AchSwap aggregator", function () {
  it("charges holders a discounted fee and everyone else the base fee", async function () {
    const [owner, treasury, holder, plain] = await ethers.getSigners();
    const feeController = await deploy("AchFeeController", [treasury.address]);
    const pass = await deploy("MockERC20", ["Fee Pass", "PASS", 18]);

    // No tiers configured: everyone pays the base fee and nothing is read on chain.
    assert.equal(await feeController.feeBpsFor(holder.address), BASE_FEE_BPS);
    assert.equal(await feeController.discountTierCount(), 0n);

    // 6666 bps off 30 bps lands on 10 bps — the "0.3% for everyone, 0.1% for holders"
    // case, expressed as a proportion so it keeps tracking a base-fee change. The
    // arithmetic truncates, so 6667 would give 9 bps: check the resulting figure
    // rather than assuming the discount rounds the friendly way.
    await (await feeController.addDiscountTier(pass.target, 0, 0, 1n, 6666)).wait();
    await (await pass.mint(holder.address, 1n)).wait();

    assert.equal(await feeController.feeBpsFor(holder.address), 10n);
    assert.equal(await feeController.feeBpsFor(plain.address), BASE_FEE_BPS);

    // Half off is 15 bps, and only the best matching tier applies rather than stacking.
    const secondPass = await deploy("MockERC20", ["Other Pass", "PASS2", 18]);
    await (await feeController.addDiscountTier(secondPass.target, 0, 0, 1n, 5000)).wait();
    await (await secondPass.mint(holder.address, 1n)).wait();
    assert.equal(await feeController.feeBpsFor(holder.address), 10n);

    const [applies, index, discountBps, effective] = await feeController.bestDiscountFor(holder.address);
    assert.equal(applies, true);
    assert.equal(index, 0n);
    assert.equal(discountBps, 6666n);
    assert.equal(effective, 10n);

    // Below the threshold is not a holder.
    await (await feeController.setDiscountTier(0, 5n, 6666, true)).wait();
    assert.equal(await feeController.feeBpsFor(holder.address), 15n);

    // Switched off, the tier stops applying without being removed.
    await (await feeController.setDiscountTier(1, 1n, 5000, false)).wait();
    assert.equal(await feeController.feeBpsFor(holder.address), BASE_FEE_BPS);

    // A full waiver still cannot go below the floor.
    await (await feeController.setDiscountTier(1, 1n, 10000, true)).wait();
    assert.equal(await feeController.feeBpsFor(holder.address), MIN_FEE_BPS);

    await expectRevert(feeController.addDiscountTier(pass.target, 0, 0, 0n, 5000), "min balance");
    await expectRevert(feeController.addDiscountTier(pass.target, 0, 0, 1n, 10001), "discount");
    await expectRevert(feeController.addDiscountTier(pass.target, 2, 0, 1n, 5000), "kind");
    await expectRevert(feeController.connect(plain).addDiscountTier(pass.target, 0, 0, 1n, 5000), "not owner");

    await (await feeController.removeDiscountTier(1)).wait();
    await (await feeController.removeDiscountTier(0)).wait();
    assert.equal(await feeController.discountTierCount(), 0n);
    assert.equal(await feeController.feeBpsFor(holder.address), BASE_FEE_BPS);
  });

  it("applies a holder discount to the fee actually charged on a swap", async function () {
    const { owner, user, tokenIn, tokenOut, vault, feeController, quoteEngine, router, adapterA } =
      await setupRouter();
    const pass = await deploy("MockERC20", ["Fee Pass", "PASS", 18]);

    await (await adapterA.setQuote(10000n, 20000n)).wait();
    await (await tokenIn.mint(user.address, 20000n)).wait();
    await (await tokenOut.mint(adapterA.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(router.target, 20000n)).wait();
    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, 1n, 1,
    );

    // Half off, so a holder is charged 15 bps where everyone else pays 30.
    await (await feeController.addDiscountTier(pass.target, 0, 0, 1n, 5000)).wait();
    await (await pass.mint(user.address, 1n)).wait();

    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, 10000n, netAfterFee(20000n, BASE_FEE_BPS / 2n),
      user.address, ZERO, routeData, FAR_DEADLINE,
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(20000n, BASE_FEE_BPS / 2n));
    assert.equal(
      await vault.feeBalance(tokenOut.target, owner.address),
      feeOf(20000n, BASE_FEE_BPS / 2n),
    );
  });

  it("starts at 30 bps, bounds fees to 1-100 bps, and timelocks increases", async function () {
    const [owner, treasury, nextTreasury, stranger] = await ethers.getSigners();
    const feeController = await deploy("AchFeeController", [treasury.address]);

    assert.equal(await feeController.feeBps(), BASE_FEE_BPS);
    assert.equal(await feeController.MAX_FEE_BPS(), MAX_FEE_BPS);
    assert.equal(await feeController.MIN_FEE_BPS(), MIN_FEE_BPS);
    assert.equal(await feeController.feeRecipient(), treasury.address);

    await expectRevert(feeController.scheduleFeeIncrease(Number(MAX_FEE_BPS) + 1), "fee too high");
    await (await feeController.scheduleFeeIncrease(Number(MAX_FEE_BPS))).wait();
    await expectRevert(feeController.connect(stranger).executeFeeIncrease(), "fee timelocked");

    await ethers.provider.send("evm_increaseTime", [2 * 24 * 60 * 60]);
    await ethers.provider.send("evm_mine", []);
    await (await feeController.connect(stranger).executeFeeIncrease()).wait();
    assert.equal(await feeController.feeBps(), MAX_FEE_BPS);

    // The floor is enforced on the base fee too, so no owner action can reach zero.
    await expectRevert(feeController.decreaseFee(0), "fee too low");
    await (await feeController.decreaseFee(Number(MIN_FEE_BPS))).wait();
    assert.equal(await feeController.feeBps(), MIN_FEE_BPS);

    await (await feeController.scheduleFeeIncrease(Number(BASE_FEE_BPS))).wait();
    await ethers.provider.send("evm_increaseTime", [2 * 24 * 60 * 60]);
    await ethers.provider.send("evm_mine", []);
    await (await feeController.executeFeeIncrease()).wait();
    assert.equal(await feeController.feeBps(), BASE_FEE_BPS);

    await (await feeController.transferFeeRecipient(nextTreasury.address)).wait();
    await expectRevert(feeController.connect(stranger).acceptFeeRecipient(), "revert");
    await (await feeController.connect(nextTreasury).acceptFeeRecipient()).wait();
    assert.equal(await feeController.feeRecipient(), nextTreasury.address);
    assert.equal(await feeController.owner(), owner.address);
  });

  it("does not quote or execute splits across the same liquidity domain", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine, router } = await deployCore(owner.address);
    const adapterA = await deploy("MockAdapter", [tokenOut.target]);
    const adapterB = await deploy("MockAdapter", [tokenOut.target]);
    const sharedDomain = ethers.id("SHARED_FACTORY");

    await (await quoteEngine.addAdapterWithMetadata(
      adapterA.target, 1, ethers.id("SOURCE_A"), sharedDomain, ZERO, ZERO, ZERO, ZERO,
    )).wait();
    await (await quoteEngine.addAdapterWithMetadata(
      adapterB.target, 1, ethers.id("SOURCE_B"), sharedDomain, ZERO, ZERO, ZERO, ZERO,
    )).wait();

    for (const adapter of [adapterA, adapterB]) {
      await (await adapter.setQuote(10000n, 10000n)).wait();
      await (await adapter.setQuote(5000n, 6000n)).wait();
      await (await tokenOut.mint(adapter.target, 100000n)).wait();
    }

    const [bestOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, 3n, 2,
    );
    assert.equal(bestOut, 10000n);
    assert.equal(decodeSegments(routeData).length, 1);

    const [, dataA] = await adapterA.quote.staticCall(tokenIn.target, tokenOut.target, 5000n);
    const [, dataB] = await adapterB.quote.staticCall(tokenIn.target, tokenOut.target, 5000n);
    const maliciousRoute = abi.encode(
      ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"],
      [[
        { adapterIdx: 0, bps: 5000, data: dataA },
        { adapterIdx: 1, bps: 5000, data: dataB },
      ]],
    );

    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    await expectRevert(
      router.connect(user).swap(
        tokenIn.target, tokenOut.target, 10000n, 1n,
        user.address, ZERO, maliciousRoute, FAR_DEADLINE,
      ),
      "duplicate liquidity",
    );
    assert.equal(await tokenIn.balanceOf(user.address), 10000n);
  });

  it("quotes best split using split-specific route data", async function () {
    const { tokenIn, tokenOut, quoteEngine, adapterA, adapterB } = await setupRouter();

    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await adapterB.setQuote(10000n, 9000n)).wait();
    await (await adapterA.setQuote(5000n, 6000n)).wait();
    await (await adapterB.setQuote(5000n, 6000n)).wait();

    const [bestOut, routeData] = await quoteEngine.quote.staticCall(tokenIn.target, tokenOut.target, 10000n);
    assert.equal(bestOut, 12000n);

    const segments = decodeSegments(routeData);
    assert.equal(segments.length, 2);
    assert.equal(Number(segments[0].bps), 5000);
    assert.equal(Number(segments[1].bps), 5000);

    const [seg0AmountIn] = abi.decode(["uint256", "uint256"], segments[0].data);
    const [seg1AmountIn] = abi.decode(["uint256", "uint256"], segments[1].data);
    assert.equal(seg0AmountIn, 5000n);
    assert.equal(seg1AmountIn, 5000n);
  });

  it("honors adapter masks in quotes", async function () {
    const { tokenIn, tokenOut, quoteEngine, adapterA, adapterB } = await setupRouter();

    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await adapterB.setQuote(10000n, 15000n)).wait();

    const [maskedAOut] = await quoteEngine.quoteWithOptions.staticCall(tokenIn.target, tokenOut.target, 10000n, 1n, 1);
    const [maskedBOut] = await quoteEngine.quoteWithOptions.staticCall(tokenIn.target, tokenOut.target, 10000n, 2n, 1);
    assert.equal(maskedAOut, 10000n);
    assert.equal(maskedBOut, 15000n);
  });

  it("still splits when far more than eight sources are active", async function () {
    const [owner] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { quoteEngine } = await deployCore(owner.address);

    // Registering liquidity used to make routing worse: above eight sources the
    // search gave up on splitting entirely, because it was cubic in sources and
    // could not afford to run. Discovery is one quote per source now, so the twelfth
    // source costs one more call and the split search still happens.
    for (let i = 0; i < 12; i++) {
      const adapter = await deploy("MockCurveAdapter", [tokenOut.target]);
      // Twelve pools of descending depth, all at the same fee.
      await (await adapter.setPool(2_000_000n - BigInt(i) * 120_000n, 2_000_000n, 30n)).wait();
      await registerTestAdapter(quoteEngine, adapter);
    }

    const [bestOut, routeData] = await quoteEngine.quote.staticCall(
      tokenIn.target, tokenOut.target, 200_000n,
    );
    const segments = decodeSegments(routeData);
    assert.ok(segments.length > 1, `expected a split across twelve sources, got ${segments.length}`);

    // A wide mask is no longer refused for split quoting.
    const [maskedOut] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 200_000n, 4095n, 2,
    );
    assert.ok(maskedOut > 0n);

    // Splitting across the deepest pools must beat sending everything to one of them.
    const [singleOut] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 200_000n, 4095n, 1,
    );
    assert.ok(bestOut > singleOut, `split ${bestOut} should beat single ${singleOut}`);
  });

  it("lets direct callers bind swaps to a maximum protocol fee", async function () {
    const { owner, user, tokenIn, tokenOut, vault, quoteEngine, router, adapterA } = await setupRouter();
    await (await adapterA.setQuote(10000n, 20000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(adapterA.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, 1n, 1,
    );

    await expectRevert(
      router.connect(user).swapWithSourceMaskAndMaxFee(
        tokenIn.target, tokenOut.target, 10000n, netAfterFee(20000n), user.address, ZERO,
        routeData, 1n, Number(BASE_FEE_BPS) - 1, FAR_DEADLINE,
      ),
      "fee exceeds max",
    );
    assert.equal(await tokenIn.balanceOf(user.address), 10000n);

    await (await router.connect(user).swapWithSourceMaskAndMaxFee(
      tokenIn.target, tokenOut.target, 10000n, netAfterFee(20000n), user.address, ZERO,
      routeData, 1n, Number(BASE_FEE_BPS), FAR_DEADLINE,
    )).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(20000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(20000n));
  });

  it("V2 adapter quotes configurable multihop paths", async function () {
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const hop1 = await deploy("MockERC20", ["Hop 1", "H1", 18]);
    const hop2 = await deploy("MockERC20", ["Hop 2", "H2", 18]);
    const wusdc = await deploy("MockWUSDC");
    const v2Router = await deploy("MockV2Router");
    const v2Factory = await deploy("MockV2Factory");
    const adapter = await deploy("AchV2Adapter", [v2Router.target, v2Factory.target, wusdc.target]);

    await (await adapter.addIntermediate(hop1.target)).wait();
    await (await adapter.addIntermediate(hop2.target)).wait();
    await (await adapter.setMaxHops(3)).wait();

    const pair = "0x0000000000000000000000000000000000000001";
    await (await v2Factory.setPair(tokenIn.target, tokenOut.target, pair)).wait();
    await (await v2Factory.setPair(tokenIn.target, hop1.target, pair)).wait();
    await (await v2Factory.setPair(hop1.target, tokenOut.target, pair)).wait();
    await (await v2Factory.setPair(hop1.target, hop2.target, pair)).wait();
    await (await v2Factory.setPair(hop2.target, tokenOut.target, pair)).wait();

    await (await v2Router.setQuote([tokenIn.target, tokenOut.target], 10000n, 9000n)).wait();
    await (await v2Router.setQuote([tokenIn.target, hop1.target, tokenOut.target], 10000n, 11000n)).wait();
    await (await v2Router.setQuote([tokenIn.target, hop1.target, hop2.target, tokenOut.target], 10000n, 20000n)).wait();

    const [bestOut, routeData] = await adapter.quote.staticCall(tokenIn.target, tokenOut.target, 10000n);
    assert.equal(bestOut, 20000n);
    const [path] = abi.decode(["address[]"], routeData);
    assert.deepEqual(Array.from(path), [tokenIn.target, hop1.target, hop2.target, tokenOut.target]);
  });

  it("executes routers that only expose the standard V2 swap method", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wrapped = await deploy("MockWUSDC");
    const dex = await deploy("MockV2Router");
    const factory = await deploy("MockV2Factory");
    const adapter = await deploy("AchV2StandardAdapter", [dex.target, factory.target, wrapped.target]);
    const { quoteEngine, router } = await deployCore(owner.address);

    await (await adapter.setExecutor(router.target)).wait();
    await registerTestAdapter(quoteEngine, adapter);
    assert.equal(await adapter.supportsFeeOnTransferInput(), false);

    const pair = "0x0000000000000000000000000000000000000001";
    const path = [tokenIn.target, tokenOut.target];
    await (await factory.setPair(tokenIn.target, tokenOut.target, pair)).wait();
    await (await dex.setQuote(path, 10000n, 20000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(dex.target, 100000n)).wait();

    const [grossOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, 1n, 1,
    );
    assert.equal(grossOut, 20000n);
    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, 10000n, netAfterFee(20000n),
      user.address, ZERO, routeData, FAR_DEADLINE,
    )).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(20000n));
  });

  it("quotes and executes Uniswap SwapRouter02 calldata without deadline fields", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wrapped = await deploy("MockWUSDC");
    const dex = await deploy("MockV3Router02");
    const factory = await deploy("MockV3Factory");
    const quoter = await deploy("MockQuoterV2");
    const adapter = await deploy("AchV3Router02Adapter", [
      dex.target, factory.target, quoter.target, wrapped.target,
    ]);
    const { quoteEngine, router } = await deployCore(owner.address);

    await (await adapter.setExecutor(router.target)).wait();
    await registerTestAdapter(quoteEngine, adapter);
    await (await factory.setPool(
      tokenIn.target, tokenOut.target, 3000,
      "0x0000000000000000000000000000000000000001",
    )).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(dex.target, 100000n)).wait();

    const [grossOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, 1n, 1,
    );
    assert.equal(grossOut, 20000n);
    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, 10000n, netAfterFee(20000n),
      user.address, ZERO, routeData, FAR_DEADLINE,
    )).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(20000n));
  });

  it("quotes and executes a deadline-bearing V3 router with the original Quoter ABI", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wrapped = await deploy("MockWUSDC");
    const dex = await deploy("MockV3Router");
    const factory = await deploy("MockV3Factory");
    const quoter = await deploy("MockQuoterV1");
    const adapter = await deploy("AchV3LegacyQuoterAdapter", [
      dex.target, factory.target, quoter.target, wrapped.target,
    ]);
    const { quoteEngine, router } = await deployCore(owner.address);

    assert.equal(await adapter.routerModel(), 1n);
    assert.equal(await adapter.quoterModel(), 1n);
    await (await adapter.setExecutor(router.target)).wait();
    await registerTestAdapter(quoteEngine, adapter);
    await (await factory.setPool(
      tokenIn.target, tokenOut.target, 3000,
      "0x0000000000000000000000000000000000000001",
    )).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(dex.target, 100000n)).wait();

    const [grossOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, 1n, 1,
    );
    assert.equal(grossOut, 20000n);
    assert.equal(
      await adapter.quoteOnPath.staticCall(tokenIn.target, tokenOut.target, 5000n,
        ethers.AbiCoder.defaultAbiCoder().decode(
          ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], routeData,
        )[0][0].data),
      10000n,
    );
    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    await (await router.connect(user).swap(
      tokenIn.target, tokenOut.target, 10000n, netAfterFee(20000n),
      user.address, ZERO, routeData, FAR_DEADLINE,
    )).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(20000n));
  });

  it("executes V2 aggregator routes with fee-on-transfer input tokens", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockFeeOnTransferERC20", ["Tax Token", "TAX", 18, 1000]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const v2Router = await deploy("MockV2Router");
    const v2Factory = await deploy("MockV2Factory");
    const v2Adapter = await deploy("AchV2Adapter", [v2Router.target, v2Factory.target, wusdc.target]);
    const { vault, quoteEngine, router } = await deployCore(owner.address);
    await (await v2Adapter.setExecutor(router.target)).wait();
    await (await quoteEngine.addAdapterWithMetadata(
      v2Adapter.target,
      1,
      ethers.id("V2"),
      ethers.id("V2_FACTORY_DOMAIN"),
      v2Router.target,
      v2Factory.target,
      ZERO,
      wusdc.target,
    )).wait();

    const pair = "0x0000000000000000000000000000000000000001";
    await (await v2Factory.setPair(tokenIn.target, tokenOut.target, pair)).wait();
    await (await v2Router.setQuote([tokenIn.target, tokenOut.target], 10000n, 20000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(v2Router.target, 100000n)).wait();

    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(tokenIn.target, tokenOut.target, 10000n, 1n, 1);
    assert.equal(await quoteEngine.feeOnTransferAdapterMask(), 1n);
    const [taxGross, taxNet] = await quoteEngine.quoteFeeOnTransferWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, ethers.MaxUint256, 1,
    );
    assert.equal(taxGross, 20000n);
    assert.equal(taxNet, netAfterFee(20000n));

    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    await (await router.connect(user).swapWithSourceMask(
      tokenIn.target,
      tokenOut.target,
      10000n,
      14000n,
      user.address,
      ZERO,
      routeData,
      1n,
      FAR_DEADLINE,
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(14580n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(14580n));
  });

  it("enforces minimum output and vault liabilities using actual taxed-token receipts", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockFeeOnTransferERC20", ["Tax Output", "TOUT", 18, 1000]);
    const { vault, quoteEngine, router } = await deployCore(owner.address);
    const adapter = await deploy("MockAdapter", [tokenOut.target]);
    await registerTestAdapter(quoteEngine, adapter);
    await (await adapter.setQuote(10000n, 20000n)).wait();
    await (await tokenIn.mint(user.address, 20000n)).wait();
    await (await tokenOut.mint(adapter.target, 100000n)).wait();

    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      tokenIn.target, tokenOut.target, 10000n, 1n, 1,
    );
    await (await tokenIn.connect(user).approve(router.target, 20000n)).wait();

    // Nominal net is 17,982, but the taxed transfer delivers only 16,184.
    await expectRevert(
      router.connect(user).swapWithSourceMask(
        tokenIn.target, tokenOut.target, 10000n, netAfterFee(16200n) + 1n, user.address, ZERO,
        routeData, 1n, FAR_DEADLINE,
      ),
      "slippage",
    );

    await (await router.connect(user).swapWithSourceMask(
      tokenIn.target, tokenOut.target, 10000n, netAfterFee(16200n), user.address, ZERO,
      routeData, 1n, FAR_DEADLINE,
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(16200n));
    // With a taxed output token the vault receives less than the nominal fee, so the
    // property worth asserting is that it never credits more than it actually holds.
    const vaultHeld = await tokenOut.balanceOf(vault.target);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), vaultHeld);
    assert.ok(vaultHeld > 0n, "a fee was charged");
  });

  it("normalizes native input independently for routers with different wrappers", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wrapperA = await deploy("MockWUSDC");
    const wrapperB = await deploy("MockWUSDC");
    const dexA = await deploy("MockV2Router");
    const dexB = await deploy("MockV2Router");
    const factoryA = await deploy("MockV2Factory");
    const factoryB = await deploy("MockV2Factory");
    const adapterA = await deploy("AchV2Adapter", [dexA.target, factoryA.target, wrapperA.target]);
    const adapterB = await deploy("AchV2Adapter", [dexB.target, factoryB.target, wrapperB.target]);
    const { vault, quoteEngine, router } = await deployCore(owner.address);
    await (await adapterA.setExecutor(router.target)).wait();
    await (await adapterB.setExecutor(router.target)).wait();
    await registerTestAdapter(quoteEngine, adapterA);
    await registerTestAdapter(quoteEngine, adapterB);

    const pair = "0x0000000000000000000000000000000000000001";
    await (await factoryA.setPair(wrapperA.target, tokenOut.target, pair)).wait();
    await (await factoryB.setPair(wrapperB.target, tokenOut.target, pair)).wait();
    await (await dexA.setQuote([wrapperA.target, tokenOut.target], 10000n, 10000n)).wait();
    await (await dexB.setQuote([wrapperB.target, tokenOut.target], 10000n, 9000n)).wait();
    await (await dexA.setQuote([wrapperA.target, tokenOut.target], 5000n, 6000n)).wait();
    await (await dexB.setQuote([wrapperB.target, tokenOut.target], 5000n, 6000n)).wait();
    await (await dexA.setRateBps(12000)).wait();
    await (await dexB.setRateBps(12000)).wait();
    await (await tokenOut.mint(dexA.target, 100000n)).wait();
    await (await tokenOut.mint(dexB.target, 100000n)).wait();

    const [grossOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(
      ZERO, tokenOut.target, 10000n, 3n, 2,
    );
    assert.equal(grossOut, 12000n);
    await (await router.connect(user).swapWithSourceMask(
      ZERO, tokenOut.target, 10000n, netAfterFee(12000n), user.address, ZERO,
      routeData, 3n, FAR_DEADLINE, { value: 10000n },
    )).wait();

    assert.equal(await wrapperA.balanceOf(dexA.target), 5000n);
    assert.equal(await wrapperB.balanceOf(dexB.target), 5000n);
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(12000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(12000n));
  });

  it("quotes Arc canonical-native adapters with exact 18-to-6 decimal conversion", async function () {
    const canonicalUsdc = await deploy("MockERC20", ["Arc USDC", "USDC", 6]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const dex = await deploy("MockV2Router");
    const factory = await deploy("MockV2Factory");
    const adapter = await deploy("AchV2NativeTokenAdapter", [
      dex.target, factory.target, canonicalUsdc.target, 1000000000000n,
    ]);
    const pair = "0x0000000000000000000000000000000000000001";
    await (await factory.setPair(canonicalUsdc.target, tokenOut.target, pair)).wait();
    await (await dex.setQuote([canonicalUsdc.target, tokenOut.target], 2000000n, 4000000n)).wait();
    await (await dex.setQuote([tokenOut.target, canonicalUsdc.target], 4000000n, 1500000n)).wait();

    const [nativeMode, asset] = await adapter.nativeConfig();
    assert.equal(nativeMode, 2n);
    assert.equal(asset, canonicalUsdc.target);
    const [forwardOut] = await adapter.quote.staticCall(ZERO, tokenOut.target, 2000000000000000000n);
    const [reverseOut] = await adapter.quote.staticCall(tokenOut.target, ZERO, 4000000n);
    const [dustOut] = await adapter.quote.staticCall(ZERO, tokenOut.target, 2000000000000000001n);
    assert.equal(forwardOut, 4000000n);
    assert.equal(reverseOut, 1500000000000000000n);
    assert.equal(dustOut, 0n);
  });

  it("does not create optimistic split routes through the same adapter", async function () {
    const { tokenIn, tokenOut, quoteEngine, adapterA } = await setupRouter();
    await (await quoteEngine.deactivateAdapter(1)).wait();
    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await adapterA.setQuote(5000n, 6000n)).wait();

    const [bestOut, routeData] = await quoteEngine.quote.staticCall(tokenIn.target, tokenOut.target, 10000n);
    assert.equal(bestOut, 10000n);
    assert.equal(decodeSegments(routeData).length, 1);
  });

  it("uses sources in split routes even when they cannot quote the full size", async function () {
    const { tokenIn, tokenOut, quoteEngine, adapterA, adapterB } = await setupRouter();

    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await adapterA.setQuote(5000n, 5500n)).wait();
    await (await adapterB.setQuote(5000n, 6000n)).wait();

    const [bestOut, routeData] = await quoteEngine.quote.staticCall(tokenIn.target, tokenOut.target, 10000n);
    assert.equal(bestOut, 11500n);
    assert.equal(decodeSegments(routeData).length, 2);
  });

  it("executes the quoted split and accounts fees from actual received output", async function () {
    const { owner, user, tokenIn, tokenOut, vault, quoteEngine, router, adapterA, adapterB } = await setupRouter();

    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await adapterB.setQuote(10000n, 9000n)).wait();
    await (await adapterA.setQuote(5000n, 6000n)).wait();
    await (await adapterB.setQuote(5000n, 6000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(adapterA.target, 100000n)).wait();
    await (await tokenOut.mint(adapterB.target, 100000n)).wait();

    const [grossOut, routeData] = await quoteEngine.quote.staticCall(tokenIn.target, tokenOut.target, 10000n);
    assert.equal(grossOut, 12000n);

    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    await (await router.connect(user).swap(tokenIn.target, tokenOut.target, 10000n, netAfterFee(12000n), user.address, ZERO, routeData, FAR_DEADLINE)).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(12000n));
    assert.equal(await tokenOut.balanceOf(vault.target), feeOf(12000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(12000n));
  });

  it("forwards raw native split inputs so every adapter can normalize its own wrapper", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const { vault, quoteEngine, router } = await deployCore(owner.address);

    const wrappedAdapter = await deploy("MockAdapter", [tokenOut.target]);
    const nativeAdapter = await deploy("MockNativeAdapter", [tokenOut.target]);
    await registerTestAdapter(quoteEngine, wrappedAdapter);
    await registerTestAdapter(quoteEngine, nativeAdapter);
    await (await quoteEngine.setAdapterMetadata(1, 3, ethers.id("V4"), ZERO, ZERO, ZERO, ZERO)).wait();

    await (await wrappedAdapter.setQuote(10000n, 10000n)).wait();
    await (await nativeAdapter.setQuote(10000n, 9000n)).wait();
    await (await wrappedAdapter.setQuote(5000n, 6000n)).wait();
    await (await nativeAdapter.setQuote(5000n, 6000n)).wait();
    await (await tokenOut.mint(wrappedAdapter.target, 100000n)).wait();
    await (await tokenOut.mint(nativeAdapter.target, 100000n)).wait();

    const [grossOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(ZERO, tokenOut.target, 10000n, 3n, 2);
    assert.equal(grossOut, 12000n);
    assert.equal(decodeSegments(routeData).length, 2);

    await (await router.connect(user).swapWithSourceMask(
      ZERO,
      tokenOut.target,
      10000n,
      netAfterFee(12000n),
      user.address,
      ZERO,
      routeData,
      3n,
      FAR_DEADLINE,
      { value: 10000n },
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(12000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(12000n));
    assert.equal(await ethers.provider.getBalance(wrappedAdapter.target), 5000n);
    assert.equal(await nativeAdapter.lastMsgValue(), 5000n);
  });

  it("quotes and executes V4 native-input pool keys through the aggregator", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const poolManager = await deploy("MockPoolManager");
    const v4Adapter = await deploy("AchV4Adapter", [poolManager.target]);
    const { vault, quoteEngine, router } = await deployCore(owner.address);
    await (await v4Adapter.setExecutor(router.target)).wait();
    await (await quoteEngine.addAdapterWithMetadata(
      v4Adapter.target,
      3,
      ethers.id("V4"),
      ethers.id("V4_POOL_MANAGER_DOMAIN"),
      ZERO,
      ZERO,
      ZERO,
      wusdc.target,
    )).wait();

    const key = {
      currency0: ZERO,
      currency1: tokenOut.target,
      fee: 3000,
      tickSpacing: 60,
      hooks: ZERO,
    };
    await (await v4Adapter.registerPool(key)).wait();
    await (await tokenOut.mint(poolManager.target, 100000n)).wait();

    const [grossOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(ZERO, tokenOut.target, 10000n, 1n, 1);
    assert.equal(grossOut, 20000n);

    const segments = decodeSegments(routeData);
    assert.equal(segments.length, 1);
    const [swapData] = abi.decode([
      "tuple(tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks) key,bool zeroForOne,uint160 sqrtPriceLimitX96,uint256 amountIn,address recipient,bool isQuote)",
    ], segments[0].data);
    assert.equal(swapData.key.currency0, ZERO);
    assert.equal(swapData.key.currency1, tokenOut.target);
    assert.equal(swapData.zeroForOne, true);
    assert.equal(swapData.amountIn, 10000n);

    await (await router.connect(user).swapWithSourceMask(
      ZERO,
      tokenOut.target,
      10000n,
      netAfterFee(20000n),
      user.address,
      ZERO,
      routeData,
      1n,
      FAR_DEADLINE,
      { value: 10000n },
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(20000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(20000n));
  });

  it("executes V4 native-output pool keys through the aggregator", async function () {
    const [owner, user, recipient] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const wusdc = await deploy("MockWUSDC");
    const poolManager = await deploy("MockPoolManager");
    const v4Adapter = await deploy("AchV4Adapter", [poolManager.target]);
    const { vault, quoteEngine, router } = await deployCore(owner.address);
    await (await v4Adapter.setExecutor(router.target)).wait();
    await (await quoteEngine.addAdapterWithMetadata(
      v4Adapter.target,
      3,
      ethers.id("V4"),
      ethers.id("V4_POOL_MANAGER_DOMAIN"),
      ZERO,
      ZERO,
      ZERO,
      wusdc.target,
    )).wait();

    const key = {
      currency0: ZERO,
      currency1: tokenIn.target,
      fee: 3000,
      tickSpacing: 60,
      hooks: ZERO,
    };
    await (await v4Adapter.registerPool(key)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await owner.sendTransaction({ to: poolManager.target, value: 100000n });

    const [grossOut, routeData] = await quoteEngine.quoteWithOptions.staticCall(tokenIn.target, ZERO, 10000n, 1n, 1);
    assert.equal(grossOut, 20000n);

    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();
    const beforeRecipient = await ethers.provider.getBalance(recipient.address);
    await (await router.connect(user).swapWithSourceMask(
      tokenIn.target,
      ZERO,
      10000n,
      netAfterFee(20000n),
      recipient.address,
      ZERO,
      routeData,
      1n,
      FAR_DEADLINE,
    )).wait();

    assert.equal((await ethers.provider.getBalance(recipient.address)) - beforeRecipient, netAfterFee(20000n));
    assert.equal(await vault.feeBalance(ZERO, owner.address), feeOf(20000n));
  });

  it("does not quote V4 pools that can only partially fill exact input", async function () {
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const poolManager = await deploy("MockPoolManager");
    const adapter = await deploy("AchV4Adapter", [poolManager.target]);
    const key = {
      currency0: ZERO,
      currency1: tokenOut.target,
      fee: 3000,
      tickSpacing: 60,
      hooks: ZERO,
    };
    await (await adapter.registerPool(key)).wait();
    await (await poolManager.setFillBps(5000)).wait();

    const [amountOut, routeData] = await adapter.quote.staticCall(ZERO, tokenOut.target, 10000n);
    assert.equal(amountOut, 0n);
    assert.equal(routeData, "0x");
  });

  it("rejects execution routes that use disabled source-mask adapters", async function () {
    const { user, tokenIn, tokenOut, quoteEngine, router, adapterB } = await setupRouter();

    await (await adapterB.setQuote(10000n, 15000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(adapterB.target, 100000n)).wait();

    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(tokenIn.target, tokenOut.target, 10000n, 2n, 1);
    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();

    await expectRevert(
      router.connect(user).swapWithSourceMask(tokenIn.target, tokenOut.target, 10000n, 10000n, user.address, ZERO, routeData, 1n, FAR_DEADLINE),
      "source disabled",
    );
  });

  it("executes gasless aggregator swaps only with a signed route hash", async function () {
    const { user, relayer, tokenIn, tokenOut, vault, quoteEngine, router, adapterA, adapterB } = await setupRouter();
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deployGasless(mockV4, mockV4, tokenIn, permit2, router, mockV4, vault);

    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await adapterB.setQuote(10000n, 9000n)).wait();
    await (await adapterA.setQuote(5000n, 6000n)).wait();
    await (await adapterB.setQuote(5000n, 6000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(adapterA.target, 100000n)).wait();
    await (await tokenOut.mint(adapterB.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();

    const [, routeData] = await quoteEngine.quote.staticCall(tokenIn.target, tokenOut.target, 10000n);
    const deadline = await latestDeadline();
    const permitNonce = 777n;
    const request = {
      user: user.address,
      tokenIn: tokenIn.target,
      tokenOut: tokenOut.target,
      amountIn: 10000n,
      amountOutMin: netAfterFee(12000n),
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 1n,
      routeData,
    };
    const signature = await signAggregatorRequest(gasless, user, request, permitNonce, deadline);
    const permit = { nonce: permitNonce, deadline, signature: "0x" };

    const tampered = { ...request, nonce: 2n, routeData: "0x1234" };
    await expectRevert(
      gasless.connect(relayer).executeAggregator(tampered, permit, signature),
      "BadSignature",
    );

    await (await gasless.connect(relayer).executeAggregator(request, permit, signature)).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(12000n));
  });

  it("executes unified signed aggregator swaps with source masks", async function () {
    const { user, relayer, tokenIn, tokenOut, vault, quoteEngine, router, adapterA, adapterB } = await setupRouter();
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deployGasless(mockV4, mockV4, tokenIn, permit2, router, mockV4, vault);

    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await adapterB.setQuote(10000n, 15000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(adapterB.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();

    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(tokenIn.target, tokenOut.target, 10000n, 2n, 1);
    const deadline = await latestDeadline();
    const permitNonce = 1234n;
    const request = {
      kind: 0,
      user: user.address,
      tokenIn: tokenIn.target,
      tokenOut: tokenOut.target,
      amountIn: 10000n,
      amountOutMin: netAfterFee(15000n),
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 55n,
      sourceMask: 2n,
      data: routeData,
    };
    const signature = await signSignedExecution(gasless, user, request, permitNonce, deadline);

    await (await gasless.connect(relayer).executeSigned(request, { nonce: permitNonce, deadline, signature: "0x" }, signature)).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(15000n));
  });

  it("executes unified signed aggregator swaps with native USDC pulled through Permit2", async function () {
    const { owner, user, relayer, tokenOut, vault, quoteEngine, router, adapterA } = await setupRouter();
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deployGasless(mockV4, mockV4, tokenOut, permit2, router, mockV4, vault);

    const nativePermitAmount = 10000n;
    const nativeAmount = nativePermitAmount * 1000000000000n;
    await owner.sendTransaction({ to: permit2.target, value: nativeAmount });

    await (await adapterA.setQuote(nativeAmount, 12000n)).wait();
    await (await tokenOut.mint(adapterA.target, 100000n)).wait();

    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(ZERO, tokenOut.target, nativeAmount, 1n, 1);
    const deadline = await latestDeadline();
    const permitNonce = 4321n;
    const request = {
      kind: 0,
      user: user.address,
      tokenIn: USDC_NATIVE,
      tokenOut: tokenOut.target,
      amountIn: nativePermitAmount,
      amountOutMin: netAfterFee(12000n),
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 56n,
      sourceMask: 1n,
      data: routeData,
    };
    const signature = await signSignedExecution(gasless, user, request, permitNonce, deadline);

    await (await gasless.connect(relayer).executeSigned(request, { nonce: permitNonce, deadline, signature: "0x" }, signature)).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(12000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(12000n));
  });

  it("executes unified signed direct V2 and V3 swaps", async function () {
    const [owner, user, relayer] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const permit2 = await deploy("MockPermit2");
    const v2Router = await deploy("MockV2Router");
    const v3Router = await deploy("MockV3Router");
    const mockV4 = await deploy("MockV4Router");
    const { vault, router } = await deployCore(owner.address);
    const gasless = await deployGasless(v2Router, v3Router, wusdc, permit2, router, mockV4, vault);

    await (await tokenIn.mint(user.address, 20000n)).wait();
    await (await tokenOut.mint(v2Router.target, 100000n)).wait();
    await (await tokenOut.mint(v3Router.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 20000n)).wait();

    const deadline = await latestDeadline();
    const v2Request = {
      kind: 1,
      user: user.address,
      tokenIn: tokenIn.target,
      tokenOut: tokenOut.target,
      amountIn: 10000n,
      amountOutMin: 19000n,
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 70n,
      sourceMask: 0n,
      data: abi.encode(["address[]"], [[tokenIn.target, tokenOut.target]]),
    };
    const v2Signature = await signSignedExecution(gasless, user, v2Request, 700n, deadline);
    await (await gasless.connect(relayer).executeSigned(v2Request, { nonce: 700n, deadline, signature: "0x" }, v2Signature)).wait();

    const v3Request = {
      ...v2Request,
      kind: 2,
      nonce: 71n,
      data: abi.encode(["address", "uint24"], [tokenOut.target, 12345]),
    };
    const v3Signature = await signSignedExecution(gasless, user, v3Request, 701n, deadline);
    await (await gasless.connect(relayer).executeSigned(v3Request, { nonce: 701n, deadline, signature: "0x" }, v3Signature)).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(40000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(40000n));
  });

  it("supports standard V2 and Router02 gasless models with strict net minimums and fee consent", async function () {
    const [owner, user, relayer] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const permit2 = await deploy("MockPermit2");
    const v2Router = await deploy("MockV2Router");
    const v3Router02 = await deploy("MockV3Router02");
    const mockV4 = await deploy("MockV4Router");
    const { vault, router } = await deployCore(owner.address);
    const gasless = await deployGasless(
      v2Router, v3Router02, wusdc, permit2, router, mockV4, vault, 1, 1,
    );

    assert.equal(await gasless.V2_ROUTER_MODEL(), 1n);
    assert.equal(await gasless.V3_ROUTER_MODEL(), 1n);
    await (await tokenIn.mint(user.address, 30000n)).wait();
    await (await tokenOut.mint(v2Router.target, 100000n)).wait();
    await (await tokenOut.mint(v3Router02.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 30000n)).wait();

    const deadline = await latestDeadline();
    const baseRequest = {
      kind: 1,
      user: user.address,
      tokenIn: tokenIn.target,
      tokenOut: tokenOut.target,
      amountIn: 10000n,
      amountOutMin: netAfterFee(20000n),
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 170n,
      sourceMask: 0n,
      data: abi.encode(["address[]"], [[tokenIn.target, tokenOut.target]]),
    };

    const feeRejected = { ...baseRequest, maxFeeBps: Number(BASE_FEE_BPS) - 1, nonce: 171n };
    const feeRejectedSig = await signSignedExecution(gasless, user, feeRejected, 1701n, deadline);
    await expectRevert(
      gasless.connect(relayer).executeSigned(
        feeRejected, { nonce: 1701n, deadline, signature: "0x" }, feeRejectedSig,
      ),
      "FeeAboveSignedMaximum",
    );

    const tightMin = { ...baseRequest, amountOutMin: 19991n, nonce: 172n };
    const tightMinSig = await signSignedExecution(gasless, user, tightMin, 1702n, deadline);
    await expectRevert(
      gasless.connect(relayer).executeSigned(
        tightMin, { nonce: 1702n, deadline, signature: "0x" }, tightMinSig,
      ),
      "MinimumOutputNotMet",
    );

    const v2Signature = await signSignedExecution(gasless, user, baseRequest, 1700n, deadline);
    await (await gasless.connect(relayer).executeSigned(
      baseRequest, { nonce: 1700n, deadline, signature: "0x" }, v2Signature,
    )).wait();

    const v3Request = {
      ...baseRequest,
      kind: 3,
      nonce: 173n,
      data: abi.encode(
        ["bytes"],
        [ethers.solidityPacked(["address", "uint24", "address"], [tokenIn.target, 3000, tokenOut.target])],
      ),
    };
    const v3Signature = await signSignedExecution(gasless, user, v3Request, 1703n, deadline);
    await (await gasless.connect(relayer).executeSigned(
      v3Request, { nonce: 1703n, deadline, signature: "0x" }, v3Signature,
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(40000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(40000n));
  });

  it("charges a timelocked fee increase only when the gasless user authorizes it", async function () {
    const [owner, user, relayer] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const permit2 = await deploy("MockPermit2");
    const v2Router = await deploy("MockV2Router");
    const v3Router = await deploy("MockV3Router");
    const mockV4 = await deploy("MockV4Router");
    const { feeController, vault, router } = await deployCore(owner.address);
    const gasless = await deployGasless(v2Router, v3Router, wusdc, permit2, router, mockV4, vault);

    const raisedFee = BASE_FEE_BPS * 2n;
    await (await feeController.scheduleFeeIncrease(Number(raisedFee))).wait();
    await ethers.provider.send("evm_increaseTime", [2 * 24 * 60 * 60]);
    await ethers.provider.send("evm_mine", []);
    await (await feeController.executeFeeIncrease()).wait();

    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(v2Router.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();
    const deadline = await latestDeadline();
    const request = {
      kind: 1,
      user: user.address,
      tokenIn: tokenIn.target,
      tokenOut: tokenOut.target,
      amountIn: 10000n,
      amountOutMin: netAfterFee(20000n, raisedFee),
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 180n,
      sourceMask: 0n,
      data: abi.encode(["address[]"], [[tokenIn.target, tokenOut.target]]),
    };
    const rejectedSignature = await signSignedExecution(gasless, user, request, 1800n, deadline);
    await expectRevert(
      gasless.connect(relayer).executeSigned(
        request, { nonce: 1800n, deadline, signature: "0x" }, rejectedSignature,
      ),
      "FeeAboveSignedMaximum",
    );

    const accepted = { ...request, maxFeeBps: Number(raisedFee), nonce: 181n };
    const acceptedSignature = await signSignedExecution(gasless, user, accepted, 1801n, deadline);
    await (await gasless.connect(relayer).executeSigned(
      accepted, { nonce: 1801n, deadline, signature: "0x" }, acceptedSignature,
    )).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(20000n, raisedFee));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), (20000n * raisedFee) / 10000n);
  });

  it("forwards measured V3 native output to recipients that immediately spend it", async function () {
    const [owner, user, relayer, sink] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const wusdc = await deploy("MockWUSDC");
    const permit2 = await deploy("MockPermit2");
    const v2Router = await deploy("MockV2Router");
    const v3Router = await deploy("MockV3Router");
    const mockV4 = await deploy("MockV4Router");
    const { vault, router } = await deployCore(owner.address);
    const gasless = await deployGasless(v2Router, v3Router, wusdc, permit2, router, mockV4, vault);
    const forwarder = await deploy("MockNativeForwarder", [sink.address]);

    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();
    await (await wusdc.deposit({ value: 100000n })).wait();
    await (await wusdc.transfer(v3Router.target, 100000n)).wait();

    const deadline = await latestDeadline();
    const request = {
      kind: 2,
      user: user.address,
      tokenIn: tokenIn.target,
      tokenOut: ZERO,
      amountIn: 10000n,
      amountOutMin: 19000n,
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: forwarder.target,
      referrer: ZERO,
      deadline,
      nonce: 72n,
      sourceMask: 0n,
      data: abi.encode(["address", "uint24"], [wusdc.target, 3000]),
    };
    const signature = await signSignedExecution(gasless, user, request, 702n, deadline);
    const beforeSink = await ethers.provider.getBalance(sink.address);
    await (await gasless.connect(relayer).executeSigned(
      request, { nonce: 702n, deadline, signature: "0x" }, signature,
    )).wait();

    assert.equal(await forwarder.totalReceived(), netAfterFee(20000n));
    assert.equal((await ethers.provider.getBalance(sink.address)) - beforeSink, netAfterFee(20000n));
    assert.equal(await vault.feeBalance(ZERO, owner.address), feeOf(20000n));
    assert.equal(await ethers.provider.getBalance(gasless.target), 0n);
  });

  it("executes direct V4 gasless swaps and blocks replay", async function () {
    const [owner, user, relayer] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const { gasless, vault } = await deployV4Gasless(tokenIn, permit2, mockV4, owner.address);

    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(mockV4.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();
    await (await mockV4.setRefundBps(2000)).wait();

    const deadline = await latestDeadline();
    const permitNonce = 999n;
    const tokenInAddress = tokenIn.target.toLowerCase();
    const tokenOutAddress = tokenOut.target.toLowerCase();
    const tokenInIsCurrency0 = BigInt(tokenInAddress) < BigInt(tokenOutAddress);
    const request = {
      user: user.address,
      nonce: 42n,
      maxFeeBps: Number(BASE_FEE_BPS),
      params: {
        key: {
          currency0: tokenInIsCurrency0 ? tokenIn.target : tokenOut.target,
          currency1: tokenInIsCurrency0 ? tokenOut.target : tokenIn.target,
          fee: 3000,
          tickSpacing: 60,
          hooks: ZERO,
        },
        zeroForOne: tokenInIsCurrency0,
        amountIn: 10000n,
        amountOutMinimum: 15000n,
        sqrtPriceLimitX96: 0n,
        recipient: user.address,
        deadline,
        hookData: "0x",
      },
    };
    const signature = await signV4Request(gasless, user, request, permitNonce, deadline);
    const permit = { nonce: permitNonce, deadline, signature: "0x" };

    await (await gasless.connect(relayer).executeV4(request, permit, signature)).wait();
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(16000n));
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(16000n));
    assert.equal(await tokenIn.balanceOf(user.address), 2000n);
    assert.equal(await tokenIn.balanceOf(gasless.target), 0n);

    await expectRevert(
      gasless.connect(relayer).executeV4(request, permit, signature),
      "NonceUsed",
    );
  });

  it("measures V4 native output inside gasless before forwarding to a contract recipient", async function () {
    const [owner, user, relayer, sink] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const { gasless, vault } = await deployV4Gasless(tokenIn, permit2, mockV4, owner.address);
    const forwarder = await deploy("MockNativeForwarder", [sink.address]);
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();
    await owner.sendTransaction({ to: mockV4.target, value: 100000n });

    const deadline = await latestDeadline();
    const request = {
      user: user.address,
      nonce: 43n,
      maxFeeBps: Number(BASE_FEE_BPS),
      params: {
        key: { currency0: ZERO, currency1: tokenIn.target, fee: 3000, tickSpacing: 60, hooks: ZERO },
        zeroForOne: false,
        amountIn: 10000n,
        amountOutMinimum: 19000n,
        sqrtPriceLimitX96: 0n,
        recipient: forwarder.target,
        deadline,
        hookData: "0x",
      },
    };
    const signature = await signV4Request(gasless, user, request, 1000n, deadline);
    const beforeSink = await ethers.provider.getBalance(sink.address);
    await (await gasless.connect(relayer).executeV4(
      request, { nonce: 1000n, deadline, signature: "0x" }, signature,
    )).wait();

    assert.equal(await forwarder.totalReceived(), netAfterFee(20000n));
    assert.equal(await ethers.provider.getBalance(forwarder.target), 0n);
    assert.equal((await ethers.provider.getBalance(sink.address)) - beforeSink, netAfterFee(20000n));
    assert.equal(await vault.feeBalance(ZERO, owner.address), feeOf(20000n));
    assert.equal(await ethers.provider.getBalance(gasless.target), 0n);
  });

  it("forwards a V4 native partial-fill refund to the user, leaving none stranded (M-02)", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const { gasless, vault } = await deployV4Gasless(wusdc, permit2, mockV4, owner.address);

    await (await tokenOut.mint(mockV4.target, 1000000n)).wait();
    await (await mockV4.setRefundBps(2000)).wait(); // refund 20% of native input (simulated partial fill)

    const deadline = await latestDeadline();
    const request = {
      user: user.address,
      nonce: 7n,
      maxFeeBps: Number(BASE_FEE_BPS),
      params: {
        key: { currency0: ZERO, currency1: tokenOut.target, fee: 3000, tickSpacing: 60, hooks: ZERO },
        zeroForOne: true,
        amountIn: 10000n,
        amountOutMinimum: 15000n,
        sqrtPriceLimitX96: 0n,
        recipient: user.address,
        deadline,
        hookData: "0x",
      },
    };
    const signature = await signV4Request(gasless, user, request, 7n, deadline);

    await (await gasless.connect(user).executeV4(request, { nonce: 7n, deadline, signature: "0x" }, signature, { value: 10000n })).wait();

    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(16000n)); // output after 5 bps protocol fee
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), feeOf(16000n));
    assert.equal(await ethers.provider.getBalance(gasless.target), 0n); // refund forwarded, nothing stranded
  });

  it("executes unified signed direct V4 swaps", async function () {
    const [owner, user, relayer] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockFeeOnTransferERC20", ["Tax Output", "TOUT", 18, 1000]);
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const { gasless, vault } = await deployV4Gasless(tokenIn, permit2, mockV4, owner.address);

    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(mockV4.target, 100000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();
    await (await mockV4.setRefundBps(2000)).wait();

    const deadline = await latestDeadline();
    const tokenInIsCurrency0 = BigInt(tokenIn.target.toLowerCase()) < BigInt(tokenOut.target.toLowerCase());
    const params = {
      key: {
        currency0: tokenInIsCurrency0 ? tokenIn.target : tokenOut.target,
        currency1: tokenInIsCurrency0 ? tokenOut.target : tokenIn.target,
        fee: 3000,
        tickSpacing: 60,
        hooks: ZERO,
      },
      zeroForOne: tokenInIsCurrency0,
      amountIn: 10000n,
      amountOutMinimum: 12000n,
      sqrtPriceLimitX96: 0n,
      recipient: user.address,
      deadline,
      hookData: "0x",
    };
    const data = abi.encode([
      "tuple(tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks) key,bool zeroForOne,uint128 amountIn,uint128 amountOutMinimum,uint160 sqrtPriceLimitX96,address recipient,uint256 deadline,bytes hookData)",
    ], [params]);
    const request = {
      kind: 4,
      user: user.address,
      tokenIn: tokenIn.target,
      tokenOut: tokenOut.target,
      amountIn: 10000n,
      amountOutMin: 12000n,
      maxFeeBps: Number(BASE_FEE_BPS),
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 99n,
      sourceMask: 0n,
      data,
    };
    const signature = await signSignedExecution(gasless, user, request, 990n, deadline);

    await (await gasless.connect(relayer).executeSigned(request, { nonce: 990n, deadline, signature: "0x" }, signature)).wait();
    // Output token taxes transfers, so the delivered amount reflects the tax as well
    // as the fee. Assert the guarantees rather than a literal that encodes both: the
    // user cleared the minimum they signed, and the vault never credits more than the
    // tokens it actually holds.
    const delivered = await tokenOut.balanceOf(user.address);
    assert.ok(delivered >= request.amountOutMin, "delivered at least the signed minimum");
    const vaultHeld = await tokenOut.balanceOf(vault.target);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), vaultHeld);
    assert.ok(vaultHeld > 0n, "a fee was charged");
    assert.equal(await tokenIn.balanceOf(user.address), 2000n);
    assert.equal(await tokenIn.balanceOf(gasless.target), 0n);
  });

  it("routes native input without relying on mutable adapter metadata (H-03)", async function () {
    // No setAdapterMetadata() is called. The execution router forwards raw
    // native value to every adapter, and the adapter owns normalization.
    const [, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const { vault, quoteEngine, router } = await deployCore((await ethers.getSigners())[0].address);

    const nativeAdapter = await deploy("MockNativeAdapter", [tokenOut.target]);
    await registerTestAdapter(quoteEngine, nativeAdapter); // wrappedNative metadata remains zero
    assert.equal(await nativeAdapter.protocolId(), 3n);

    await (await nativeAdapter.setQuote(10000n, 9000n)).wait();
    await (await tokenOut.mint(nativeAdapter.target, 100000n)).wait();

    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(ZERO, tokenOut.target, 10000n, 1n, 1);

    await (await router.connect(user).swapWithSourceMask(
      ZERO, tokenOut.target, 10000n, netAfterFee(9000n), user.address, ZERO, routeData, 1n, FAR_DEADLINE,
      { value: 10000n },
    )).wait();

    assert.equal(await nativeAdapter.lastMsgValue(), 10000n); // funded with native value, not WUSDC
    assert.equal(await tokenOut.balanceOf(user.address), netAfterFee(9000n));
  });

  it("reverts swaps past their deadline (M-01)", async function () {
    const { user, tokenIn, tokenOut, quoteEngine, router, adapterA } = await setupRouter();
    await (await adapterA.setQuote(10000n, 10000n)).wait();
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenOut.mint(adapterA.target, 100000n)).wait();

    const [, routeData] = await quoteEngine.quote.staticCall(tokenIn.target, tokenOut.target, 10000n);
    await (await tokenIn.connect(user).approve(router.target, 10000n)).wait();

    await expectRevert(
      router.connect(user).swap(tokenIn.target, tokenOut.target, 10000n, 1n, user.address, ZERO, routeData, 1n),
      "expired",
    );
  });

  it("makes the vault router set-once and ownership two-step (M-05)", async function () {
    const { owner, relayer, vault, router } = await setupRouter();
    await expectRevert(vault.setRouter(relayer.address), "router set");
    const collector = await deploy("MockV4Router");
    await (await vault.setGaslessCollector(collector.target)).wait();
    await expectRevert(vault.setGaslessCollector(router.target), "gasless set");
    await expectRevert(
      vault.connect(relayer).credit(ZERO, relayer.address, 1n, { value: 1n }),
      "not collector",
    );

    await (await vault.transferOwnership(relayer.address)).wait();
    assert.equal(await vault.owner(), owner.address); // not transferred until accepted
    assert.equal(await vault.pendingOwner(), relayer.address);
    await (await vault.connect(relayer).acceptOwnership()).wait();
    assert.equal(await vault.owner(), relayer.address);
  });

  it("caps route-search configuration and requires V4 hook allowlisting", async function () {
    const [owner, hook] = await ethers.getSigners();
    const wrapped = await deploy("MockWUSDC");
    const v2Router = await deploy("MockV2Router");
    const v2Factory = await deploy("MockV2Factory");
    const v2 = await deploy("AchV2Adapter", [v2Router.target, v2Factory.target, wrapped.target]);
    for (let i = 1; i <= 6; i++) {
      await (await v2.addIntermediate(ethers.getAddress(`0x${i.toString(16).padStart(40, "0")}`))).wait();
    }
    await expectRevert(
      v2.addIntermediate(ethers.getAddress(`0x${"7".padStart(40, "0")}`)),
      "too many intermediates",
    );

    const v3Router = await deploy("MockV3Router");
    const v3Factory = await deploy("MockV3Factory");
    const quoter = await deploy("MockQuoterV2");
    const v3 = await deploy("AchV3Adapter", [v3Router.target, v3Factory.target, quoter.target, wrapped.target]);
    await (await v3.addIntermediate(hook.address)).wait();
    await expectRevert(v3.addIntermediate(hook.address), "exists");
    await expectRevert(v3.setFeeTiers([1, 2, 3, 4, 5, 6, 7, 8, 9]), "tiers");
    await expectRevert(v3.setFeeTiers([500, 500]), "duplicate fee");

    const poolManager = await deploy("MockPoolManager");
    const v4 = await deploy("AchV4Adapter", [poolManager.target]);
    const token = await deploy("MockERC20", ["Token", "TOK", 18]);
    const key = {
      currency0: ZERO,
      currency1: token.target,
      fee: 3000,
      tickSpacing: 60,
      hooks: hook.address,
    };
    await expectRevert(v4.registerPool(key), "hook not allowed");
    await (await v4.setHookAllowed(hook.address, true)).wait();
    await (await v4.registerPool(key)).wait();
    const poolId = ethers.keccak256(abi.encode(
      ["tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)"],
      [key],
    ));
    assert.equal(await v4.poolActive(poolId), true);
    await (await v4.setPoolActive(poolId, false)).wait();
    assert.equal(await v4.poolActive(poolId), false);
    assert.equal(await v4.owner(), owner.address);
  });

  it("binds production adapters to one executor and transfers ownership in two steps", async function () {
    const [owner, nextOwner, executor] = await ethers.getSigners();
    const wrapped = await deploy("MockWUSDC");
    const dex = await deploy("MockV2Router");
    const factory = await deploy("MockV2Factory");
    const adapter = await deploy("AchV2Adapter", [dex.target, factory.target, wrapped.target]);

    await (await adapter.setExecutor(executor.address)).wait();
    await expectRevert(adapter.setExecutor(nextOwner.address), "executor set");
    await (await adapter.transferOwnership(nextOwner.address)).wait();
    assert.equal(await adapter.owner(), owner.address);
    assert.equal(await adapter.pendingOwner(), nextOwner.address);
    await (await adapter.connect(nextOwner).acceptOwnership()).wait();
    assert.equal(await adapter.owner(), nextOwner.address);
  });
});
