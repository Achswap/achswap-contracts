// Arc Etherscan V2 source verification. Key is supplied via environment or stdin,
// never persisted in reports. Uses original deployment build inputs.
const fs = require('fs');
const path = require('path');
const { AbiCoder } = require('ethers');
const { CONTRACTS, AGG, DEX } = require('./verify-mainnet');
const key = process.env.ETHERSCAN_API_KEY || fs.readFileSync(0, 'utf8').trim();
const reportPath = path.join(AGG, 'reports/etherscan-verification.json');
const previous = fs.existsSync(reportPath) ? JSON.parse(fs.readFileSync(reportPath, 'utf8')) : { contracts: [] };
const report = { chainId: 5042, explorer: 'https://arc.etherscan.io', checkedAt: new Date().toISOString(), contracts: [] };
const pause = ms => new Promise(r => setTimeout(r, ms));
function save() { fs.writeFileSync(reportPath, JSON.stringify(report, null, 2) + '\n'); }
async function api(action, values = {}, post = false) {
  const params = new URLSearchParams({ chainid: '5042', module: 'contract', action, apikey: key, ...values });
  const res = await fetch('https://api.etherscan.io/v2/api' + (post ? '?chainid=5042&apikey=' + encodeURIComponent(key) : '?' + params), {
    method: post ? 'POST' : 'GET', ...(post ? { body: params } : {}), signal: AbortSignal.timeout(30000)
  });
  if (!res.ok) throw new Error(`Etherscan HTTP ${res.status}`);
  return res.json();
}
async function main() {
  if (!key) throw new Error('Provide ETHERSCAN_API_KEY or key on stdin');
  const only = process.env.ONLY_CONTRACT;
  const entries = only ? CONTRACTS.filter(c => c[0].toLowerCase() === only.toLowerCase()) : CONTRACTS;
  for (const [label, project, buildFile, fqn, address, license, types, values] of entries) {
    const row = { label, address, status: 'pending' };
    report.contracts.push(row);
    try {
      const existing = await api('getsourcecode', { address });
      if (existing.status !== '1') throw new Error(String(existing.result));
      if (existing.result[0]?.SourceCode) {
        row.status = 'verified'; row.name = existing.result[0].ContractName;
      } else if (previous.contracts.find(r => r.address === address && r.status === 'pending' && r.guid)) {
        row.guid = previous.contracts.find(r => r.address === address && r.status === 'pending' && r.guid).guid;
      } else {
        const root = project === 'dex' ? DEX : AGG;
        let buildPath = path.join(root, 'artifacts/build-info', buildFile);
        const recoveredFactory = path.join(AGG, 'reports/v3-factory-verification-build.json');
        if (label === 'V3Factory' && fs.existsSync(recoveredFactory)) buildPath = recoveredFactory;
        if (!fs.existsSync(buildPath)) {
          const [source, name] = fqn.split(':');
          const debugPath = path.join(root, 'artifacts', source, `${name}.dbg.json`);
          const debug = JSON.parse(fs.readFileSync(debugPath, 'utf8'));
          buildPath = path.resolve(path.dirname(debugPath), debug.buildInfo);
        }
        const build = JSON.parse(fs.readFileSync(buildPath));
        row.buildFile = path.basename(buildPath);
        const licenses = { none: '1', gnu_gpl_v2: '4', gnu_gpl_v3: '5', bsl_1_1: '14' };
        const submitted = await api('verifysourcecode', {
          contractaddress: address, sourceCode: JSON.stringify(build.input),
          codeformat: 'solidity-standard-json-input', contractname: fqn,
          compilerversion: 'v' + build.solcLongVersion.replace(/^v/, ''),
          constructorArguements: types.length ? AbiCoder.defaultAbiCoder().encode(types, values).slice(2) : '',
          licenseType: licenses[license] || '1'
        }, true);
        row.submission = submitted;
        if (submitted.status !== '1') throw new Error(String(submitted.result));
        row.guid = submitted.result; save();
        console.log(`${label}: submitted ${row.guid}`);
        for (let attempt = 0; attempt < 1; attempt++) {
          await pause(5000);
          const result = await api('checkverifystatus', { guid: row.guid });
          row.verification = result;
          if (/pending|queue/i.test(String(result.result))) continue;
          if (result.status !== '1') throw new Error(String(result.result));
          row.status = 'verified'; break;
        }
        if (row.status !== 'verified') row.status = 'pending';
      }
    } catch (error) { row.status = 'failed'; row.error = error.message.replaceAll(key, '[redacted]'); }
    save(); console.log(`${label}: ${row.status}${row.error ? ' — ' + row.error : ''}`);
    // Stop on account/chain failures instead of repeating the same request.
    if (row.error && /invalid api|missing api|not supported|free api access|upgrade.*plan/i.test(row.error)) break;
    await pause(400);
  }
  for (let round = 0; round < 36 && report.contracts.some(r => r.status === 'pending' && r.guid); round++) {
    await pause(5000);
    for (const row of report.contracts.filter(r => r.status === 'pending' && r.guid)) {
      const result = await api('checkverifystatus', { guid: row.guid });
      row.verification = result;
      if (/pending|queue/i.test(String(result.result))) { await pause(400); continue; }
      row.status = result.status === '1' ? 'verified' : 'failed';
      if (row.status === 'failed') row.error = String(result.result);
      console.log(`${row.label}: ${row.status}${row.error ? ' — ' + row.error : ''}`);
      save(); await pause(400);
    }
  }
  save();
  console.log(`Verified ${report.contracts.filter(r => r.status === 'verified').length}/${entries.length}; report: ${reportPath}`);
  if (report.contracts.length !== entries.length || report.contracts.some(r => r.status !== 'verified')) process.exitCode = 1;
}
main().catch(e => { console.error(e.message.replaceAll(key, '[redacted]')); process.exitCode = 1; });
