// Repair a V3 source. SOURCE_ID selects an extra source; omitted selects Uniswap.
// UPGRADE_V3_CONFIRM=DEPLOY stages a candidate; ACTIVATE switches the registry.
const fs = require('fs');
const path = require('path');
const assert = require('node:assert/strict');
const { ethers, network } = require('hardhat');
async function main() {
  const dir = path.join(__dirname, '../deployments');
  const manifestPath = path.join(dir, `${network.name}-aggregator-v3.json`);
  const d = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  const sourceId = process.env.SOURCE_ID;
  const source = sourceId ? d.extraSources.find(s=>s.sourceId===sourceId && s.kind==='v3') : null;
  assert(!sourceId || source, 'Unknown V3 source ID');
  const contractName = source?.adapterContract || 'AchV3Router02NativeTokenAdapter';
  assert(['AchV3NativeTokenAdapter','AchV3Router02NativeTokenAdapter','AchV3LegacyQuoterNativeTokenAdapter'].includes(contractName));
  const proofPath = path.join(dir, `${network.name}-${sourceId ? sourceId.toLowerCase() + '-' : ''}v3-quote-gas-upgrade.json`);
  assert.equal(Number((await ethers.provider.getNetwork()).chainId), d.chainId);
  const [signer] = await ethers.getSigners();
  const engine = await ethers.getContractAt('AchQuoteEngine', d.contracts.quoteEngine);
  const prior = fs.existsSync(proofPath) ? JSON.parse(fs.readFileSync(proofPath, 'utf8')) : null;
  const old = await ethers.getContractAt(contractName, prior?.oldAdapter || source?.adapter || d.contracts.v3Adapter);
  assert.equal(await old.owner(), signer.address);
  assert.equal(await engine.owner(), signer.address);
  const count = Number(await engine.adapterCount());
  let oldIndex = -1;
  for (let i = 0; i < count; i++) if ((await engine.adapters(i)).adapter === old.target) oldIndex = i;
  assert(oldIndex >= 0);
  const metadata = await engine.adapterMetadata(oldIndex);
  const ctor = [await old.router(), await old.factory(), await old.quoter(), await old.wusdc(), await old.nativeScale()];
  const readList = async (count, read) => Promise.all(Array.from({length:Number(await count())}, (_,i)=>read(i)));
  const tiers = await readList(()=>old.feeTierCount(), i=>old.feeTiers(i));
  const splits = await readList(()=>old.feeSplitCount(), i=>old.feeSplitBps(i));
  const intermediates = await readList(()=>old.intermediateCount(), i=>old.intermediates(i));
  const hops = await old.maxHops();
  console.log(JSON.stringify({chainId:d.chainId, oldAdapter:old.target, oldIndex, engine:engine.target, mode:process.env.UPGRADE_V3_CONFIRM || 'status'}));
  const write = r => fs.writeFileSync(proofPath, JSON.stringify(r,(_,v)=>typeof v==='bigint'?String(v):v,2)+'\n');
  if (process.env.UPGRADE_V3_CONFIRM === 'DEPLOY') {
    assert(!prior, 'Candidate already exists; do not redeploy');
    const candidate = await (await ethers.getContractFactory(contractName)).deploy(...ctor);
    const receipt = await candidate.deploymentTransaction().wait();
    const r = {chainId:d.chainId,sourceId:sourceId || 'UNISWAP_V3',contractName,oldAdapter:old.target,oldIndex,newAdapter:candidate.target,engine:engine.target,
      constructorArgs:ctor,settings:{tiers,splits,intermediates,maxHops:hops},
      transactionHash:receipt.hash,blockNumber:receipt.blockNumber,gasUsed:receipt.gasUsed,
      runtimeCodeHash:ethers.keccak256(await ethers.provider.getCode(candidate.target)), activated:false};
    write(r);
    await (await candidate.setFeeTiers(tiers)).wait();
    await (await candidate.setFeeSplitBps(splits)).wait();
    await (await candidate.setMaxHops(hops)).wait();
    for (const token of intermediates) await (await candidate.addIntermediate(token)).wait();
    await (await candidate.setExecutor(await old.executor())).wait();
    r.configured = true; write(r);
    console.log('Configured candidate',candidate.target);
    return;
  }
  if (process.env.UPGRADE_V3_CONFIRM !== 'ACTIVATE') return;
  assert(prior?.configured && !prior.activated, 'No configured, inactive candidate');
  const next = await ethers.getContractAt(contractName,prior.newAdapter);
  assert.equal(await next.executor(),d.contracts.executionRouter);
  assert.equal(await next.SINGLE_QUOTE_GAS(),500000n);
  assert.equal(await next.factory(),ctor[1]); assert.equal(await next.quoter(),ctor[2]);
  assert.equal(await next.router(),ctor[0]); assert.equal(await next.wusdc(),ctor[3]);
  assert.equal(await next.nativeScale(),ctor[4]);
  assert.equal(await next.routerModel(),await old.routerModel());
  if (contractName.includes('LegacyQuoter')) assert.equal(await next.quoterModel(),await old.quoterModel());
  assert.deepEqual(await readList(()=>next.feeTierCount(),i=>next.feeTiers(i)),tiers);
  assert.deepEqual(await readList(()=>next.feeSplitCount(),i=>next.feeSplitBps(i)),splits);
  assert.deepEqual(await readList(()=>next.intermediateCount(),i=>next.intermediates(i)),intermediates);
  assert.equal(await next.maxHops(),hops);
  let nextIndex = -1;
  for (let i = 0; i < Number(await engine.adapterCount()); i++) if ((await engine.adapters(i)).adapter === next.target) nextIndex = i;
  if (nextIndex < 0) {
    nextIndex = Number(await engine.adapterCount());
    const receipt = await (await engine.addAdapterWithMetadata(next.target,metadata.protocol,metadata.sourceId,metadata.liquidityDomain,
      metadata.router,metadata.factory,metadata.quoter,metadata.wrappedNative)).wait();
    prior.registrationTx = receipt.hash; prior.newIndex = nextIndex; write(prior);
  }
  const info = await engine.adapterExecutionInfo(nextIndex);
  assert(info.active && info.liquidityDomain === metadata.liquidityDomain);
  const receipt = await (await engine.setAdapterActive(oldIndex,false)).wait();
  prior.deactivationTx = receipt.hash; prior.newIndex = nextIndex; prior.activated = true; write(prior);
  d.retiredSources = [...(d.retiredSources || []),{index:oldIndex,adapter:old.target,replacedBy:next.target,reason:'Unbounded V3 pool quote gas'}];
  const proof = {contractName,address:next.target,transactionHash:prior.transactionHash,blockNumber:prior.blockNumber,
    gasUsed:prior.gasUsed,runtimeCodeHash:prior.runtimeCodeHash};
  const upgrade = {record:path.basename(proofPath), index:nextIndex, adapter:next.target};
  if (source) {
    source.adapter = next.target; source.adapterIndex = nextIndex; source.adapterMask = String(1n << BigInt(nextIndex));
    source.deploymentProof = proof; source.quoteGasUpgrade = upgrade;
  } else {
    d.contracts.v3Adapter = next.target; d.deploymentProofs.push(proof); d.v3QuoteGasUpgrade = upgrade;
  }
  fs.writeFileSync(manifestPath,JSON.stringify(d,null,2)+'\n');
  console.log('Activated source',nextIndex,next.target,'retired source',oldIndex);
}
main().catch(e=>{console.error(e.shortMessage||e.message);process.exitCode=1;});
