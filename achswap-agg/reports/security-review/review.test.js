// Review-only reproductions. Run against local Hardhat; never a live network.
const assert = require('node:assert/strict');
const { ethers, network } = require('hardhat');
const abi = ethers.AbiCoder.defaultAbiCoder();
const Z = ethers.ZeroAddress;
const B = 'tuple(uint256 amountIn,tuple(uint16 adapterId,address tokenOut,bytes data)[] steps)[]';
const encode = branches => abi.encode(['uint8', B], [1, branches]);
const payload = rate => abi.encode(['uint256', 'bool', 'bytes'], [rate, false, '0x']);
async function deploy(name, args) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment(); return c;
}
async function fixture(alias = Z, scale = 1) {
  assert.equal(network.name, 'hardhat', 'Review tests must remain local');
  const [owner, user, safe, partner] = await ethers.getSigners();
  const ex = await deploy('AchRouteExecutor', [safe.address, 25, alias, scale]);
  const adapter = await deploy('MockRouteExecutionAdapter', [ex.target]);
  await ex.addInitialAdapter(1, adapter.target); await ex.activate();
  return { owner, user, safe, partner, ex, adapter };
}
describe('Security review reproductions', function () {
  it('demonstrates nominal fee events versus actual taxed-output receipts, with user minimum intact', async () => {
    const s = await fixture();
    const a = await deploy('MockERC20', ['Input', 'A', 6]);
    const b = await deploy('MockFeeOnTransferERC20', ['Taxed output', 'T', 6, 100]);
    await a.mint(s.user.address, 1000000); await a.connect(s.user).approve(s.ex.target, 1000000);
    const route = encode([[1000000, [[1, b.target, payload(10000)]]]]);
    const request = [a.target, b.target, s.user.address, 1000000, 990000, 9999999999, 1];
    await assert.rejects(s.ex.connect(s.user).execute(request, [s.partner.address, 15], route));
    assert.equal(await a.balanceOf(s.user.address), 1000000n);
    request[4] = 980000;
    const receipt = await (await s.ex.connect(s.user).execute(request, [s.partner.address, 15], route)).wait();
    const event = receipt.logs.map(l => { try { return s.ex.interface.parseLog(l); } catch { return null; } })
      .find(e => e?.name === 'Executed');
    assert.equal(event.args.protocolFee, 2500n);
    assert.equal(event.args.partnerFee, 1500n);
    assert.equal(await b.balanceOf(s.safe.address), 2475n);
    assert.equal(await b.balanceOf(s.partner.address), 1485n);
    assert.equal(await b.balanceOf(s.user.address), 986040n);
    assert.equal(event.args.netOut, 986040n);
  });
  it('checks 64 sequential generated routes with 1–8 branches, repeated tokens, varied rates and protected donations', async () => {
    const s = await fixture();
    const tokens = await Promise.all(['A', 'B', 'C', 'D'].map(n => deploy('MockERC20', [n, n, 6])));
    const [a, b] = tokens;
    await a.mint(s.user.address, 10n ** 15n); await a.connect(s.user).approve(s.ex.target, ethers.MaxUint256);
    const reserves = [123n, 234n, 345n, 456n];
    for (let i = 0; i < tokens.length; i++) await tokens[i].mint(s.ex.target, reserves[i]);
    let seed = 894123;
    const rand = () => seed = (seed * 48271) % 2147483647;
    for (let run = 0; run < 64; run++) {
      const count = 1 + rand() % 8, branches = [];
      let total = 0n, gross = 0n;
      for (let i = 0; i < count; i++) {
        const amount = BigInt(10000 + rand() % 1000000), steps = [];
        let carried = amount, prev = a.target;
        const hops = 1 + rand() % 4;
        for (let j = 0; j < hops; j++) {
          const eligible = tokens.filter(t => t.target !== prev && t.target !== b.target);
          const out = j === hops - 1 ? b.target : eligible[rand() % eligible.length].target;
          const rate = 8000 + rand() % 5001;
          steps.push([1, out, payload(rate)]); carried = carried * BigInt(rate) / 10000n; prev = out;
        }
        branches.push([amount, steps]); total += amount; gross += carried;
      }
      const bps = rand() % 101;
      const pf = gross * 25n / 10000n, partnerFee = gross * BigInt(bps) / 10000n;
      const before = await Promise.all([b.balanceOf(s.user.address), b.balanceOf(s.safe.address), b.balanceOf(s.partner.address)]);
      await s.ex.connect(s.user).execute([a.target, b.target, s.user.address, total, gross - pf - partnerFee, 9999999999, 1],
        [s.partner.address, bps], encode(branches));
      assert.equal(await b.balanceOf(s.user.address) - before[0], gross - pf - partnerFee);
      assert.equal(await b.balanceOf(s.safe.address) - before[1], pf);
      assert.equal(await b.balanceOf(s.partner.address) - before[2], partnerFee);
      for (let i = 0; i < tokens.length; i++) assert.equal(await tokens[i].balanceOf(s.ex.target), reserves[i]);
    }
  });
  it('protects old native dust and refunds rounded root input; does not emulate Arc alias transfers', async () => {
    const s = await fixture('0x3600000000000000000000000000000000000000', 1000000000000n);
    const b = await deploy('MockERC20', ['Output', 'B', 6]);
    await s.owner.sendTransaction({ to: s.ex.target, value: 17 });
    const amount = 2000000000007n;
    const receipt = await (await s.ex.connect(s.user).execute(
      [Z, b.target, s.user.address, amount, 1, 9999999999, 1], [Z, 0],
      encode([[amount, [[1, b.target, payload(10000)]]]]), { value: amount })).wait();
    const event = receipt.logs.map(l => { try { return s.ex.interface.parseLog(l); } catch { return null; } })
      .find(e => e?.name === 'Executed');
    assert.equal(event.args.grossOut, 2000000000000n);
    assert.equal(await ethers.provider.getBalance(s.ex.target), 17n);
    assert.equal(await ethers.provider.getBalance(s.adapter.target), 2000000000000n);
  });
});
