// Router-based adapters of the first AchRouteExecutor (retired 2026-10). Kept with their sources in archive/.
const assert = require('node:assert/strict');
const { ethers, network } = require('hardhat');
const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const BRANCH = 'tuple(uint256 amountIn,tuple(uint16 adapterId,address tokenOut,bytes data)[] steps)[]';
const encode = (branches, version=1) => abi.encode(['uint8', BRANCH], [version, branches]);
const payload = (rate=10000, fail=false, reentry='0x') => abi.encode(['uint256','bool','bytes'],[rate,fail,reentry]);
async function deploy(name,args=[]) { const c=await (await ethers.getContractFactory(name)).deploy(...args); await c.waitForDeployment(); return c; }
async function setup(fee=25) {
  const [owner,user,safe,partner,sink]=await ethers.getSigners();
  const ex=await deploy('AchRouteExecutor',[safe.address,fee,ZERO,1]);
  const tokens=await Promise.all(['A','B','C'].map(n=>deploy('MockERC20',[n,n,6])));
  const [a,b,c]=tokens;
  const adapter=await deploy('MockRouteExecutionAdapter',[ex.target]);
  await ex.addInitialAdapter(1,adapter.target); await ex.activate();
  await a.mint(user.address,10n**18n); await a.connect(user).approve(ex.target,ethers.MaxUint256);
  const req=(amount=10000n,out=b.target,recipient=user.address,version=1n,input=a.target,min=1n)=>
    [input,out,recipient,amount,min,9999999999n,version];
  const step=(out=b.target,rate=10000,fail=false)=>[1,out,payload(rate,fail)];
  return {owner,user,safe,partner,sink,ex,a,b,c,adapter,req,step};
}
describe('Route execution protocol adapters',function(){
  for(const model of [1,2]) it(`executes V3 model ${model} and clears approvals`,async()=>{
    const s=await setup(); const router=await deploy(model===1?'MockV3Router':'MockV3Router02');
    const factory=await deploy('MockV3Factory'); await factory.setPool(s.a.target,s.b.target,500,s.sink.address);
    const adapter=await deploy('AchV3ExecutionAdapter',[s.ex.target,router.target,factory.target,model]);
    await s.ex.scheduleAdapter(2,adapter.target);await network.provider.send('evm_increaseTime',[172801]);await network.provider.send('evm_mine');await s.ex.activateAdapter(2);
    await s.b.mint(router.target,1000000n);
    await s.ex.connect(s.user).execute(s.req(),[ZERO,0],encode([[10000n,[[2,s.b.target,abi.encode(['uint24'],[500])]]]]));
    assert.equal(await s.a.allowance(adapter.target,router.target),0n);assert.equal(await s.a.balanceOf(adapter.target),0n);
  });
  it('rejects V3 partial fills even if the output minimum would pass',async()=>{
    const s=await setup();const router=await deploy('MockPartialV3Router');const factory=await deploy('MockV3Factory');await factory.setPool(s.a.target,s.b.target,500,s.sink.address);
    const adapter=await deploy('AchV3ExecutionAdapter',[s.ex.target,router.target,factory.target,1]);await s.ex.scheduleAdapter(2,adapter.target);
    await network.provider.send('evm_increaseTime',[172801]);await network.provider.send('evm_mine');await s.ex.activateAdapter(2);
    await assert.rejects(s.ex.connect(s.user).execute(s.req(),[ZERO,0],encode([[10000n,[[2,s.b.target,abi.encode(['uint24'],[500])]]]])));
    assert.equal(await s.a.balanceOf(s.user.address),10n**18n);
  });
  it('executes arbitrary V4 keys, enforces hook revocation and rejects partial fills',async()=>{
    const s=await setup();const pm=await deploy('MockPoolManager');const adapter=await deploy('AchV4ExecutionAdapter',[s.ex.target,pm.target,s.owner.address]);
    await s.ex.scheduleAdapter(2,adapter.target);await network.provider.send('evm_increaseTime',[172801]);await network.provider.send('evm_mine');await s.ex.activateAdapter(2);
    await s.b.mint(pm.target,1000000n);const ordered=[s.a.target,s.b.target].sort((a,b)=>a.toLowerCase().localeCompare(b.toLowerCase()));
    const key=[...ordered,500,10,ZERO];const pack=k=>abi.encode(['tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)','bool','uint160','bytes'],[k,ordered[0]===s.a.target,0,'0x']);
    const route=k=>encode([[10000n,[[2,s.b.target,pack(k)]]]]);
    await s.ex.connect(s.user).execute(s.req(),[ZERO,0],route(key));
    await adapter.setHookAllowed(s.c.target,true);const hooked=[...key];hooked[4]=s.c.target;
    await s.ex.connect(s.user).execute(s.req(),[ZERO,0],route(hooked));await adapter.setHookAllowed(s.c.target,false);
    await assert.rejects(s.ex.connect(s.user).execute(s.req(),[ZERO,0],route(hooked)));
    await pm.setFillBps(5000);await assert.rejects(s.ex.connect(s.user).execute(s.req(),[ZERO,0],route(key)));
    await assert.rejects(adapter.unlockCallback('0x'));
  });
});
