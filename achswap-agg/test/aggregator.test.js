const assert = require("node:assert/strict");
const { ethers } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const FAR_DEADLINE = 9999999999n; // far-future swap deadline for tests

async function deploy(name, args = []) {
  const factory = await ethers.getContractFactory(name);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

async function expectRevert(promise, expected) {
  try {
    await promise;
    assert.fail(`Expected revert containing ${expected}`);
  } catch (error) {
    assert.match(String(error.message), new RegExp(expected));
  }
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
  const vault = await deploy("AchVault");
  const quoteEngine = await deploy("AchQuoteEngine");
  const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
  await (await vault.setRouter(router.target)).wait();
  await (await quoteEngine.setRouter(router.target)).wait();

  const adapterA = await deploy("MockAdapter", [tokenOut.target]);
  const adapterB = await deploy("MockAdapter", [tokenOut.target]);
  await (await quoteEngine.addAdapter(adapterA.target)).wait();
  await (await quoteEngine.addAdapter(adapterB.target)).wait();

  return { owner, user, relayer, tokenIn, tokenOut, wusdc, vault, quoteEngine, router, adapterA, adapterB };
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
      version: "1",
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
      version: "1",
      chainId: network.chainId,
      verifyingContract: gasless.target,
    },
    {
      V4Request: [
        { name: "user", type: "address" },
        { name: "nonce", type: "uint256" },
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
      version: "1",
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

  it("executes V2 aggregator routes with fee-on-transfer input tokens", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockFeeOnTransferERC20", ["Tax Token", "TAX", 18, 1000]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const v2Router = await deploy("MockV2Router");
    const v2Factory = await deploy("MockV2Factory");
    const v2Adapter = await deploy("AchV2Adapter", [v2Router.target, v2Factory.target, wusdc.target]);
    const vault = await deploy("AchVault");
    const quoteEngine = await deploy("AchQuoteEngine");
    const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
    await (await vault.setRouter(router.target)).wait();
    await (await quoteEngine.setRouter(router.target)).wait();
    await (await v2Adapter.setExecutor(router.target)).wait();
    await (await quoteEngine.addAdapterWithMetadata(
      v2Adapter.target,
      1,
      ethers.id("V2"),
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
    assert.equal(taxNet, 19980n);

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

    assert.equal(await tokenOut.balanceOf(user.address), 14566n);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), 14n);
  });

  it("enforces minimum output and vault liabilities using actual taxed-token receipts", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockFeeOnTransferERC20", ["Tax Output", "TOUT", 18, 1000]);
    const vault = await deploy("AchVault");
    const quoteEngine = await deploy("AchQuoteEngine");
    const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
    const adapter = await deploy("MockAdapter", [tokenOut.target]);
    await (await vault.setRouter(router.target)).wait();
    await (await quoteEngine.setRouter(router.target)).wait();
    await (await quoteEngine.addAdapter(adapter.target)).wait();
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
        tokenIn.target, tokenOut.target, 10000n, 17000n, user.address, ZERO,
        routeData, 1n, FAR_DEADLINE,
      ),
      "slippage",
    );

    await (await router.connect(user).swapWithSourceMask(
      tokenIn.target, tokenOut.target, 10000n, 16000n, user.address, ZERO,
      routeData, 1n, FAR_DEADLINE,
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), 16184n);
    assert.equal(await tokenOut.balanceOf(vault.target), 17n);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), 17n);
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
    const vault = await deploy("AchVault");
    const quoteEngine = await deploy("AchQuoteEngine");
    const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
    await (await vault.setRouter(router.target)).wait();
    await (await quoteEngine.setRouter(router.target)).wait();
    await (await adapterA.setExecutor(router.target)).wait();
    await (await adapterB.setExecutor(router.target)).wait();
    await (await quoteEngine.addAdapter(adapterA.target)).wait();
    await (await quoteEngine.addAdapter(adapterB.target)).wait();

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
      ZERO, tokenOut.target, 10000n, 11988n, user.address, ZERO,
      routeData, 3n, FAR_DEADLINE, { value: 10000n },
    )).wait();

    assert.equal(await wrapperA.balanceOf(dexA.target), 5000n);
    assert.equal(await wrapperB.balanceOf(dexB.target), 5000n);
    assert.equal(await tokenOut.balanceOf(user.address), 11988n);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), 12n);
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
    await (await router.connect(user).swap(tokenIn.target, tokenOut.target, 10000n, 11988n, user.address, ZERO, routeData, FAR_DEADLINE)).wait();

    assert.equal(await tokenOut.balanceOf(user.address), 11988n);
    assert.equal(await tokenOut.balanceOf(vault.target), 12n);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), 12n);
  });

  it("forwards raw native split inputs so every adapter can normalize its own wrapper", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const vault = await deploy("AchVault");
    const quoteEngine = await deploy("AchQuoteEngine");
    const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
    await (await vault.setRouter(router.target)).wait();
    await (await quoteEngine.setRouter(router.target)).wait();

    const wrappedAdapter = await deploy("MockAdapter", [tokenOut.target]);
    const nativeAdapter = await deploy("MockNativeAdapter", [tokenOut.target]);
    await (await quoteEngine.addAdapter(wrappedAdapter.target)).wait();
    await (await quoteEngine.addAdapter(nativeAdapter.target)).wait();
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
      11988n,
      user.address,
      ZERO,
      routeData,
      3n,
      FAR_DEADLINE,
      { value: 10000n },
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), 11988n);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), 12n);
    assert.equal(await ethers.provider.getBalance(wrappedAdapter.target), 5000n);
    assert.equal(await nativeAdapter.lastMsgValue(), 5000n);
  });

  it("quotes and executes V4 native-input pool keys through the aggregator", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const poolManager = await deploy("MockPoolManager");
    const v4Adapter = await deploy("AchV4Adapter", [poolManager.target]);
    const vault = await deploy("AchVault");
    const quoteEngine = await deploy("AchQuoteEngine");
    const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
    await (await vault.setRouter(router.target)).wait();
    await (await quoteEngine.setRouter(router.target)).wait();
    await (await v4Adapter.setExecutor(router.target)).wait();
    await (await quoteEngine.addAdapterWithMetadata(
      v4Adapter.target,
      3,
      ethers.id("V4"),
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
      19980n,
      user.address,
      ZERO,
      routeData,
      1n,
      FAR_DEADLINE,
      { value: 10000n },
    )).wait();

    assert.equal(await tokenOut.balanceOf(user.address), 19980n);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), 20n);
  });

  it("executes V4 native-output pool keys through the aggregator", async function () {
    const [owner, user, recipient] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const wusdc = await deploy("MockWUSDC");
    const poolManager = await deploy("MockPoolManager");
    const v4Adapter = await deploy("AchV4Adapter", [poolManager.target]);
    const vault = await deploy("AchVault");
    const quoteEngine = await deploy("AchQuoteEngine");
    const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
    await (await vault.setRouter(router.target)).wait();
    await (await quoteEngine.setRouter(router.target)).wait();
    await (await v4Adapter.setExecutor(router.target)).wait();
    await (await quoteEngine.addAdapterWithMetadata(
      v4Adapter.target,
      3,
      ethers.id("V4"),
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
      19980n,
      recipient.address,
      ZERO,
      routeData,
      1n,
      FAR_DEADLINE,
    )).wait();

    assert.equal((await ethers.provider.getBalance(recipient.address)) - beforeRecipient, 19980n);
    assert.equal(await vault.feeBalance(ZERO, owner.address), 20n);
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
    const { user, relayer, tokenIn, tokenOut, quoteEngine, router, adapterA, adapterB } = await setupRouter();
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deploy("AchSwapGasless", [relayer.address, relayer.address, tokenIn.target, permit2.target, router.target, mockV4.target]);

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
      amountOutMin: 11988n,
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
    assert.equal(await tokenOut.balanceOf(user.address), 11988n);
  });

  it("executes unified signed aggregator swaps with source masks", async function () {
    const { user, relayer, tokenIn, tokenOut, quoteEngine, router, adapterA, adapterB } = await setupRouter();
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deploy("AchSwapGasless", [relayer.address, relayer.address, tokenIn.target, permit2.target, router.target, mockV4.target]);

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
      amountOutMin: 14985n,
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 55n,
      sourceMask: 2n,
      data: routeData,
    };
    const signature = await signSignedExecution(gasless, user, request, permitNonce, deadline);

    await (await gasless.connect(relayer).executeSigned(request, { nonce: permitNonce, deadline, signature: "0x" }, signature)).wait();
    assert.equal(await tokenOut.balanceOf(user.address), 14985n);
  });

  it("executes unified signed aggregator swaps with native USDC pulled through Permit2", async function () {
    const { owner, user, relayer, tokenOut, vault, quoteEngine, router, adapterA } = await setupRouter();
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deploy("AchSwapGasless", [relayer.address, relayer.address, relayer.address, permit2.target, router.target, mockV4.target]);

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
      amountOutMin: 11988n,
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 56n,
      sourceMask: 1n,
      data: routeData,
    };
    const signature = await signSignedExecution(gasless, user, request, permitNonce, deadline);

    await (await gasless.connect(relayer).executeSigned(request, { nonce: permitNonce, deadline, signature: "0x" }, signature)).wait();
    assert.equal(await tokenOut.balanceOf(user.address), 11988n);
    assert.equal(await vault.feeBalance(tokenOut.target, owner.address), 12n);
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
    const gasless = await deploy("AchSwapGasless", [v2Router.target, v3Router.target, wusdc.target, permit2.target, owner.address, mockV4.target]);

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

    assert.equal(await tokenOut.balanceOf(user.address), 40000n);
  });

  it("forwards measured V3 native output to recipients that immediately spend it", async function () {
    const [owner, user, relayer, sink] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const wusdc = await deploy("MockWUSDC");
    const permit2 = await deploy("MockPermit2");
    const v2Router = await deploy("MockV2Router");
    const v3Router = await deploy("MockV3Router");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deploy("AchSwapGasless", [
      v2Router.target, v3Router.target, wusdc.target, permit2.target, owner.address, mockV4.target,
    ]);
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

    assert.equal(await forwarder.totalReceived(), 20000n);
    assert.equal((await ethers.provider.getBalance(sink.address)) - beforeSink, 20000n);
    assert.equal(await ethers.provider.getBalance(gasless.target), 0n);
  });

  it("executes direct V4 gasless swaps and blocks replay", async function () {
    const [owner, user, relayer] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deploy("AchSwapGasless", [owner.address, owner.address, tokenIn.target, permit2.target, owner.address, mockV4.target]);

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
    assert.equal(await tokenOut.balanceOf(user.address), 16000n);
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
    const gasless = await deploy("AchSwapGasless", [
      owner.address, owner.address, tokenIn.target, permit2.target, owner.address, mockV4.target,
    ]);
    const forwarder = await deploy("MockNativeForwarder", [sink.address]);
    await (await tokenIn.mint(user.address, 10000n)).wait();
    await (await tokenIn.connect(user).approve(permit2.target, 10000n)).wait();
    await owner.sendTransaction({ to: mockV4.target, value: 100000n });

    const deadline = await latestDeadline();
    const request = {
      user: user.address,
      nonce: 43n,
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

    assert.equal(await forwarder.totalReceived(), 20000n);
    assert.equal(await ethers.provider.getBalance(forwarder.target), 0n);
    assert.equal((await ethers.provider.getBalance(sink.address)) - beforeSink, 20000n);
    assert.equal(await ethers.provider.getBalance(gasless.target), 0n);
  });

  it("forwards a V4 native partial-fill refund to the user, leaving none stranded (M-02)", async function () {
    const [owner, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deploy("AchSwapGasless", [owner.address, owner.address, wusdc.target, permit2.target, owner.address, mockV4.target]);

    await (await tokenOut.mint(mockV4.target, 1000000n)).wait();
    await (await mockV4.setRefundBps(2000)).wait(); // refund 20% of native input (simulated partial fill)

    const deadline = await latestDeadline();
    const request = {
      user: user.address,
      nonce: 7n,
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

    assert.equal(await tokenOut.balanceOf(user.address), 16000n); // output reflects the 80% consumed input
    assert.equal(await ethers.provider.getBalance(gasless.target), 0n); // refund forwarded, nothing stranded
  });

  it("executes unified signed direct V4 swaps", async function () {
    const [owner, user, relayer] = await ethers.getSigners();
    const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
    const tokenOut = await deploy("MockFeeOnTransferERC20", ["Tax Output", "TOUT", 18, 1000]);
    const permit2 = await deploy("MockPermit2");
    const mockV4 = await deploy("MockV4Router");
    const gasless = await deploy("AchSwapGasless", [owner.address, owner.address, tokenIn.target, permit2.target, owner.address, mockV4.target]);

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
      amountOutMinimum: 15000n,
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
      amountOutMin: 14000n,
      recipient: user.address,
      referrer: ZERO,
      deadline,
      nonce: 99n,
      sourceMask: 0n,
      data,
    };
    const signature = await signSignedExecution(gasless, user, request, 990n, deadline);

    await (await gasless.connect(relayer).executeSigned(request, { nonce: 990n, deadline, signature: "0x" }, signature)).wait();
    assert.equal(await tokenOut.balanceOf(user.address), 14400n);
    assert.equal(await tokenIn.balanceOf(user.address), 2000n);
    assert.equal(await tokenIn.balanceOf(gasless.target), 0n);
  });

  it("routes native input without relying on mutable adapter metadata (H-03)", async function () {
    // No setAdapterMetadata() is called. The execution router forwards raw
    // native value to every adapter, and the adapter owns normalization.
    const [, user] = await ethers.getSigners();
    const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
    const wusdc = await deploy("MockWUSDC");
    const vault = await deploy("AchVault");
    const quoteEngine = await deploy("AchQuoteEngine");
    const router = await deploy("AchExecutionRouter", [quoteEngine.target, vault.target]);
    await (await vault.setRouter(router.target)).wait();
    await (await quoteEngine.setRouter(router.target)).wait();

    const nativeAdapter = await deploy("MockNativeAdapter", [tokenOut.target]);
    await (await quoteEngine.addAdapter(nativeAdapter.target)).wait(); // NOTE: no metadata
    assert.equal(await nativeAdapter.protocolId(), 3n);

    await (await nativeAdapter.setQuote(10000n, 9000n)).wait();
    await (await tokenOut.mint(nativeAdapter.target, 100000n)).wait();

    const [, routeData] = await quoteEngine.quoteWithOptions.staticCall(ZERO, tokenOut.target, 10000n, 1n, 1);

    await (await router.connect(user).swapWithSourceMask(
      ZERO, tokenOut.target, 10000n, 8991n, user.address, ZERO, routeData, 1n, FAR_DEADLINE,
      { value: 10000n },
    )).wait();

    assert.equal(await nativeAdapter.lastMsgValue(), 10000n); // funded with native value, not WUSDC
    assert.equal(await tokenOut.balanceOf(user.address), 8991n);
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

    await (await vault.transferOwnership(relayer.address)).wait();
    assert.equal(await vault.owner(), owner.address); // not transferred until accepted
    assert.equal(await vault.pendingOwner(), relayer.address);
    await (await vault.connect(relayer).acceptOwnership()).wait();
    assert.equal(await vault.owner(), relayer.address);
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
