// Recover the historical factory constructor without modifying contract sources.
// Persist the compiler input only after its complete creation bytecode matches chain.
const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { JsonRpcProvider, keccak256 } = require('ethers');
async function main() {
  const root = path.resolve(__dirname, '..');
  const build = JSON.parse(fs.readFileSync(path.join(root, '../achswap-dex/artifacts/build-info/5cd8aa59ded3d9ade55d61d9f19186e5.json')));
  const source = 'contracts/v3-core/AchSwapV3Factory.sol';
  build.input.sources[source].content = build.input.sources[source].content
    .replace(/^[ \t]*feeAmountTickSpacing\[100000\] = 2000;\r?\n/m, '')
    .replace(/^[ \t]*emit FeeAmountEnabled\(100000, 2000\);\r?\n/m, '');
  const cache = await require('../../achswap-dex/node_modules/hardhat/internal/util/global-dir').getCompilersDir();
  const compiler = path.join(cache, 'windows-amd64/solc-windows-amd64-v0.7.6+commit.7338295f.exe');
  build.output = JSON.parse(execFileSync(compiler, ['--standard-json'], { input: JSON.stringify(build.input), maxBuffer: 30 * 1024 * 1024 }).toString());
  if (build.output.errors?.some(e => e.severity === 'error')) throw new Error('Compiler rejected recovered input');
  const bytecode = '0x' + build.output.contracts[source].AchSwapV3Factory.evm.bytecode.object;
  const manifest = JSON.parse(fs.readFileSync(path.join(root, '../achswap-dex/deployments/arcMainnet-achswap-v3.json')));
  const proof = manifest.deploymentProofs.find(p => p.contractName === 'AchSwapV3Factory');
  const tx = await new JsonRpcProvider('https://rpc.mainnet.arc.io').getTransaction(proof.transactionHash);
  if (tx.data.toLowerCase() !== bytecode.toLowerCase()) throw new Error('Recovered creation bytecode does not match deployment transaction');
  if (keccak256(bytecode) !== proof.creationBytecodeHash) throw new Error('Deployment manifest hash does not match');
  const output = path.join(root, 'reports/v3-factory-verification-build.json');
  fs.writeFileSync(output, JSON.stringify(build));
  console.log('Exact creation-bytecode match:', keccak256(bytecode));
  console.log('Recovered build:', output);
}
main().catch(e => { console.error(e.message); process.exitCode = 1; });
