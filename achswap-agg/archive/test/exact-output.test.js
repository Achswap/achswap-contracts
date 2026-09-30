const assert = require('node:assert/strict');
const { ethers } = require('hardhat');
const abi = ethers.AbiCoder.defaultAbiCoder();
const encode = (segments) => abi.encode(['tuple(uint8 adapterIdx,uint16 bps,bytes data)[]'], [segments]);

async function deploy(name, args = []) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment();
  return c;
}

describe('Exact-output route sizing', function () {
  let engine, quoter, token, fee, adapters, owner;
  beforeEach(async function () {
    [owner] = await ethers.getSigners();
    token = await deploy('MockERC20', ['Output', 'OUT', 18]);
    fee = await deploy('AchFeeController', [owner.address]);
    engine = await deploy('AchQuoteEngine', [fee.target]);
    quoter = await deploy('AchExactOutputQuoter', [engine.target]);
    adapters = [];
    for (let i = 0; i < 2; i++) {
      const a = await deploy('MockCurveAdapter', [token.target]);
      await a.setPool(1000000n, 1000000n, 30);
      await engine.addAdapterWithMetadata(a.target, 1, ethers.id(`source${i}`), ethers.id(`pool${i}`), ethers.ZeroAddress, ethers.ZeroAddress, ethers.ZeroAddress, ethers.ZeroAddress);
      adapters.push(a);
    }
  });

  it('narrows an oversized input, preserves the net target and minimizes within 1 bp', async function () {
    const [, route] = await engine.quoteWithOptions.staticCall(ethers.ZeroAddress, token.target, 900000n, 1n, 1);
    const [input, gross, net] = await quoter.quoteExactOutputOnRoute.staticCall(ethers.ZeroAddress, token.target, 200000n, 900000n, route);
    const feeBps = await fee.feeBps();
    const price = (x) => { const after = x * 9970n / 10000n; const g = 1000000n * after / (1000000n + after); return g - g * feeBps / 10000n; };
    let low = 0n, high = 900000n;
    while (high - low > 1n) { const mid = (high + low) / 2n; if (price(mid) >= 200000n) high = mid; else low = mid; }
    assert(input >= high && input - high <= input / 10000n + 1n);
    assert(input < 300000n);
    assert(net >= 200000n);
    assert.equal(net, gross - gross * feeBps / 10000n);
    const replay = await quoter.quoteRouteNet.staticCall(ethers.ZeroAddress, token.target, input, route);
    assert.equal(replay[1], net);
  });

  it('sizes the split itself and assigns the final segment the remainder', async function () {
    const [, path] = await adapters[0].quote.staticCall(ethers.ZeroAddress, token.target, 10n);
    const route = encode([[0, 5000, path], [1, 5000, path]]);
    const [input, gross, net] = await quoter.quoteExactOutputOnRoute.staticCall(ethers.ZeroAddress, token.target, 400000n, 1000001n, route);
    const expected = await adapters[0].amountOut(input / 2n) + await adapters[1].amountOut(input - input / 2n);
    assert.equal(gross, expected);
    assert(net >= 400000n);
    assert(input < 550000n);
  });

  it('rejects unreachable output, empty routes, inactive sources and duplicate liquidity', async function () {
    const [, path] = await adapters[0].quote.staticCall(ethers.ZeroAddress, token.target, 10n);
    const route = encode([[0, 10000, path]]);
    const call = (rd, target = 100n) => quoter.quoteExactOutputOnRoute.staticCall(ethers.ZeroAddress, token.target, target, 1000n, rd);
    await assert.rejects(call(route, 1000000n), /target unreachable/);
    await assert.rejects(call(encode([])), /segments/);
    await assert.rejects(call(encode([[0, 5000, path], [0, 5000, path]])), /shared liquidity/);
    await assert.rejects(call(encode([[0, 9999, path]])), /bps mismatch/);
    await engine.setAdapterActive(0, false);
    await assert.rejects(call(route), /inactive source/);
  });

  it('returned route executes through the existing router and delivers the target', async function () {
    const vault = await deploy('AchVault');
    const router = await deploy('AchExecutionRouter', [engine.target, vault.target, fee.target]);
    await vault.setRouter(router.target);
    await engine.setRouter(router.target);
    await token.mint(adapters[0].target, 1000000n);
    const [, route] = await engine.quoteWithOptions.staticCall(ethers.ZeroAddress, token.target, 900000n, 1n, 1);
    const [input,, net] = await quoter.quoteExactOutputOnRoute.staticCall(ethers.ZeroAddress, token.target, 200000n, 900000n, route);
    await router.swap(ethers.ZeroAddress, token.target, input, 200000n, owner.address, ethers.ZeroAddress, route, 9999999999n, { value: input });
    assert.equal(await token.balanceOf(owner.address), net);
  });

  it('bisects native Arc inputs on valid 18-to-6-decimal slice boundaries', async function () {
    const a = await deploy('MockQuantizedCurveAdapter', [token.target]);
    await a.setPool(1000000n, 1000000n, 30);
    await engine.addAdapterWithMetadata(a.target, 1, ethers.id('native'), ethers.id('nativePool'), ethers.ZeroAddress, ethers.ZeroAddress, ethers.ZeroAddress, ethers.ZeroAddress);
    const [, route] = await engine.quoteWithOptions.staticCall(ethers.ZeroAddress, token.target, 900000n * 10n ** 12n, 4n, 1);
    const [input,, net] = await quoter.quoteExactOutputOnRoute.staticCall(ethers.ZeroAddress, token.target, 200000n, 900000n * 10n ** 12n, route);
    assert.equal(input % (10n ** 12n), 0n);
    assert(input < 300000n * 10n ** 12n);
    assert(net >= 200000n);
  });
});
