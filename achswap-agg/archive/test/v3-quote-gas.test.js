const assert = require('node:assert/strict');
const { ethers } = require('hardhat');
const abi = ethers.AbiCoder.defaultAbiCoder();
const A = '0x0000000000000000000000000000000000000010';
const B = '0x0000000000000000000000000000000000000020';
async function deploy(name, args = []) { const c = await (await ethers.getContractFactory(name)).deploy(...args); await c.waitForDeployment(); return c; }

describe('V3 pool quote gas isolation', function () {
  for (const name of ['AchV3Adapter', 'AchV3LegacyQuoterAdapter', 'AchV3NativeTokenAdapter', 'AchV3Router02NativeTokenAdapter', 'AchV3LegacyQuoterNativeTokenAdapter']) {
    it(`${name}: an exhausted buy-side pool does not hide the healthy pool in either direction`, async function () {
      const f = await deploy('MockV3Factory');
      const q = await deploy('MockGasBurningV3Quoter');
      await f.setPool(A, B, 100, q.target);
      await f.setPool(A, B, 10000, q.target);
      const args = [q.target, f.target, q.target, A];
      if (name.includes('NativeToken')) args.push(10n ** 12n);
      const a = await deploy(name, args);
      await a.setFeeTiers([100, 10000]);
      await a.setFeeSplitBps([5000]);
      const buy = await a.quote.staticCall(A, B, 100, { gasLimit: 4000000 });
      assert.equal(buy[0], 100n);
      const [path, fees, slices] = abi.decode(['address[]','uint24[]','tuple(uint24 fee,uint16 bps)[]'], buy[1]);
      assert.deepEqual([...path], [A, B]); assert.equal(fees[0], 10000n); assert.equal(slices.length, 0);
      const sell = await a.quote.staticCall(B, A, 100, { gasLimit: 4000000 });
      assert(sell[0] > 0n);
      await q.setZeroBadTier(true);
      const zero = await a.quote.staticCall(A, B, 100);
      assert.equal(zero[0], 100n, 'a failed half must not create an optimistic partial spread');
      await q.setBurnPath(true);
      assert.equal(await a.quoteOnPath.staticCall(A,B,100,buy[1],{gasLimit:2000000}),0n);
    });
  }
});
