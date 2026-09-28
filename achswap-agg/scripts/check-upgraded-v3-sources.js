// Read-only: compare old/new quotes, native scaling, and live execution after activation.
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { ethers, network, artifacts } = require('hardhat');
async function main() {
  const dir = path.join(__dirname,'../deployments');
  const d = JSON.parse(fs.readFileSync(path.join(dir,`${network.name}-aggregator-v3.json`),'utf8'));
  assert.equal(Number((await ethers.provider.getNetwork()).chainId),d.chainId);
  const engine = await ethers.getContractAt('AchQuoteEngine',d.contracts.quoteEngine);
  assert.equal((await engine.adapters(1)).active,false,'Old Uniswap V3 must remain disabled');
  const U=d.dependencies.nativeAsset,E='0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1';
  const blockTag=await ethers.provider.getBlockNumber();
  const [signer]=await ethers.getSigners();
  for (const id of ['ACHSWAP_V3','SYNTHRA_V3','UNITFLOW_V3']) {
    const r=JSON.parse(fs.readFileSync(path.join(dir,`${network.name}-${id.toLowerCase()}-v3-quote-gas-upgrade.json`),'utf8'));
    const old=await ethers.getContractAt(r.contractName,r.oldAdapter),next=await ethers.getContractAt(r.contractName,r.newAdapter);
    assert.equal(await next.SINGLE_QUOTE_GAS(),500000n);assert.equal(await next.PATH_QUOTE_GAS(),1500000n);
    const artifact=await artifacts.readArtifact(r.contractName);
    const tx=await ethers.provider.getTransaction(r.transactionHash);
    const ctor=ethers.AbiCoder.defaultAbiCoder().encode(['address','address','address','address','uint256'],r.constructorArgs);
    assert.equal(tx.data.toLowerCase(),(artifact.bytecode+ctor.slice(2)).toLowerCase());
    assert.equal(ethers.keccak256(await ethers.provider.getCode(next.target)),r.runtimeCodeHash);
    // Use the existing seeded smoke pools; these fixtures never affect routing.
    const token=id==='UNITFLOW_V3'?'0x7555A09d2a6798fd863C014d54226E15b45B5085':E;
    const amounts=id==='UNITFLOW_V3'?[5n,10000000000n]:id==='SYNTHRA_V3'?[100n,100n]:[10000n,10000n];
    for(const [label,input,output,amount] of [['buy',U,token,amounts[0]],['sell',token,U,amounts[1]]]) {
      const [before,after]=await Promise.all([old.quote.staticCall(input,output,amount,{blockTag}),next.quote.staticCall(input,output,amount,{blockTag})]);
      assert(after[0]>0n,`${id} ${label}: no liquidity for check`);
      assert.equal(after[0],before[0],`${id}: healthy route regression`);
      assert.equal(await next.quoteOnPath.staticCall(input,output,amount,after[1],{blockTag}),after[0]);
      const scale=await next.nativeScale();
      const native=await next.quote.staticCall(input===U?ethers.ZeroAddress:input,output===U?ethers.ZeroAddress:output,input===U?amount*scale:amount,{blockTag});
      assert.equal(native[0],output===U?after[0]*scale:after[0]);
      if(r.activated && label==='buy') {
        assert.equal((await engine.adapters(r.oldIndex)).active,false);
        const info=await engine.adapterExecutionInfo(r.newIndex);assert(info.active&&info.adapter===next.target);
        assert.equal(info.liquidityDomain,(await engine.adapterMetadata(r.oldIndex)).liquidityDomain);
        const route=ethers.AbiCoder.defaultAbiCoder().encode(['tuple(uint8 adapterIdx,uint16 bps,bytes data)[]'],[[[r.newIndex,10000,after[1]]]]);
        const periphery=await ethers.getContractAt('AchArcNativeUsdcAdapter','0x097d6546db9fba2F908A88eE30FC870eb55fde90');
        const out=await periphery.swapAggregator.staticCall(token,after[0]*99n/100n,signer.address,ethers.ZeroAddress,route,1n<<BigInt(r.newIndex),100,
          BigInt(Math.floor(Date.now()/1000)+600),{value:amount*scale,blockTag});
        assert(out>=after[0]*99n/100n);
      }
      console.log(JSON.stringify({source:id,adapter:next.target,direction:label,amount:String(amount),output:String(after[0]),activated:r.activated,slot:r.newIndex,passed:true}));
    }
  }
}
main().catch(e=>{console.error(e.shortMessage||e.message);process.exitCode=1;});
