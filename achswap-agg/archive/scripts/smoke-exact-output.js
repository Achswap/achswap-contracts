// Read-only live quotes: no swaps, approvals or balance changes.
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { ethers, network, artifacts } = require('hardhat');

async function main() {
  const record = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'deployments', `${network.name}-exact-output-quoter.json`), 'utf8'));
  assert.equal(Number((await ethers.provider.getNetwork()).chainId), record.chainId);
  const quoter = await ethers.getContractAt('AchExactOutputQuoter', record.contracts.exactOutputQuoter);
  assert.equal((await quoter.quoteEngine()).toLowerCase(), record.dependencies.quoteEngine.toLowerCase());
  const artifact = await artifacts.readArtifact('AchExactOutputQuoter');
  const tx = await ethers.provider.getTransaction(record.deploymentProof.transactionHash);
  const constructor = ethers.AbiCoder.defaultAbiCoder().encode(['address'], [record.dependencies.quoteEngine]);
  assert.equal(tx.data.toLowerCase(), (artifact.bytecode + constructor.slice(2)).toLowerCase(), 'Deployed creation code differs from compiled source');
  const build = await artifacts.getBuildInfo('src/AchExactOutputQuoter.sol:AchExactOutputQuoter');
  const compiled = build.output.contracts['src/AchExactOutputQuoter.sol'].AchExactOutputQuoter.evm.deployedBytecode;
  let expectedCode = compiled.object;
  const immutable = ethers.zeroPadValue(record.dependencies.quoteEngine, 32).slice(2);
  for (const refs of Object.values(compiled.immutableReferences)) {
    for (const { start, length } of refs) {
      assert.equal(length, 32);
      expectedCode = expectedCode.slice(0, start * 2) + immutable + expectedCode.slice((start + length) * 2);
    }
  }
  const code = await ethers.provider.getCode(quoter.target);
  assert.equal(code.toLowerCase(), ('0x' + expectedCode).toLowerCase(), 'Deployed runtime differs from compiled source');
  assert.equal(ethers.keccak256(code), record.deploymentProof.runtimeCodeHash);
  console.log('Deployment creation/runtime bytecode matches local compiled source.');
  const engine = await ethers.getContractAt('AchQuoteEngine', record.dependencies.quoteEngine);
  const USDC = '0x3600000000000000000000000000000000000000';
  const EURC = '0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1';
  const blockTag = await ethers.provider.getBlockNumber();
  let pathMask = 0n;
  for (let i = 0; i < Number(await engine.adapterCount()); i++) {
    const info = await engine.adapters(i);
    if (info.active && info.pathQuote) pathMask |= 1n << BigInt(i);
  }
  const cases = [
    ['USDC -> EURC', USDC, EURC, 1000000n],
    ['EURC -> USDC', EURC, USDC, 1000000n],
    ['native USDC -> EURC', ethers.ZeroAddress, EURC, 10n ** 18n],
  ];
  for (const [label, tokenIn, tokenOut, budget] of cases) {
    const start = Date.now();
    console.log(`${label}: discovering route`);
    const [, ceiling, route] = await engine.quoteNetWithOptions.staticCall(tokenIn, tokenOut, budget, pathMask, 1, { blockTag });
    assert(ceiling > 0n && route !== '0x', `${label}: no live route`);
    const target = ceiling / 2n;
    console.log(`${label}: sizing target ${target}`);
    const segments = ethers.AbiCoder.defaultAbiCoder().decode(['tuple(uint8 adapterIdx,uint16 bps,bytes data)[]'], route)[0];
    console.log('sources', segments.map(s => Number(s.adapterIdx)));
    const top = await quoter.quoteRouteNet.staticCall(tokenIn, tokenOut, budget, route, { blockTag });
    console.log('fixed route ceiling', String(top[1]));
    const [input, gross, net] = await quoter.quoteExactOutputOnRoute.staticCall(tokenIn, tokenOut, target, budget, route, { blockTag });
    assert(input > 0n && input < budget && net >= target, `${label}: target not met`);
    const replay = await quoter.quoteRouteNet.staticCall(tokenIn, tokenOut, input, route, { blockTag });
    assert.equal(replay[0], gross); assert.equal(replay[1], net);
    if (tokenIn === ethers.ZeroAddress) assert.equal(input % (10n ** 12n), 0n);
    console.log(JSON.stringify({ label, blockTag, budget: String(budget), target: String(target), input: String(input), net: String(net), ms: Date.now() - start }));
  }
  console.log('Live exact-output quote/replay checks passed (read-only).');
}
main().catch(e => { console.error(e.shortMessage || e.message, e.data || ''); process.exitCode = 1; });
