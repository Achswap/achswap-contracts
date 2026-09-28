const assert = require('node:assert/strict');
const { ethers, network } = require('hardhat');
async function fixture() {
  const [owner, safe, next, outsider] = await ethers.getSigners();
  const executor = await (await ethers.getContractFactory('AchRouteExecutor')).deploy(safe.address, 25, ethers.ZeroAddress, 1);
  await executor.waitForDeployment();
  return {owner, safe, next, outsider, executor};
}
async function advance() {
  await network.provider.send('evm_increaseTime', [172801]);
  await network.provider.send('evm_mine');
}
describe('Route executor administration', function() {
  it('requires delayed acceptance by the new fee recipient and invalidates old quotes', async function() {
    const {executor, next, outsider, safe} = await fixture();
    await assert.rejects(executor.connect(outsider).scheduleProtocolFeeRecipient(next.address));
    await assert.rejects(executor.scheduleProtocolFeeRecipient(ethers.ZeroAddress));
    await executor.scheduleProtocolFeeRecipient(next.address);
    await assert.rejects(executor.connect(next).acceptProtocolFeeRecipient());
    await advance();
    await assert.rejects(executor.connect(outsider).acceptProtocolFeeRecipient());
    assert.equal((await executor.feeConfig()).protocolFeeRecipient, safe.address);
    await executor.connect(next).acceptProtocolFeeRecipient();
    assert.equal((await executor.feeConfig()).protocolFeeRecipient, next.address);
    assert.equal((await executor.feeConfig()).version, 2n);
    await assert.rejects(executor.connect(next).acceptProtocolFeeRecipient());
  });
  it('cannot discard ownership and requires two-step admin acceptance', async function() {
    const {executor, owner, next, outsider} = await fixture();
    await assert.rejects(executor.renounceOwnership());
    await executor.transferOwnership(next.address);
    assert.equal(await executor.owner(), owner.address);
    await assert.rejects(executor.connect(outsider).acceptOwnership());
    await executor.connect(next).acceptOwnership();
    await assert.rejects(executor.decreaseProtocolFee(0));
    await executor.connect(next).decreaseProtocolFee(0);
    assert.equal((await executor.feeConfig()).protocolFeeBps, 0n);
  });
  it('closes bootstrap permanently and delays fresh adapter IDs', async function() {
    const {executor, outsider} = await fixture();
    const adapter = await (await ethers.getContractFactory('MockRouteExecutionAdapter')).deploy(executor.target);
    await adapter.waitForDeployment();
    await executor.activate();
    await assert.rejects(executor.addInitialAdapter(1, adapter.target));
    await assert.rejects(executor.connect(outsider).scheduleAdapter(1, adapter.target));
    await executor.scheduleAdapter(1, adapter.target);
    await assert.rejects(executor.activateAdapter(1));
    await advance();
    await executor.connect(outsider).activateAdapter(1);
    assert.equal((await executor.adapters(1)).active, true);
    await executor.disableAdapter(1);
    await assert.rejects(executor.scheduleAdapter(1, adapter.target));
    await assert.rejects(executor.scheduleAdapter(2, adapter.target));
    await executor.pause();
    await assert.rejects(executor.addInitialAdapter(2, adapter.target));
  });
  it('cancels a pending increase when lowering the fee, including lowering to zero', async function() {
    const {executor} = await fixture();
    await assert.rejects(executor.scheduleProtocolFee(101));
    await executor.scheduleProtocolFee(100);
    await executor.decreaseProtocolFee(0);
    await advance();
    await assert.rejects(executor.executeProtocolFee());
    await executor.scheduleProtocolFee(100);
    await advance();
    await executor.executeProtocolFee();
    assert.equal((await executor.feeConfig()).protocolFeeBps, 100n);
  });
});
