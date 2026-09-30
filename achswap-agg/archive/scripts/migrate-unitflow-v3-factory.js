// Migrate the UNITFLOW_V3 source to a new UnitFlow DEX deployment.
// The old adapter (slot 10) points at the retired factory/router/quoter; this
// deploys AchV3LegacyQuoterNativeTokenAdapter against the NEW factory/router/
// quoter from the environment, registers it, and deactivates the old slot.
//
// Env (via ENV_FILE=.env.unitflow-v3-new, see .env.unitflow-v3-new.example):
//   V3_ROUTER / V3_FACTORY / V3_QUOTER = NEW UnitFlow addresses
//   NATIVE_ASSET / NATIVE_SCALE         = 0x3600...0000 / 1000000000000
// Phases (same two-step pattern as upgrade-v3-quote-gas.js):
//   MIGRATE_UNITFLOW_CONFIRM=DEPLOY   stages + configures the candidate (no registry change)
//   MIGRATE_UNITFLOW_CONFIRM=ACTIVATE  registers the candidate and deactivates slot 10
// Without the gate this only prints status.
const fs = require('fs');
const path = require('path');
const assert = require('node:assert/strict');
const { ethers, network } = require('hardhat');

const SOURCE_ID = 'UNITFLOW_V3';
const CONTRACT_NAME = 'AchV3LegacyQuoterNativeTokenAdapter';

function requiredAddress(value, name) {
  if (!ethers.isAddress(value || '') || value === ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return ethers.getAddress(value);
}

async function requireCode(address, label) {
  if (await ethers.provider.getCode(address) === '0x') {
    throw new Error(`${label} has no contract code at ${address}`);
  }
}

async function main() {
  const dir = path.join(__dirname, '../deployments');
  const manifestPath = path.join(dir, `${network.name}-aggregator-v3.json`);
  const d = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  assert.equal(Number((await ethers.provider.getNetwork()).chainId), d.chainId);
  assert.equal(network.name, 'arcMainnet', 'This migration targets arcMainnet only');

  const source = d.extraSources.find((s) => s.sourceId === SOURCE_ID && s.kind === 'v3');
  assert(source, 'UNITFLOW_V3 extra source not found in deployment manifest');
  assert.equal(source.adapterContract, CONTRACT_NAME, 'UNITFLOW_V3 adapter contract mismatch');

  const [signer] = await ethers.getSigners();
  assert(signer, 'No deployment signer configured');
  const engine = await ethers.getContractAt('AchQuoteEngine', d.contracts.quoteEngine);
  assert.equal(await engine.owner(), signer.address, 'Signer is not QuoteEngine owner');

  const old = await ethers.getContractAt(CONTRACT_NAME, source.adapter);
  assert.equal(await old.owner(), signer.address, 'Signer is not old adapter owner');
  assert.equal(await old.routerModel(), 1n, 'Old adapter must use the legacy router model');
  assert.equal(await old.quoterModel(), 1n, 'Old adapter must use the legacy quoter model');

  const count = Number(await engine.adapterCount());
  let oldIndex = -1;
  for (let i = 0; i < count; i++) {
    if ((await engine.adapters(i)).adapter === old.target) oldIndex = i;
  }
  assert(oldIndex >= 0, 'Old adapter not found in engine registry');
  assert.equal(oldIndex, source.adapterIndex, 'Manifest adapterIndex does not match registry');
  const metadata = await engine.adapterMetadata(oldIndex);

  // New DEX addresses come from the environment so the same script serves any
  // future redeployment without edits. They must differ from the retired set.
  const newRouter = requiredAddress(process.env.V3_ROUTER, 'V3_ROUTER (new UnitFlow router)');
  const newFactory = requiredAddress(process.env.V3_FACTORY, 'V3_FACTORY (new UnitFlow factory)');
  const newQuoter = requiredAddress(process.env.V3_QUOTER, 'V3_QUOTER (new legacy quoter)');
  const nativeAsset = requiredAddress(
    process.env.NATIVE_ASSET || '0x3600000000000000000000000000000000000000',
    'NATIVE_ASSET',
  );
  const nativeScale = BigInt(process.env.NATIVE_SCALE || '1000000000000');
  assert(nativeScale > 0n, 'NATIVE_SCALE invalid');
  assert.notEqual(newRouter, await old.router(), 'V3_ROUTER must be the NEW router, not the retired one');
  assert.notEqual(newFactory, await old.factory(), 'V3_FACTORY must be the NEW factory, not the retired one');
  assert.notEqual(newQuoter, await old.quoter(), 'V3_QUOTER must be the NEW quoter, not the retired one');
  assert.equal(nativeAsset, await old.wusdc(), 'NATIVE_ASSET must stay the 0x3600 canonical USDC');
  assert.equal(nativeScale, await old.nativeScale(), 'NATIVE_SCALE must stay 1e12');
  await requireCode(newRouter, 'New UnitFlow router');
  await requireCode(newFactory, 'New UnitFlow factory');
  await requireCode(newQuoter, 'New UnitFlow quoter');

  // New factory => new underlying pools => new liquidity domain. Reusing the old
  // domain would let the engine split one trade across two unrelated pool sets
  // as if they were independent views of the same liquidity.
  const newDomain = ethers.solidityPackedKeccak256(
    ['string', 'uint256', 'uint8', 'address'],
    ['ACHSWAP_LIQUIDITY_DOMAIN_V1', d.chainId, metadata.protocol, newFactory],
  );
  assert.notEqual(newDomain, metadata.liquidityDomain, 'New factory must yield a new liquidity domain');

  // Settings are copied from the live adapter so routing behaviour is preserved.
  const readList = async (counter, reader) =>
    Promise.all(Array.from({ length: Number(await counter()) }, (_, i) => reader(i)));
  const tiers = await readList(() => old.feeTierCount(), (i) => old.feeTiers(i));
  const splits = await readList(() => old.feeSplitCount(), (i) => old.feeSplitBps(i));
  const intermediates = await readList(() => old.intermediateCount(), (i) => old.intermediates(i));
  const hops = await old.maxHops();

  const proofPath = path.join(dir, `${network.name}-unitflow_v3-factory-migration.json`);
  const prior = fs.existsSync(proofPath) ? JSON.parse(fs.readFileSync(proofPath, 'utf8')) : null;
  const mode = process.env.MIGRATE_UNITFLOW_CONFIRM || 'status';
  console.log(JSON.stringify({
    chainId: d.chainId, oldAdapter: old.target, oldIndex, engine: engine.target, mode,
    newRouter, newFactory, newQuoter, newDomain,
  }));
  const write = (r) => fs.writeFileSync(proofPath, `${JSON.stringify(r, (_, v) => typeof v === 'bigint' ? String(v) : v, 2)}\n`);

  if (mode === 'DEPLOY') {
    assert(!prior, 'Candidate already exists; do not redeploy (delete the proof file only if the deploy failed)');
    if (count >= 32) throw new Error('QuoteEngine already has the maximum 32 adapters');
    const candidate = await (await ethers.getContractFactory(CONTRACT_NAME))
      .deploy(newRouter, newFactory, newQuoter, nativeAsset, nativeScale);
    const receipt = await candidate.deploymentTransaction().wait();
    const r = {
      chainId: d.chainId, sourceId: SOURCE_ID, contractName: CONTRACT_NAME,
      oldAdapter: old.target, oldIndex, newAdapter: candidate.target, engine: engine.target,
      constructorArgs: [newRouter, newFactory, newQuoter, nativeAsset, nativeScale.toString()],
      newLiquidityDomain: newDomain,
      settings: { tiers, splits, intermediates, maxHops: hops },
      transactionHash: receipt.hash, blockNumber: receipt.blockNumber, gasUsed: receipt.gasUsed,
      runtimeCodeHash: ethers.keccak256(await ethers.provider.getCode(candidate.target)),
      activated: false,
    };
    write(r);
    await (await candidate.setFeeTiers(tiers)).wait();
    await (await candidate.setFeeSplitBps(splits)).wait();
    await (await candidate.setMaxHops(hops)).wait();
    for (const token of intermediates) await (await candidate.addIntermediate(token)).wait();
    await (await candidate.setExecutor(await old.executor())).wait();
    r.configured = true;
    write(r);
    console.log('Configured candidate', candidate.target);
    return;
  }

  if (mode !== 'ACTIVATE') return;
  assert(prior && prior.configured && !prior.activated, 'No configured, inactive candidate (run DEPLOY first)');
  assert.equal(prior.newRouter || prior.constructorArgs[0], newRouter, 'Env V3_ROUTER changed since DEPLOY');
  assert.equal(prior.newFactory || prior.constructorArgs[1], newFactory, 'Env V3_FACTORY changed since DEPLOY');
  assert.equal(prior.newQuoter || prior.constructorArgs[2], newQuoter, 'Env V3_QUOTER changed since DEPLOY');
  const next = await ethers.getContractAt(CONTRACT_NAME, prior.newAdapter);
  assert.equal(await next.executor(), d.contracts.executionRouter, 'Candidate executor mismatch');
  assert.equal(await next.SINGLE_QUOTE_GAS(), 500000n, 'Candidate missing bounded quoter gas');
  assert.equal(await next.router(), newRouter, 'Candidate router mismatch');
  assert.equal(await next.factory(), newFactory, 'Candidate factory mismatch');
  assert.equal(await next.quoter(), newQuoter, 'Candidate quoter mismatch');
  assert.equal(await next.wusdc(), nativeAsset, 'Candidate native asset mismatch');
  assert.equal(await next.nativeScale(), nativeScale, 'Candidate native scale mismatch');
  assert.equal(await next.routerModel(), await old.routerModel(), 'Router model must stay legacy');
  assert.equal(await next.quoterModel(), await old.quoterModel(), 'Quoter model must stay legacy');
  assert.deepEqual(await readList(() => next.feeTierCount(), (i) => next.feeTiers(i)), tiers);
  assert.deepEqual(await readList(() => next.feeSplitCount(), (i) => next.feeSplitBps(i)), splits);
  assert.deepEqual(await readList(() => next.intermediateCount(), (i) => next.intermediates(i)), intermediates);
  assert.equal(await next.maxHops(), hops);

  let nextIndex = -1;
  for (let i = 0; i < Number(await engine.adapterCount()); i++) {
    if ((await engine.adapters(i)).adapter === next.target) nextIndex = i;
  }
  if (nextIndex < 0) {
    nextIndex = Number(await engine.adapterCount());
    const receipt = await (await engine.addAdapterWithMetadata(
      next.target, metadata.protocol, metadata.sourceId, newDomain,
      newRouter, newFactory, newQuoter, nativeAsset,
    )).wait();
    prior.registrationTx = receipt.hash;
    prior.newIndex = nextIndex;
    write(prior);
  }
  const info = await engine.adapterExecutionInfo(nextIndex);
  assert(info.active && info.liquidityDomain === newDomain, 'New adapter not active with new domain');
  const receipt = await (await engine.setAdapterActive(oldIndex, false)).wait();
  prior.deactivationTx = receipt.hash;
  prior.newIndex = nextIndex;
  prior.activated = true;
  write(prior);

  d.retiredSources = [...(d.retiredSources || []), {
    index: oldIndex, adapter: old.target, replacedBy: next.target,
    reason: 'UnitFlow V3 redeployment: new factory/router/quoter',
  }];
  const proof = {
    contractName: CONTRACT_NAME, address: next.target,
    transactionHash: prior.transactionHash, blockNumber: prior.blockNumber,
    gasUsed: prior.gasUsed, runtimeCodeHash: prior.runtimeCodeHash,
  };
  source.adapter = next.target;
  source.adapterIndex = nextIndex;
  source.adapterMask = String(1n << BigInt(nextIndex));
  source.router = newRouter;
  source.factory = newFactory;
  source.quoter = newQuoter;
  source.liquidityDomain = newDomain;
  source.deploymentProof = proof;
  source.factoryMigration = { record: path.basename(proofPath), index: nextIndex, adapter: next.target };
  source.timestamp = new Date().toISOString();
  fs.writeFileSync(manifestPath, `${JSON.stringify(d, null, 2)}\n`);
  console.log('Activated source', nextIndex, next.target, 'retired source', oldIndex);
}

main().catch((error) => {
  console.error(error.shortMessage || error.message);
  process.exitCode = 1;
});
