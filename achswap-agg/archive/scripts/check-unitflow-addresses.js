// Read-only comparison against the user's Unitflow address list.
const fs = require('node:fs');
const path = require('node:path');
const { ethers } = require('ethers');
const EXPECTED = {
  factory: '0x5bfBCeb73d39F722B1cB83fD2F11736b28c1Be6d',
  interfaceMulticall: '0xc9E1780bA34698C1067EA6B2fcF78f111a5F110b',
  tickLens: '0x20Df732207340234E490a1e686A3A8055AF59b4e',
  nftDescriptor: '0x9Ca8e324380Aa2E80011A16C4d684366E47d4Ab4',
  positionDescriptor: '0x5Bc0735F5D806C184EDE0A7731632F7c491B3B02',
  positionManager: '0x300F5f2861eF0d9D3c6B812797C0A4c8b15C86a8',
  router: '0x6fD8351b9596C1F0b2f2479BfA6A171cb3d0f410',
  quoter: '0x5AF6E89F0960Ff375AF84d9911D8153ef6240E34',
  migrator: '0x36E9b24b9CF39c4C7069B75f01FA0419547F977a',
};
async function main() {
  const provider = new ethers.JsonRpcProvider('https://rpc.mainnet.arc.io', 5042, {staticNetwork:true});
  try {
    if ((await provider.getNetwork()).chainId !== 5042n) throw new Error('Wrong chain');
    const block = await provider.getBlock('latest');
    const at = {blockTag:block.number};
    const rows = await Promise.all(Object.entries(EXPECTED).map(async ([role,address]) => {
      const code = await provider.getCode(address, block.number);
      return {role,address,hasCode:code !== '0x',codeBytes:(code.length-2)/2,codeHash:ethers.keccak256(code)};
    }));
    const checks = [];
    const compare = (name,actual,expected) => checks.push({name,actual:String(actual),expected:String(expected),match:String(actual).toLowerCase()===String(expected).toLowerCase()});
    for (const role of ['router','quoter','positionManager','migrator']) {
      const c = new ethers.Contract(EXPECTED[role], ['function factory() view returns(address)', 'function WETH9() view returns(address)', 'function nonfungiblePositionManager() view returns(address)'], provider);
      compare(`${role}.factory`, await c.factory(at), EXPECTED.factory);
      if (role === 'migrator') compare('migrator.nonfungiblePositionManager', await c.nonfungiblePositionManager(at), EXPECTED.positionManager);
    }
    const record = JSON.parse(fs.readFileSync(path.join(__dirname,'../deployments/arcMainnet-route-executor-v1.json')));
    const source = record.sources.find(s=>s.name==='UNITFLOW_V3');
    compare('new deployment factory',source.factory,EXPECTED.factory);
    compare('new deployment router',source.router,EXPECTED.router);
    const adapter = new ethers.Contract(record.contracts.UNITFLOW_V3.address,['function factory() view returns(address)','function router() view returns(address)','function routerModel() view returns(uint8)','function executor() view returns(address)'],provider);
    compare('new adapter factory',await adapter.factory(at),EXPECTED.factory);
    compare('new adapter router',await adapter.router(at),EXPECTED.router);
    compare('new adapter routerModel',await adapter.routerModel(at),1);
    compare('new adapter executor',await adapter.executor(at),record.contracts.executor.address);
    const legacy = new ethers.Contract(source.legacyAdapter,['function factory() view returns(address)','function router() view returns(address)','function quoter() view returns(address)'],provider);
    for(const role of ['factory','router','quoter']) compare(`quote adapter ${role}`,await legacy[role](at),EXPECTED[role]);
    const report={chainId:5042,blockNumber:block.number,blockHash:block.hash,addresses:rows,checks,allMatch:rows.every(r=>r.hasCode)&&checks.every(c=>c.match)};
    fs.writeFileSync(path.join(__dirname,'../reports/unitflow-address-match.json'),JSON.stringify(report,null,2)+'\n');
    console.table(rows.map(({role,address,hasCode})=>({role,address,hasCode})));
    console.table(checks);
    if(!report.allMatch)process.exitCode=1;
  } finally {provider.destroy();}
}
main().catch(e=>{console.error('Read-only Unitflow check failed:',/^[A-Z_]+$/.test(String(e.code))?e.code:'CHECK_FAILED');process.exitCode=1;});
