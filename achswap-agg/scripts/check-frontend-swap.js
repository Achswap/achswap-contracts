// Read-only integration check for any TOKEN against the deployed frontend manifest.
const assert = require('node:assert/strict');
const path = require('path');
const { createRequire } = require('module');
const { ethers } = require('hardhat');
async function main() {
  const root = path.resolve(__dirname,'../../..','achswapv3');
  const req = createRequire(path.join(root,'package.json'));
  const compile = file => {
    const code = req('esbuild').buildSync({entryPoints:[path.join(root,file)],bundle:true,platform:'node',format:'cjs',write:false,logLevel:'silent'}).outputFiles[0].text;
    const loaded = {exports:{}};new Function('require','module','exports',code)(req,loaded,loaded.exports);return loaded.exports;
  };
  const {ARC_DEPLOYMENT:d} = compile('shared/deployment-config.js');
  assert.equal(Number((await ethers.provider.getNetwork()).chainId),d.chainId);
  const {getAggregatorQuote,getAggregatorQuoteExactOut} = compile('client/src/lib/smart-routing.ts');
  const token = ethers.getAddress(process.env.TOKEN);
  const t = new ethers.Contract(token,['function decimals() view returns(uint8)','function symbol() view returns(string)'],ethers.provider);
  const U = {address:d.tokens.usdc,symbol:'USDC',decimals:6,chainId:d.chainId};
  const T = {address:token,symbol:await t.symbol(),decimals:Number(await t.decimals()),chainId:d.chainId};
  const quoter = await ethers.getContractAt('AchExactOutputQuoter',d.contracts.aggregator.exactOutputQuoter);
  const [signer] = await ethers.getSigners();
  for(const [input,output,human] of [[U,T,'0.1'],[T,U,'1']]) {
    const amount = ethers.parseUnits(human,input.decimals); const start=Date.now();
    const quote = await getAggregatorQuote(ethers.provider,d.contracts.aggregator,input,output,amount,true,true,true,undefined,d.chainId);
    assert(quote && quote.amountOut>0n && quote.aggregatorRouteData,'frontend must return a route');
    const replay = await quoter.quoteRouteNet.staticCall(input.address,output.address,amount,quote.aggregatorRouteData);
    assert(replay[1]>=quote.amountOut*999n/1000n);
    console.log(JSON.stringify({mode:'exactIn',input:input.symbol,amount:human,output:ethers.formatUnits(quote.amountOut,output.decimals),segments:quote.aggregatorSegments.map(s=>s.adapterIdx),ms:Date.now()-start}));
    if(input===U){
      const periphery = await ethers.getContractAt('AchArcNativeUsdcAdapter','0x097d6546db9fba2F908A88eE30FC870eb55fde90');
      const delivered = await periphery.swapAggregator.staticCall(token,quote.amountOut*99n/100n,signer.address,ethers.ZeroAddress,
        quote.aggregatorRouteData,quote.sourceMask,100,BigInt(Math.floor(Date.now()/1000)+600),{value:amount*d.nativeScale});
      assert(delivered>=quote.amountOut*99n/100n);
      console.log('Existing native-USDC periphery + execution router swap simulation passed:',String(delivered));
    }
    const exact = await getAggregatorQuoteExactOut(ethers.provider,d.contracts.aggregator,input,output,quote.amountOut/2n,true,true,true);
    assert(exact?.amountIn>0n && exact.amountIn<amount);
    console.log(JSON.stringify({mode:'exactOut',input:input.symbol,required:ethers.formatUnits(exact.amountIn,input.decimals),output:ethers.formatUnits(exact.amountOut,output.decimals)}));
  }
}
main().catch(e=>{console.error(e.shortMessage||e.message);process.exitCode=1;});
