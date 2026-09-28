// Read-only evidence collection; no signer, key, environment file or transactions.
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { JsonRpcProvider, Contract, keccak256 } = require('ethers');
const root = path.resolve(__dirname, '../..');
const manifest = JSON.parse(fs.readFileSync(path.join(root, 'deployments/arcMainnet-route-executor-v1.json')));
const provider = new JsonRpcProvider('https://rpc.mainnet.arc.io');
async function main() {
  const block = await provider.getBlock(22013516);
  const at = { blockTag: block.number };
  const artifact = JSON.parse(fs.readFileSync(path.join(root, 'artifacts/src/AchRouteExecutor.sol/AchRouteExecutor.json')));
  const executor = new Contract(manifest.contracts.executor.address, artifact.abi, provider);
  const result = { chainId: Number((await provider.getNetwork()).chainId), blockNumber: block.number,
    blockHash: block.hash, timestamp: block.timestamp, contracts: [], sources: [], limitations: [
      'Historical hook and pending-adapter event inventory was not completed; no claim is made that no additional hooks or pending IDs exist.',
      'Runtime hashes are compared to the deployment journal; local creation artifact hashes are also checked.'
    ] };
  if (result.chainId !== 5042) throw new Error('Wrong chain');
  for (const [label, entry] of Object.entries(manifest.contracts)) {
    const code = await provider.getCode(entry.address, block.number);
    const source = entry.contractName === 'AchRouteExecutor' ? 'src/AchRouteExecutor.sol' : `src/execution/${entry.contractName}.sol`;
    const local = JSON.parse(fs.readFileSync(path.join(root, 'artifacts', source, `${entry.contractName}.json`)));
    const row = { label, address: entry.address, runtimeCodeHash: keccak256(code),
      runtimeMatchesManifest: keccak256(code) === entry.runtimeCodeHash,
      creationArtifactMatchesManifest: keccak256(local.bytecode) === entry.artifactHash };
    if (label !== 'executor') {
      const id = label === 'NATIVE_ALIAS' ? 13 : manifest.sources.find(s => s.name === label).adapterId;
      const registry = await executor.adapters(id, at);
      const pending = await executor.pendingAdapters(id, at);
      Object.assign(row, { id, active: registry.active, implementation: registry.implementation,
        registryMatchesManifest: registry.implementation.toLowerCase() === entry.address.toLowerCase(),
        pendingImplementation: pending.implementation, pendingValidAt: pending.validAt });
    }
    result.contracts.push(row);
  }
  const config = await executor.feeConfig(at);
  result.executor = { owner: await executor.owner(at), pendingOwner: await executor.pendingOwner(at),
    paused: await executor.paused(at), initialized: await executor.initialized(at),
    feeRecipient: config.protocolFeeRecipient, feeBps: config.protocolFeeBps, version: config.version,
    nativeAlias: await executor.nativeAlias(at), nativeScale: await executor.nativeScale(at),
    pendingFeeBps: await executor.pendingProtocolFeeBps(at), pendingFeeValidAt: await executor.pendingProtocolFeeValidAt(at),
    pendingRecipient: await executor.pendingProtocolFeeRecipient(at), pendingRecipientValidAt: await executor.pendingRecipientValidAt(at) };
  result.executor.ownerHasCode = (await provider.getCode(result.executor.owner, block.number)) !== '0x';
  const v4 = new Contract(manifest.contracts.UNISWAP_V4.address,
    ['function owner() view returns(address)', 'function pendingOwner() view returns(address)'], provider);
  result.v4 = { owner: await v4.owner(at), pendingOwner: await v4.pendingOwner(at) };
  const files = ['src/AchRouteExecutor.sol', 'src/interfaces/IShared.sol',
    ...fs.readdirSync(path.join(root, 'src/execution')).filter(f => f.endsWith('.sol')).map(f => 'src/execution/' + f)];
  for (const file of files) result.sources.push({ path: file,
    sha256: crypto.createHash('sha256').update(fs.readFileSync(path.join(root, file))).digest('hex') });
  const safe = new Contract(config.protocolFeeRecipient,
    ['function VERSION() view returns(string)', 'function getThreshold() view returns(uint256)', 'function getOwners() view returns(address[])'], provider);
  result.safe = { address: config.protocolFeeRecipient, version: await safe.VERSION(at),
    threshold: await safe.getThreshold(at), ownerCount: (await safe.getOwners(at)).length };
  fs.writeFileSync(path.join(__dirname, 'snapshot.json'), JSON.stringify(result, (_, v) => typeof v === 'bigint' ? v.toString() : v, 2) + '\n');
  console.log('Snapshot saved. All runtime and creation artifact hashes match:',
    result.contracts.every(c => c.runtimeMatchesManifest && c.creationArtifactMatchesManifest));
}
main().catch(e => { console.error(e.code || e.message); process.exitCode = 1; });
