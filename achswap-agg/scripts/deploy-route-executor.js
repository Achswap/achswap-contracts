// Resumable deployment. Defaults to read-only preflight; broadcast requires
// ROUTE_EXECUTOR_BROADCAST=1. Activation is a separate, explicit invocation.
const fs = require('node:fs');
const path = require('node:path');
const hre = require('hardhat');
const { ethers } = hre;
const FILE = path.join(__dirname, '../deployments/arcMainnet-route-executor-v1.json');
const SAFE = ethers.getAddress('0x0dbd33291b0bc85e75465d0d7f261b4cf758bcf0');
const ALIAS = '0x3600000000000000000000000000000000000000';
const SCALE = 1000000000000n;
const SPECS = [
  [0, 1, 'UNISWAP_V2', 'V2', 0], [2, 3, 'UNISWAP_V4', 'V4', 0],
  [3, 4, 'ACHSWAP_V2', 'V2', 0], [7, 8, 'UNISWAP_V3', 'V3', 2],
  [8, 9, 'ACHSWAP_V3', 'V3', 1], [9, 10, 'SYNTHRA_V3', 'V3', 2],
  [11, 12, 'UNITFLOW_V3', 'V3', 1],
];
const save = (record) => {
  fs.writeFileSync(FILE + '.tmp', JSON.stringify(record, (_, v) => typeof v === 'bigint' ? v.toString() : v, 2) + '\n');
  fs.renameSync(FILE + '.tmp', FILE);
};
let stage = 'preflight';
async function main() {
  const provider = ethers.provider;
  if ((await provider.getNetwork()).chainId !== 5042n) throw new Error('Wrong chain');
  const [signer] = await ethers.getSigners();
  if (!signer) throw new Error('Signer unavailable');
  const safe = new ethers.Contract(SAFE, ['function getThreshold() view returns(uint256)', 'function getOwners() view returns(address[])'], provider);
  if (await safe.getThreshold() < 2n || (await safe.getOwners()).length < 2) throw new Error('Safe verification');
  const usdc = new ethers.Contract(ALIAS, ['function decimals() view returns(uint8)', 'function balanceOf(address) view returns(uint256)'], provider);
  const block = await provider.getBlockNumber();
  const balance = await provider.getBalance(signer.address, block);
  if (await usdc.decimals() !== 6n || await usdc.balanceOf(signer.address, {blockTag: block}) !== balance / SCALE) throw new Error('Native alias verification');
  const legacy = JSON.parse(fs.readFileSync(path.join(__dirname, '../deployments/arcMainnet-aggregator-v3.json'), 'utf8'));
  const engine = new ethers.Contract(legacy.contracts.quoteEngine, ['function adapters(uint256) view returns(address adapter,bool active,bool feeless,bool pathQuote)'], provider);
  const sources = [];
  for (const [adapterIdx, adapterId, name, protocol, routerModel] of SPECS) {
    stage = `inspect ${name}`;
    const old = await engine.adapters(adapterIdx);
    if (!old.active) throw new Error('Source inactive');
    const adapter = new ethers.Contract(old.adapter, ['function router() view returns(address)', 'function factory() view returns(address)', 'function poolManager() view returns(address)'], provider);
    const source = {adapterIdx, adapterId, name, protocol, routerModel, legacyAdapter: old.adapter};
    if (protocol === 'V4') source.poolManager = await adapter.poolManager();
    else {
      source.router = await adapter.router(); source.factory = await adapter.factory();
      const router = new ethers.Contract(source.router, ['function factory() view returns(address)', 'function factoryV3() view returns(address)'], provider);
      let actualFactory;
      try { actualFactory = await router.factory(); } catch { actualFactory = await router.factoryV3(); }
      if (actualFactory.toLowerCase() !== source.factory.toLowerCase()) throw new Error('Router factory mismatch');
    }
    for (const address of [source.router, source.factory, source.poolManager].filter(Boolean)) {
      if (await provider.getCode(address) === '0x') throw new Error('Missing dependency');
    }
    sources.push(source);
  }
  const gasPrice = ((await provider.getFeeData()).gasPrice ?? 22000000000n) * 12n / 10n;
  if (gasPrice > 50000000000n) throw new Error('Gas price exceeds deployment cap');
  const broadcast = process.env.ROUTE_EXECUTOR_BROADCAST === '1';
  const record = fs.existsSync(FILE) ? JSON.parse(fs.readFileSync(FILE, 'utf8')) : {
    schemaVersion: 1, release: 'route-executor-v1', chainId: 5042, deployer: signer.address,
    protocolFeeRecipient: SAFE, initialProtocolFeeBps: 25, nativeAlias: ALIAS, nativeScale: String(SCALE),
    nativeAdapterId: 13, sources, contracts: {}, transactions: [], activated: false,
  };
  if (record.deployer !== signer.address || record.protocolFeeRecipient !== SAFE || record.initialProtocolFeeBps !== 25) throw new Error('Manifest config mismatch');
  // Conservative full-release cap includes registration and activation, with
  // extra native USDC retained for runtime validation and admin operations.
  const budget = 22000000n * gasPrice + ethers.parseEther('0.08');
  console.log(JSON.stringify({mode: broadcast ? 'broadcast' : 'preflight', block, deployer: signer.address, balanceWei: String(balance), conservativeBudgetWei: String(budget), gasPriceWei: String(gasPrice), sources}, null, 2));
  if (!broadcast) return;
  if (!Object.keys(record.contracts).length && balance < budget) throw new Error('Insufficient deployment budget');
  async function deploy(key, contractName, args) {
    stage = `deploy ${key}`;
    const artifact = await hre.artifacts.readArtifact(contractName);
    const artifactHash = ethers.keccak256(artifact.bytecode);
    let entry = record.contracts[key];
    if (entry) {
      if (entry.artifactHash !== artifactHash || JSON.stringify(entry.args) !== JSON.stringify(args.map(String))) throw new Error('Resume artifact or arguments changed');
      const receipt = await provider.getTransactionReceipt(entry.transactionHash);
      if (!receipt || receipt.status !== 1) throw new Error('Prior deployment failed or pending');
      const code = await provider.getCode(entry.address);
      if (code === '0x' || (entry.runtimeCodeHash && entry.runtimeCodeHash !== ethers.keccak256(code))) throw new Error('Resume runtime mismatch');
      entry.runtimeCodeHash = ethers.keccak256(code); entry.blockNumber = receipt.blockNumber; save(record);
      return ethers.getContractAt(contractName, entry.address, signer);
    }
    const factory = await ethers.getContractFactory(contractName, signer);
    const txData = await factory.getDeployTransaction(...args);
    const estimate = await provider.estimateGas({...txData, from: signer.address});
    if (await provider.getBalance(signer.address) < estimate * gasPrice * 12n / 10n + ethers.parseEther('0.025')) throw new Error('Insufficient gas reserve');
    const contract = await factory.deploy(...args, {gasPrice, gasLimit: estimate * 12n / 10n});
    entry = {contractName, address: await contract.getAddress(), transactionHash: contract.deploymentTransaction().hash, artifactHash, args: args.map(String)};
    record.contracts[key] = entry; save(record); // journal before waiting
    const receipt = await contract.deploymentTransaction().wait();
    if (receipt.status !== 1) throw new Error('Deployment failed');
    entry.blockNumber = receipt.blockNumber; entry.gasUsed = String(receipt.gasUsed);
    entry.runtimeCodeHash = ethers.keccak256(await provider.getCode(entry.address)); save(record);
    console.log(`${key}: ${entry.address}`);
    return contract;
  }
  async function send(label, action) {
    stage = label;
    const tx = await action({gasPrice}); record.transactions.push({label, hash: tx.hash}); save(record);
    const receipt = await tx.wait(); if (receipt.status !== 1) throw new Error('Configuration transaction failed');
    Object.assign(record.transactions.at(-1), {blockNumber: receipt.blockNumber, gasUsed: String(receipt.gasUsed)}); save(record);
  }
  const executor = await deploy('executor', 'AchRouteExecutor', [SAFE, 25, ALIAS, SCALE]);
  const config = await executor.feeConfig();
  if (config.protocolFeeRecipient !== SAFE || config.protocolFeeBps !== 25n || config.version !== 1n) throw new Error('Executor fee config mismatch');
  for (const source of sources) {
    const name = `Ach${source.protocol}ExecutionAdapter`;
    const args = source.protocol === 'V4' ? [executor.target, source.poolManager, signer.address]
      : source.protocol === 'V3' ? [executor.target, source.router, source.factory, source.routerModel]
        : [executor.target, source.router, source.factory];
    const adapter = await deploy(source.name, name, args);
    const current = await executor.adapters(source.adapterId);
    if (current.implementation === ethers.ZeroAddress) await send(`register ${source.name}`, (opts) => executor.addInitialAdapter(source.adapterId, adapter.target, opts));
    else if (current.implementation !== adapter.target || !current.active) throw new Error('Registry mismatch');
  }
  const native = await deploy('NATIVE_ALIAS', 'AchNativeAliasAdapter', [executor.target, ALIAS, SCALE]);
  const registered = await executor.adapters(13);
  if (registered.implementation === ethers.ZeroAddress) await send('register native alias', (opts) => executor.addInitialAdapter(13, native.target, opts));
  else if (registered.implementation !== native.target || !registered.active) throw new Error('Native registry mismatch');
  if (process.env.ROUTE_EXECUTOR_ACTIVATE === '1' && await executor.paused()) await send('activate', (opts) => executor.activate(opts));
  record.activated = !(await executor.paused());
  record.owner = await executor.owner(); record.pendingOwner = await executor.pendingOwner();
  record.validatedAtBlock = await provider.getBlockNumber(); save(record);
  console.log(`Deployment verified; activated=${record.activated}; manifest=${FILE}`);
}
main().catch((error) => {
  const code = /^[A-Z0-9_]+$/.test(String(error.code)) ? error.code : 'CHECK_FAILED';
  console.error(`Stopped at ${stage} (${code}). Inspect the journal before retrying; no provider credentials are logged.`);
  process.exitCode = 1;
});
