// Read-only live smoke: quotes, eth_call and eth_estimateGas only. Never broadcasts.
const fs = require('node:fs');
const path = require('node:path');
const hre = require('hardhat');
const { ethers } = hre;
const abi = ethers.AbiCoder.defaultAbiCoder();
const FILE = path.join(__dirname, '../deployments/arcMainnet-route-executor-v1.json');
const OUTPUT = path.join(__dirname, '../reports/route-executor-live-validation.json');
const ALIAS = '0x3600000000000000000000000000000000000000';
const SCALE = 1000000000000n;
const AMOUNT6 = 10000n; // 0.01 native USDC
const AMOUNT18 = AMOUNT6 * SCALE;
const KEY = 'tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)';
const BRANCH = 'tuple(uint256 amountIn,tuple(uint16 adapterId,address tokenOut,bytes data)[] steps)[]';
const CANDIDATES = [
  ['EURC', '0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1'],
  ['401K', '0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa'],
  ['pUSDC', '0x30B55a16093F6c75a2D998D226EF6CEEdc08344E'],
  ['KTEST', '0x7555A09d2a6798fd863C014d54226E15b45B5085'],
];
let stage = 'deployment manifest';
const errorCode = error => /^[A-Z0-9_]+$/.test(String(error.code)) ? error.code : 'CHECK_FAILED';

async function main() {
  if (!fs.existsSync(FILE)) { console.log('Waiting: deployment manifest does not yet exist.'); return; }
  const record = JSON.parse(fs.readFileSync(FILE, 'utf8'));
  if (!record.contracts.executor?.address) { console.log('Waiting: executor not yet deployed.'); return; }
  const provider = ethers.provider;
  stage = 'live network';
  if ((await provider.getNetwork()).chainId !== 5042n) throw new Error('Wrong chain');
  const block = await provider.getBlock('latest');
  const [signer] = await ethers.getSigners();
  if (!signer) throw new Error('Public sender unavailable');
  const executor = await ethers.getContractAt('AchRouteExecutor', record.contracts.executor.address, signer);
  const at = { blockTag: block.number };
  if (await executor.paused(at)) { console.log(`Waiting: executor remains paused at block ${block.number}.`); return; }
  const config = await executor.feeConfig(at);
  if (config.protocolFeeRecipient.toLowerCase() !== record.protocolFeeRecipient.toLowerCase()
      || config.protocolFeeBps !== 25n || await executor.nativeAlias(at) !== ALIAS
      || await executor.nativeScale(at) !== SCALE) throw new Error('Live config mismatch');
  const nativeId = record.nativeAdapterId;
  const conversion = () => [nativeId, ALIAS, '0x'];
  const results = [];
  const attempts = [];
  const coveredSources = new Map();
  async function simulate(label, tokenOut, grossQuote, branches, partnerBps = 0) {
    stage = `simulate ${label}`;
    const netQuote = grossQuote - grossQuote * config.protocolFeeBps / 10000n - grossQuote * BigInt(partnerBps) / 10000n;
    const minOut = netQuote * 98n / 100n || 1n;
    const request = [ethers.ZeroAddress, tokenOut, signer.address, AMOUNT18, minOut, block.timestamp + 1200, config.version];
    const partner = [partnerBps ? signer.address : ethers.ZeroAddress, partnerBps];
    const route = abi.encode(['uint8', BRANCH], [1, branches]);
    try {
      const netOut = await executor.execute.staticCall(request, partner, route, { ...at, value: AMOUNT18, gasLimit: 8000000 });
      if (netOut !== netQuote) throw new Error('Net amount differs from pinned quote');
      const gas = await executor.execute.estimateGas(request, partner, route, { value: AMOUNT18 });
      const result = { label, tokenOut, inputNativeWei: AMOUNT18, grossQuote, netQuote, minOut, actualNetOut: netOut,
        estimatedGas: gas, partnerBps, routeHash: ethers.keccak256(route), success: true };
      results.push(result);
      console.log(`${label}: net=${netOut}; gas=${gas}; eth_call only`);
      return true;
    } catch (error) {
      results.push({ label, tokenOut, success: false, errorCode: errorCode(error) });
      console.log(`${label}: simulation failed (${errorCode(error)})`);
      return false;
    }
  }
  await simulate('NATIVE_ALIAS conversion + partner rebate', ALIAS, AMOUNT6, [[AMOUNT18, [conversion()]]], 15);
  for (const source of record.sources) {
    const registration = await executor.adapters(source.adapterId, at);
    if (!registration.active) throw new Error('Inactive source');
    const old = new ethers.Contract(source.legacyAdapter, ['function quote(address,address,uint256) returns(uint256,bytes)', 'function quoteOnPath(address,address,uint256,bytes) returns(uint256)'], provider);
    let covered = false;
    for (const [symbol, tokenOut] of CANDIDATES) {
      if (await provider.getCode(tokenOut, block.number) === '0x') continue;
      const inputModes = source.protocol === 'V4' ? [ethers.ZeroAddress, ALIAS] : [ALIAS];
      for (const quoteInput of inputModes) {
        stage = `quote ${source.name} ${symbol}`;
        try {
          let grossQuote = 0n;
          let payload = '0x';
          try {
            [grossQuote, payload] = await old.quote.staticCall(quoteInput, tokenOut, quoteInput === ALIAS ? AMOUNT6 : AMOUNT18,
              { ...at, gasLimit: 12000000 });
          } catch (error) {
            if (source.protocol !== 'V3') throw error;
          }
          // A legacy search failure must not prevent checking a known V3 path.
          if (!grossQuote && source.protocol === 'V3') {
            for (const fee of [100, 500, 3000, 10000]) {
              const fixed = abi.encode(['address[]', 'uint24[]', 'tuple(uint24 fee,uint16 bps)[]'], [[quoteInput, tokenOut], [fee], []]);
              try {
                const out = await old.quoteOnPath.staticCall(quoteInput, tokenOut, AMOUNT6, fixed, {...at, gasLimit: 1500000});
                if (out > grossQuote) { grossQuote = out; payload = fixed; }
              } catch { /* This fee tier has no usable quote. */ }
            }
          }
          if (!grossQuote) { attempts.push({ source: source.name, symbol, quoteInput, status: 'no quote' }); continue; }
          let branches;
          if (source.protocol === 'V2') {
            const [tokens] = abi.decode(['address[]'], payload);
            branches = [[AMOUNT18, [conversion(), [source.adapterId, tokenOut, abi.encode(['address[]'], [Array.from(tokens)])]]]];
          } else if (source.protocol === 'V3') {
            const [tokens, fees, slices] = abi.decode(['address[]', 'uint24[]', 'tuple(uint24 fee,uint16 bps)[]'], payload);
            if (slices.length > 1) {
              if (tokens.length !== 2) throw new Error('Invalid legacy split path');
              let remaining = AMOUNT6;
              branches = Array.from(slices, (slice, index) => {
                const amount = index === slices.length - 1 ? remaining : AMOUNT6 * slice.bps / 10000n;
                remaining -= amount;
                return [amount * SCALE, [conversion(), [source.adapterId, tokenOut, abi.encode(['uint24'], [slice.fee])]]];
              });
            } else {
              const steps = [conversion()];
              for (let i = 0; i < fees.length; i++) steps.push([source.adapterId, tokens[i + 1], abi.encode(['uint24'], [fees[i]])]);
              branches = [[AMOUNT18, steps]];
            }
          } else {
            const [data] = abi.decode([`tuple(${KEY} key,bool zeroForOne,uint160 sqrtPriceLimitX96,uint256 amountIn,address recipient,bool isQuote)`], payload);
            const v4Payload = abi.encode([KEY, 'bool', 'uint160', 'bytes'], [data.key, data.zeroForOne, data.sqrtPriceLimitX96, '0x']);
            const steps = quoteInput === ALIAS ? [conversion()] : [];
            steps.push([source.adapterId, tokenOut, v4Payload]);
            branches = [[AMOUNT18, steps]];
          }
          covered = await simulate(`${source.name}: ${quoteInput === ALIAS ? 'native→alias→' : 'native→'}${symbol}`, tokenOut, grossQuote, branches);
          if (covered) coveredSources.set(source.name, {source, old, tokenOut, grossQuote, payload});
          attempts.push({ source: source.name, symbol, quoteInput, status: covered ? 'covered' : 'execution failed' });
          if (covered) break;
        } catch (error) { attempts.push({ source: source.name, symbol, quoteInput, status: 'quote/encoding failed', errorCode: errorCode(error) }); }
      }
      if (covered) break;
    }
    if (!covered) console.log(`${source.name}: no successful simulation from configured candidate tokens.`);
  }
  const v2 = coveredSources.get('ACHSWAP_V2');
  const v3 = coveredSources.get('ACHSWAP_V3');
  if (v2 && v3 && v2.tokenOut === v3.tokenOut) {
    stage = 'mixed and split route validation';
    const [, fees, slices] = abi.decode(['address[]', 'uint24[]', 'tuple(uint24 fee,uint16 bps)[]'], v3.payload);
    const fee = fees.length ? fees[0] : slices[0].fee;
    const forward = abi.encode(['address[]', 'uint24[]', 'tuple(uint24 fee,uint16 bps)[]'], [[ALIAS, v3.tokenOut], [fee], []]);
    const reverse = abi.encode(['address[]', 'uint24[]', 'tuple(uint24 fee,uint16 bps)[]'], [[v3.tokenOut, ALIAS], [fee], []]);
    const q2 = await v2.old.quoteOnPath.staticCall(ALIAS, v2.tokenOut, 6000n, v2.payload, {...at, gasLimit: 1500000});
    const q3 = await v3.old.quoteOnPath.staticCall(ALIAS, v3.tokenOut, 4000n, forward, {...at, gasLimit: 1500000});
    await simulate('60% AchSwap V2 + 40% AchSwap V3; partner 15 BPS', v2.tokenOut, q2 + q3, [
      [6000n * SCALE, [conversion(), [v2.source.adapterId, v2.tokenOut, v2.payload]]],
      [4000n * SCALE, [conversion(), [v3.source.adapterId, v3.tokenOut, abi.encode(['uint24'], [fee])]]],
    ], 15);
    const back = await v3.old.quoteOnPath.staticCall(v3.tokenOut, ALIAS, v2.grossQuote, reverse, {...at, gasLimit: 1500000});
    // Round-trip is an interoperability test, not an economically recommended route.
    await simulate('V2→V3 mixed hops + both native conversions; partner 15 BPS', ALIAS, back, [[AMOUNT18, [
      conversion(), [v2.source.adapterId, v2.tokenOut, v2.payload],
      [v3.source.adapterId, ALIAS, abi.encode(['uint24'], [fee])],
      [nativeId, ethers.ZeroAddress, '0x'], conversion(),
    ]]], 15);
  }
  const report = { chainId: 5042, executor: executor.target, blockNumber: block.number, blockHash: block.hash,
    timestamp: block.timestamp, feeConfigVersion: config.version, sender: signer.address,
    nativeAmountWei: AMOUNT18, note: 'Only eth_call and eth_estimateGas; estimates use latest state and quotes/calls use the recorded block.', results, attempts };
  fs.mkdirSync(path.dirname(OUTPUT), { recursive: true });
  fs.writeFileSync(OUTPUT, JSON.stringify(report, (_, value) => typeof value === 'bigint' ? value.toString() : value, 2) + '\n');
  console.log(`Public validation report: ${OUTPUT}`);
  if (!results[0]?.success || results.some(result => !result.success)) process.exitCode = 1;
}
main().catch(error => {
  console.error(`Read-only validation stopped at ${stage} (${errorCode(error)}); provider credentials are never logged.`);
  process.exitCode = 1;
});
