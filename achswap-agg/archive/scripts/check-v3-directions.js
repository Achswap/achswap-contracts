// Read-only reproduction. Supply TOKEN and optionally AMOUNTS / ADAPTER.
const assert = require('node:assert/strict');
const { ethers } = require('hardhat');
const d = require('../deployments/arcMainnet-aggregator-v3.json');
async function main() {
  assert.equal(Number((await ethers.provider.getNetwork()).chainId),d.chainId);
  const token = ethers.getAddress(process.env.TOKEN);
  const adapter = await ethers.getContractAt('AchV3Router02NativeTokenAdapter',process.env.ADAPTER || d.contracts.v3Adapter);
  const usdc = d.dependencies.nativeAsset;
  const erc = new ethers.Contract(token,['function decimals() view returns(uint8)','function symbol() view returns(string)'],ethers.provider);
  const decimals = await erc.decimals();
  const blockTag = await ethers.provider.getBlockNumber();
  const pathABI = ['address[]','uint24[]','tuple(uint24 fee,uint16 bps)[]'];
  for (const human of (process.env.AMOUNTS || '0.01,0.1,1').split(',')) {
    for (const [label,input,output,amount] of [
      ['buy',usdc,token,ethers.parseUnits(human,6)],
      ['sell',token,usdc,ethers.parseUnits(human,decimals)],
    ]) {
      const start = Date.now();
      const q = await adapter.quote.staticCall(input,output,amount,{blockTag,gasLimit:80000000});
      assert(q[0] > 0n && q[1] !== '0x',`${label} ${human} has no quote`);
      const replay = await adapter.quoteOnPath.staticCall(input,output,amount,q[1],{blockTag});
      assert.equal(replay,q[0], 'Discovered quote differs from route replay');
      const [,fees,slices] = ethers.AbiCoder.defaultAbiCoder().decode(pathABI,q[1]);
      console.log(JSON.stringify({label,amount:human,output:ethers.formatUnits(q[0],label==='buy'?decimals:6),fees:fees.map(Number),slices:slices.map(s=>[Number(s.fee),Number(s.bps)]),ms:Date.now()-start}));
    }
  }
}
main().catch(e=>{console.error(e.shortMessage||e.message);process.exitCode=1;});
