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
describe('AchRouteExecutor',function(){
  it('charges two independent output fees once across splits and hops, ignores adapter return',async()=>{
    const s=await setup(); const route=encode([[6000n,[s.step(s.c.target),s.step()]],[4000n,[s.step()]]]);
    await s.ex.connect(s.user).execute(s.req(),[s.partner.address,15],route);
    assert.equal(await s.b.balanceOf(s.user.address),9960n);
    assert.equal(await s.b.balanceOf(s.safe.address),25n); assert.equal(await s.b.balanceOf(s.partner.address),15n);
    assert.equal(await s.adapter.executions(),3n); assert.equal(await s.c.balanceOf(s.ex.target),0n);
  });
  it('zero protocol and partner fees impose no minimum or recipient call',async()=>{
    const s=await setup(0); await s.ex.connect(s.user).execute(s.req(1n),[ZERO,0],encode([[1n,[s.step()]]]));
    assert.equal(await s.b.balanceOf(s.user.address),1n); assert.equal(await s.b.balanceOf(s.safe.address),0n);
  });
  it('never counts partner rebates toward user net minimum',async()=>{
    const s=await setup(); const route=encode([[10000n,[s.step()]]]);
    await assert.rejects(s.ex.connect(s.user).execute(s.req(10000n,s.b.target,s.user.address,1n,s.a.target,9980n),[s.user.address,15],route));
    assert.equal(await s.a.balanceOf(s.user.address),10n**18n);
    await s.ex.connect(s.user).execute(s.req(),[s.user.address,15],route);
    assert.equal(await s.b.balanceOf(s.user.address),9975n);
  });
  it('enforces fee boundaries, recipients and quote configuration before funding',async()=>{
    const s=await setup(); const route=encode([[10000n,[s.step()]]]);
    for(const p of [[s.partner.address,101],[ZERO,1],[s.ex.target,1],[s.adapter.target,1]])
      await assert.rejects(s.ex.connect(s.user).execute(s.req(),p,route));
    await assert.rejects(s.ex.connect(s.user).execute(s.req(10000n,s.b.target,s.user.address,2n),[ZERO,0],route));
    await assert.rejects(s.ex.connect(s.user).execute(s.req(10000n,s.b.target,s.ex.target),[ZERO,0],route));
  });
  it('rolls back earlier hops and fees when any split fails',async()=>{
    const s=await setup(); const route=encode([[6000n,[s.step(s.c.target),s.step()]],[4000n,[s.step(s.b.target,10000,true)]]]);
    await assert.rejects(s.ex.connect(s.user).execute(s.req(),[ZERO,0],route));
    assert.equal(await s.adapter.executions(),0n); assert.equal(await s.a.balanceOf(s.user.address),10n**18n);
  });
  it('preserves seeded balances of all route assets and native currency',async()=>{
    const s=await setup(); for(const t of [s.a,s.b,s.c]) await t.mint(s.ex.target,123n);
    await s.owner.sendTransaction({to:s.ex.target,value:17n});
    await s.ex.connect(s.user).execute(s.req(),[ZERO,0],encode([[10000n,[s.step(s.c.target),s.step()]]]));
    for(const t of [s.a,s.b,s.c]) assert.equal(await t.balanceOf(s.ex.target),123n);
    assert.equal(await ethers.provider.getBalance(s.ex.target),17n);
  });
  it('rejects malformed routes, mismatched input, excess value and disabled adapters',async()=>{
    const s=await setup();
    for(const route of [encode([]),encode([[9999n,[s.step()]]]),encode([[10000n,[]]]),encode([[10000n,[s.step(s.c.target)]]]),encode([[10000n,[s.step()]]],2),encode([[10000n,[s.step()]]])+'00'])
      await assert.rejects(s.ex.connect(s.user).execute(s.req(),[ZERO,0],route));
    const route=encode([[10000n,[s.step()]]]);
    await assert.rejects(s.ex.connect(s.user).execute(s.req(),[ZERO,0],route,{value:1}));
    await s.ex.disableAdapter(1); await assert.rejects(s.ex.connect(s.user).execute(s.req(),[ZERO,0],route));
    await assert.rejects(s.ex.addInitialAdapter(2,s.adapter.target));
  });
  it('enforces deadline, pause, admin timelocks and zero-fee decrease',async()=>{
    const s=await setup(); const route=encode([[10000n,[s.step()]]]); const req=s.req();req[5]=0;
    await assert.rejects(s.ex.connect(s.user).execute(req,[ZERO,0],route));
    await assert.rejects(s.ex.connect(s.user).decreaseProtocolFee(0));
    await s.ex.scheduleProtocolFee(100); await assert.rejects(s.ex.executeProtocolFee());
    await network.provider.send('evm_increaseTime',[172801]); await network.provider.send('evm_mine');
    await s.ex.executeProtocolFee(); assert.equal((await s.ex.feeConfig()).protocolFeeBps,100n);
    await s.ex.decreaseProtocolFee(0); assert.equal((await s.ex.feeConfig()).version,3n);
    await s.ex.pause(); await assert.rejects(s.ex.connect(s.user).execute(s.req(10000n,s.b.target,s.user.address,3n),[ZERO,0],route));
  });
  it('blocks execution reentry from adapters',async()=>{
    const s=await setup(); const inner=s.ex.interface.encodeFunctionData('execute',[s.req(),[ZERO,0],encode([[10000n,[s.step()]]])]);
    await s.ex.connect(s.user).execute(s.req(),[ZERO,0],encode([[10000n,[[1,s.b.target,payload(10000,false,inner)]]]]));
    assert.equal(await s.adapter.executions(),1n);
  });
  it('accepts native recipients that immediately forward the payment',async()=>{
    const s=await setup(); const recipient=await deploy('MockForwardNativeRecipient',[s.sink.address]);
    await s.owner.sendTransaction({to:s.adapter.target,value:10000n}); const before=await ethers.provider.getBalance(s.sink.address);
    await s.ex.connect(s.user).execute(s.req(10000n,ZERO,recipient.target),[ZERO,0],encode([[10000n,[s.step(ZERO)]]]));
    assert.equal(await ethers.provider.getBalance(s.sink.address)-before,9975n);
    assert.equal(await ethers.provider.getBalance(recipient.target),0n);
  });
  it('atomically rejects a partner that refuses a native fee',async()=>{
    const s=await setup(); const reject=await deploy('MockRejectNativeRecipient');
    await s.owner.sendTransaction({to:s.adapter.target,value:10000n});
    await assert.rejects(s.ex.connect(s.user).execute(s.req(10000n,ZERO),[reject.target,100],encode([[10000n,[s.step(ZERO)]]])));
    assert.equal(await s.adapter.executions(),0n);
  });
  it('fuzzes split remainders and both fee bounds with deterministic cases',async()=>{
    const s=await setup(); let seed=731;
    for(let i=0;i<36;i++) {
      seed=(seed*48271)%2147483647; const n=BigInt(2+seed%100000); const left=1n+n/3n, right=n-left;
      const bps=seed%101; const before=await s.b.balanceOf(s.user.address);
      await s.ex.connect(s.user).execute(s.req(n),[s.partner.address,bps],encode([[left,[s.step()]],[right,[s.step()]]]));
      assert.equal(await s.b.balanceOf(s.user.address)-before,n-n*25n/10000n-n*BigInt(bps)/10000n);
    }
  });
  it('rejects taxed root input rather than silently executing a different allocation',async()=>{
    const s=await setup(); const tax=await deploy('MockFeeOnTransferERC20',['Tax','T',6,100]);
    await tax.mint(s.user.address,10000n); await tax.connect(s.user).approve(s.ex.target,10000n);
    await assert.rejects(s.ex.connect(s.user).execute(s.req(10000n,s.b.target,s.user.address,1n,tax.target),[ZERO,0],encode([[10000n,[s.step()]]])));
  });
});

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
