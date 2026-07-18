const assert = require("node:assert/strict");
const hre = require("hardhat");

const SQRT_PRICE_1_1 = 2n ** 96n;
const MIN_SQRT_PRICE_PLUS_ONE = 4295128740n;
const MAX_SQRT_PRICE_MINUS_ONE = 1461446703485210103287273052203988822378723970341n;
const BEFORE_SWAP_FLAG = 1n << 7n;
const AFTER_SWAP_FLAG = 1n << 6n;
const HOOK_MASK = (1n << 14n) - 1n;
const REQUIRED_SWAP_FLAGS = BEFORE_SWAP_FLAG | AFTER_SWAP_FLAG;
const ZERO_ADDRESS = hre.ethers.ZeroAddress;
const ZERO_BYTES32 = hre.ethers.ZeroHash;

function hasSwapHookFlags(address) {
  return (BigInt(address) & HOOK_MASK) === REQUIRED_SWAP_FLAGS;
}

function sortCurrencies(tokenA, tokenB) {
  const a = hre.ethers.getAddress(tokenA);
  const b = hre.ethers.getAddress(tokenB);
  assert.notEqual(a.toLowerCase(), b.toLowerCase(), "tokens must differ");
  return BigInt(a) < BigInt(b) ? [a, b] : [b, a];
}

function poolKey(tokenA, tokenB, hooks = ZERO_ADDRESS, fee = 3000, tickSpacing = 60) {
  const [currency0, currency1] = sortCurrencies(tokenA, tokenB);
  return { currency0, currency1, fee, tickSpacing, hooks };
}

function fullRange(tickSpacing = 60) {
  return {
    tickLower: Math.ceil(-887220 / tickSpacing) * tickSpacing,
    tickUpper: Math.floor(887220 / tickSpacing) * tickSpacing,
  };
}

async function deployHook(factory, saltOffset = 0n) {
  const Hook = await hre.ethers.getContractFactory("AchSwapV4Hook");
  const initCodeHash = hre.ethers.keccak256(Hook.bytecode);

  for (let i = saltOffset; i < saltOffset + 1_000_000n; i++) {
    const salt = hre.ethers.zeroPadValue(hre.ethers.toBeHex(i), 32);
    const predicted = hre.ethers.getCreate2Address(await factory.getAddress(), salt, initCodeHash);
    if (!hasSwapHookFlags(predicted)) continue;

    await (await factory.deploy(salt, Hook.bytecode)).wait();
    return predicted;
  }

  throw new Error("failed to mine hook address");
}

async function expectRejects(promise, label) {
  let failed = false;
  try {
    await promise;
  } catch {
    failed = true;
  }
  assert.equal(failed, true, label);
}

describe("AchSwapV4Router production integration", function () {
  this.timeout(120000);

  let owner;
  let other;
  let manager;
  let router;
  let factory;
  let tokens;
  let hookA;
  let hookB;

  beforeEach(async () => {
    [owner, other] = await hre.ethers.getSigners();

    const Manager = await hre.ethers.getContractFactory("PoolManager");
    manager = await Manager.deploy(owner.address);
    await manager.waitForDeployment();

    const Router = await hre.ethers.getContractFactory("AchSwapV4Router");
    router = await Router.deploy(await manager.getAddress());
    await router.waitForDeployment();

    const Factory = await hre.ethers.getContractFactory("Create2Factory");
    factory = await Factory.deploy();
    await factory.waitForDeployment();

    hookA = await deployHook(factory, 0n);
    hookB = await deployHook(factory, 1_000_000n);

    const Token = await hre.ethers.getContractFactory("TestERC20");
    const supply = hre.ethers.parseEther("1000000");
    tokens = [];
    for (let i = 0; i < 5; i++) {
      const token = await Token.deploy(supply);
      await token.waitForDeployment();
      tokens.push(token);
    }

    const MissingReturnToken = await hre.ethers.getContractFactory("MissingReturnToken");
    const missingReturnToken = await MissingReturnToken.deploy();
    await missingReturnToken.waitForDeployment();
    tokens.push(missingReturnToken);

    for (const token of tokens) {
      await (await token.approve(await router.getAddress(), hre.ethers.MaxUint256)).wait();
      await (await token.transfer(other.address, hre.ethers.parseEther("1000"))).wait();
      await (await token.connect(other).approve(await router.getAddress(), hre.ethers.MaxUint256)).wait();
    }
  });

  async function initializeAndAddLiquidity(key, amount0 = "100", amount1 = "100") {
    await (await router.initializePool(key, SQRT_PRICE_1_1)).wait();
    const { tickLower, tickUpper } = fullRange(key.tickSpacing);
    const params = {
      key,
      tickLower,
      tickUpper,
      salt: ZERO_BYTES32,
      amount0Desired: hre.ethers.parseEther(amount0),
      amount1Desired: hre.ethers.parseEther(amount1),
      amount0Max: hre.ethers.parseEther(amount0),
      amount1Max: hre.ethers.parseEther(amount1),
      recipient: owner.address,
      deadline: Math.floor(Date.now() / 1000) + 3600,
      hookData: hre.ethers.toUtf8Bytes("test:add-liquidity"),
    };
    await (await router.addLiquidityFromAmounts(params)).wait();
  }

  async function quoteAndSwap(key, zeroForOne = true, amount = "1") {
    const amountIn = hre.ethers.parseEther(amount);
    const quoteParams = {
      key,
      zeroForOne,
      amountIn,
      amountOutMinimum: 0,
      sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE_PLUS_ONE : MAX_SQRT_PRICE_MINUS_ONE,
      recipient: owner.address,
      deadline: Math.floor(Date.now() / 1000) + 3600,
      hookData: hre.ethers.toUtf8Bytes("test:swap"),
    };

    const quote = await router.quoteExactInputSingle.staticCall(quoteParams);
    assert.equal(quote[1], amountIn, "quote must consume exact input");
    assert(quote[0] > 0n, "quote output must be positive");

    const outputTokenAddress = zeroForOne ? key.currency1 : key.currency0;
    const tokenByAddress = new Map();
    for (const token of tokens) tokenByAddress.set((await token.getAddress()).toLowerCase(), token);
    const tokenOut = tokenByAddress.get(outputTokenAddress.toLowerCase());
    const balanceBefore = await tokenOut.balanceOf(owner.address);

    await (await router.exactInputSingle({ ...quoteParams, amountOutMinimum: quote[0] - 1n })).wait();
    const balanceAfter = await tokenOut.balanceOf(owner.address);
    assert(balanceAfter > balanceBefore, "swap must transfer output token");
  }

  it("initializes, adds liquidity, quotes, and swaps multiple pairs with multiple hook configurations", async () => {
    const addresses = await Promise.all(tokens.map((token) => token.getAddress()));
    const noHookPair = poolKey(addresses[0], addresses[1], ZERO_ADDRESS);
    const hookPairA = poolKey(addresses[1], addresses[2], hookA);
    const hookPairB = poolKey(addresses[3], addresses[4], hookB, 500, 10);

    await initializeAndAddLiquidity(noHookPair);
    await initializeAndAddLiquidity(hookPairA);
    await initializeAndAddLiquidity(hookPairB, "50", "50");

    await quoteAndSwap(noHookPair, true);
    await quoteAndSwap(noHookPair, false);
    await quoteAndSwap(hookPairA, true);
    await quoteAndSwap(hookPairB, false);
  });

  it("rejects invalid pool keys, uninitialized pools, expired liquidity, and impossible slippage", async () => {
    const addresses = await Promise.all(tokens.map((token) => token.getAddress()));
    const key = poolKey(addresses[0], addresses[1], ZERO_ADDRESS);
    const { tickLower, tickUpper } = fullRange(key.tickSpacing);

    await expectRejects(
      router.initializePool({ ...key, currency0: key.currency1, currency1: key.currency0 }, SQRT_PRICE_1_1),
      "unsorted pool key should revert",
    );

    await expectRejects(
      router.addLiquidityFromAmounts({
        key,
        tickLower,
        tickUpper,
        salt: ZERO_BYTES32,
        amount0Desired: hre.ethers.parseEther("1"),
        amount1Desired: hre.ethers.parseEther("1"),
        amount0Max: hre.ethers.parseEther("1"),
        amount1Max: hre.ethers.parseEther("1"),
        recipient: owner.address,
        deadline: Math.floor(Date.now() / 1000) + 3600,
        hookData: "0x",
      }),
      "uninitialized pool liquidity should revert",
    );

    await initializeAndAddLiquidity(key);

    await expectRejects(
      router.addLiquidityFromAmounts({
        key,
        tickLower,
        tickUpper,
        salt: ZERO_BYTES32,
        amount0Desired: hre.ethers.parseEther("1"),
        amount1Desired: hre.ethers.parseEther("1"),
        amount0Max: hre.ethers.parseEther("1"),
        amount1Max: hre.ethers.parseEther("1"),
        recipient: owner.address,
        deadline: 1,
        hookData: "0x",
      }),
      "expired liquidity should revert",
    );

    const quoteParams = {
      key,
      zeroForOne: true,
      amountIn: hre.ethers.parseEther("1"),
      amountOutMinimum: hre.ethers.parseEther("100000"),
      sqrtPriceLimitX96: MIN_SQRT_PRICE_PLUS_ONE,
      recipient: owner.address,
      deadline: Math.floor(Date.now() / 1000) + 3600,
      hookData: "0x",
    };

    await expectRejects(router.exactInputSingle(quoteParams), "impossible slippage should revert");
  });

  it("isolates router-owned liquidity positions by payer-derived salt", async () => {
    const addresses = await Promise.all(tokens.map((token) => token.getAddress()));
    const key = poolKey(addresses[0], addresses[1], ZERO_ADDRESS);
    const { tickLower, tickUpper } = fullRange(key.tickSpacing);
    await initializeAndAddLiquidity(key);

    await expectRejects(
      router.connect(other).modifyLiquidity({
        key,
        tickLower,
        tickUpper,
        liquidityDelta: -1n,
        salt: ZERO_BYTES32,
        amount0Max: 0,
        amount1Max: 0,
        recipient: other.address,
        deadline: Math.floor(Date.now() / 1000) + 3600,
        hookData: "0x",
      }),
      "other wallet must not remove owner liquidity with same public salt",
    );
  });

  it("reports and removes user V4 liquidity with min-output checks", async () => {
    const addresses = await Promise.all(tokens.map((token) => token.getAddress()));
    const key = poolKey(addresses[0], addresses[1], ZERO_ADDRESS);
    const { tickLower, tickUpper } = fullRange(key.tickSpacing);
    await initializeAndAddLiquidity(key, "40", "40");

    const liquidity = await router.getUserPositionLiquidity(key, tickLower, tickUpper, owner.address, ZERO_BYTES32);
    assert(liquidity > 0n, "position liquidity should be discoverable");

    const halfLiquidity = liquidity / 2n;
    const quote = await router.removeLiquidity.staticCall({
      key,
      tickLower,
      tickUpper,
      liquidity: halfLiquidity,
      salt: ZERO_BYTES32,
      amount0Minimum: 0,
      amount1Minimum: 0,
      recipient: owner.address,
      deadline: Math.floor(Date.now() / 1000) + 3600,
      hookData: "0x",
    });
    assert(quote[1] > 0n || quote[2] > 0n, "remove quote should return token amounts");

    await expectRejects(
      router.removeLiquidity({
        key,
        tickLower,
        tickUpper,
        liquidity: halfLiquidity,
        salt: ZERO_BYTES32,
        amount0Minimum: quote[1] + 1n,
        amount1Minimum: 0,
        recipient: owner.address,
        deadline: Math.floor(Date.now() / 1000) + 3600,
        hookData: "0x",
      }),
      "remove should enforce amount0 min out",
    );

    await (await router.removeLiquidity({
      key,
      tickLower,
      tickUpper,
      liquidity: halfLiquidity,
      salt: ZERO_BYTES32,
      amount0Minimum: quote[1],
      amount1Minimum: quote[2],
      recipient: owner.address,
      deadline: Math.floor(Date.now() / 1000) + 3600,
      hookData: "0x",
    })).wait();

    const remainingLiquidity = await router.getUserPositionLiquidity(key, tickLower, tickUpper, owner.address, ZERO_BYTES32);
    assert(remainingLiquidity < liquidity, "position liquidity should decrease after removal");
  });

  it("settles liquidity and swaps with ERC20s that do not return bool", async () => {
    const addresses = await Promise.all(tokens.map((token) => token.getAddress()));
    const key = poolKey(addresses[4], addresses[5], ZERO_ADDRESS);

    await initializeAndAddLiquidity(key, "25", "25");
    await quoteAndSwap(key, true, "1");
    await quoteAndSwap(key, false, "1");
  });
});
