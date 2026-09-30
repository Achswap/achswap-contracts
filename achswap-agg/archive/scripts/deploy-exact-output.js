const fs = require('fs');
const path = require('path');
const hre = require('hardhat');

async function main() {
  const { ethers, network } = hre;
  const recordPath = path.join(__dirname, '..', 'deployments', `${network.name}-exact-output-quoter.json`);
  const deployment = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'deployments', `${network.name}-aggregator-v3.json`), 'utf8'));
  const chain = await ethers.provider.getNetwork();
  if (Number(chain.chainId) !== deployment.chainId) throw new Error('Deployment chain mismatch');
  const engine = await ethers.getContractAt('AchQuoteEngine', deployment.contracts.quoteEngine);
  const router = await ethers.getContractAt('AchExecutionRouter', deployment.contracts.executionRouter);
  if ((await router.quoteEngine()).toLowerCase() !== engine.target.toLowerCase()) throw new Error('Router/engine mismatch');
  if ((await engine.feeController()).toLowerCase() !== deployment.contracts.feeController.toLowerCase()) throw new Error('Fee controller mismatch');
  const [signer] = await ethers.getSigners();
  const count = Number(await engine.adapterCount());
  console.log(JSON.stringify({ network: network.name, chainId: Number(chain.chainId), engine: engine.target, router: router.target, adapters: count, signer: signer?.address, balance: signer ? ethers.formatEther(await ethers.provider.getBalance(signer.address)) : null }));
  for (let i = 0; i < count; i++) {
    const info = await engine.adapters(i);
    console.log(`adapter ${i}: ${info.adapter} active=${info.active} pathQuote=${info.pathQuote}`);
  }
  if (process.env.DEPLOY_EXACT_OUTPUT !== '1') return;
  if (!signer) throw new Error('No configured signer');
  if (fs.existsSync(recordPath)) throw new Error('Deployment record already exists');
  const factory = await ethers.getContractFactory('AchExactOutputQuoter');
  const quoter = await factory.deploy(engine.target);
  const receipt = await quoter.deploymentTransaction().wait();
  const address = await quoter.getAddress();
  if ((await quoter.quoteEngine()).toLowerCase() !== engine.target.toLowerCase()) throw new Error('Quoter binding mismatch');
  const code = await ethers.provider.getCode(address);
  const artifact = await hre.artifacts.readArtifact('AchExactOutputQuoter');
  const record = {
    schemaVersion: 1, network: network.name, chainId: Number(chain.chainId),
    contracts: { exactOutputQuoter: address },
    dependencies: { quoteEngine: engine.target, executionRouter: router.target, feeController: deployment.contracts.feeController },
    deploymentProof: { transactionHash: receipt.hash, blockNumber: receipt.blockNumber, gasUsed: receipt.gasUsed.toString(), runtimeCodeHash: ethers.keccak256(code) },
    compiler: { version: '0.8.24', optimizerRuns: 200, viaIR: true, evmVersion: 'cancun' },
    creationBytecodeHash: ethers.keccak256(artifact.bytecode),
    deployedAt: new Date().toISOString(),
  };
  fs.writeFileSync(recordPath, JSON.stringify(record, null, 2) + '\n', { flag: 'wx' });
  console.log(JSON.stringify(record, null, 2));
}
main().catch(e => { console.error(e.shortMessage || e.message); process.exitCode = 1; });
