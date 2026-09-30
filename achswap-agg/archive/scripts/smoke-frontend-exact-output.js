// Runs the actual frontend routing module against live read-only eth_call.
const assert = require('node:assert/strict');
const path = require('path');
const { createRequire } = require('module');
const { ethers } = require('hardhat');
async function main() {
  const root = path.resolve(process.env.FRONTEND_DIR || path.join(__dirname, '../../..', 'achswapv3'));
  const requireFrontend = createRequire(path.join(root, 'package.json'));
  const { buildSync } = requireFrontend('esbuild');
  const compile = file => {
    const code = buildSync({ entryPoints: [path.join(root, file)], bundle: true, platform: 'node', format: 'cjs', write: false, logLevel: 'silent' }).outputFiles[0].text;
    const loaded = { exports: {} };
    new Function('require', 'module', 'exports', code)(requireFrontend, loaded, loaded.exports);
    return loaded.exports;
  };
  const { ARC_DEPLOYMENT: d } = compile('shared/deployment-config.js');
  assert.equal(Number((await ethers.provider.getNetwork()).chainId), d.chainId);
  const { getAggregatorQuoteExactOut } = compile('client/src/lib/smart-routing.ts');
  const U = { address: d.tokens.usdc, symbol: 'USDC', decimals: 6, chainId: d.chainId };
  const E = { address: d.tokens.eurc, symbol: 'EURC', decimals: 6, chainId: d.chainId };
  for (const [native, includeV4] of [[false, false], [false, true], [true, false], [true, true]]) {
    const inputToken = native ? { ...U, address: ethers.ZeroAddress, decimals: 18 } : U;
    const start = Date.now();
    const q = await getAggregatorQuoteExactOut(ethers.provider, d.contracts.aggregator, inputToken, E, 50000n, true, true, includeV4);
    assert(q && q.amountIn > 0n && q.aggregatorRouteData !== '0x');
    const engine = await ethers.getContractAt('AchQuoteEngine', d.contracts.aggregator.quoteEngine);
    const [, net] = await engine.quoteNetWithOptions.staticCall(inputToken.address, E.address, q.amountIn, q.sourceMask, q.maxSplits);
    assert(net >= q.amountOut);
    console.log(JSON.stringify({ native, includeV4, amountIn: String(q.amountIn), requestedOut: String(q.amountOut), replayNet: String(net), priceImpact: q.priceImpact, segments: q.aggregatorSegments.map(s => s.adapterIdx), ms: Date.now() - start }));
  }
}
main().catch(e => { console.error(e.shortMessage || e.message); process.exitCode = 1; });
