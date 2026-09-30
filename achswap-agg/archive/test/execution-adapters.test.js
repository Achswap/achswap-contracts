const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");

const abi = ethers.AbiCoder.defaultAbiCoder();
const keyType = "tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)";
const aeroType = "tuple(address from,address to,bool stable,address factory)[]";
async function deploy(name, args = []) {
  const c = await (await ethers.getContractFactory(name)).deploy(...args);
  await c.waitForDeployment();
  return c;
}
async function rejected(promise, text) {
  await assert.rejects(promise, (error) => {
    // viaIR can preserve Error(string) data while Hardhat fails to annotate the stack trace.
    let reason = error.message;
    if (typeof error.data === "string" && error.data.startsWith("0x08c379a0")) {
      reason += " " + abi.decode(["string"], "0x" + error.data.slice(10))[0];
    }
    assert.match(reason, new RegExp(text));
    return true;
  });
}
async function tokens() {
  return Promise.all([deploy("MockERC20", ["A", "A", 6]), deploy("MockERC20", ["B", "B", 6]), deploy("MockERC20", ["C", "C", 6])]);
}

describe("Minimal execution adapters", function () {
  it("V2 preserves prefunded dust, consumes exact input and clears allowance over a multihop path", async function () {
    const [executor, stranger] = await ethers.getSigners();
    const [a, b, c] = await tokens();
    const router = await deploy("MockV2Router");
    const factory = await deploy("MockV2Factory");
    const adapter = await deploy("AchV2ExecutionAdapter", [executor.address, router.target, factory.target]);
    await factory.setPair(a.target, b.target, router.target);
    await factory.setPair(b.target, c.target, router.target);
    await a.mint(adapter.target, 1017);
    await c.mint(router.target, 10000);
    const data = abi.encode(["address[]"], [[a.target, b.target, c.target]]);
    await rejected(adapter.connect(stranger).execute(a.target, c.target, 1000, data, executor.address), "not executor");
    await rejected(adapter.execute(a.target, c.target, 1000, data, stranger.address), "recipient");
    await adapter.execute(a.target, c.target, 1000, data, executor.address);
    assert.equal(await a.balanceOf(adapter.target), 17n);
    assert.equal(await c.balanceOf(executor.address), 2000n);
    assert.equal(await a.allowance(adapter.target, router.target), 0n);
  });

  it("V2 rejects nonexistent pools, wrong endpoints, cycles and native value", async function () {
    const [executor] = await ethers.getSigners();
    const [a, b, c] = await tokens();
    const router = await deploy("MockV2Router");
    const factory = await deploy("MockV2Factory");
    const adapter = await deploy("AchV2ExecutionAdapter", [executor.address, router.target, factory.target]);
    const path = (p) => abi.encode(["address[]"], [p]);
    await rejected(adapter.execute(a.target, b.target, 10, path([a.target,b.target]), executor.address), "pool");
    await rejected(adapter.execute(a.target, b.target, 10, path([a.target,c.target]), executor.address), "endpoints");
    await factory.setPair(a.target, c.target, router.target);
    await rejected(adapter.execute(a.target, b.target, 10, path([a.target,c.target,a.target,b.target]), executor.address), "cycle");
    await rejected(adapter.execute(a.target, b.target, 10, path([a.target,b.target]), executor.address, {value: 1}), "ERC20 only");
  });

  for (const model of [1, 2]) {
    it(`V3 model ${model} rejects partial fills atomically and clears allowance on full fills`, async function () {
      const [executor] = await ethers.getSigners();
      const [a, b] = await tokens();
      const router = await deploy("ExecutionPartialV3RouterMock");
      const factory = await deploy("MockV3Factory");
      const adapter = await deploy("AchV3ExecutionAdapter", [executor.address,router.target,factory.target,model]);
      await factory.setPool(a.target,b.target,500,router.target);
      await a.mint(adapter.target,1017);
      await b.mint(router.target,10000);
      const data = abi.encode(["uint24"],[500]);
      await router.setFillBps(9000);
      await rejected(adapter.execute(a.target,b.target,1000,data,executor.address), "partial input");
      assert.equal(await a.balanceOf(adapter.target),1017n);
      assert.equal(await b.balanceOf(executor.address),0n);
      assert.equal(await a.allowance(adapter.target,router.target),0n);
      await router.setFillBps(10000);
      await adapter.execute(a.target,b.target,1000,data,executor.address);
      assert.equal(await a.balanceOf(adapter.target),17n);
      assert.equal(await b.balanceOf(executor.address),2000n);
      assert.equal(await a.allowance(adapter.target,router.target),0n);
      await rejected(adapter.execute(a.target,b.target,1,abi.encode(["uint24"],[3000]),executor.address), "pool");
      await rejected(adapter.execute(a.target,b.target,1,data+"00",executor.address), "payload");
    });
  }

  it("V4 executes an unregistered key, rejects partial fills and applies hook revocation immediately", async function () {
    const [executor, stranger] = await ethers.getSigners();
    const [a, b, hook] = await tokens();
    const manager = await deploy("MockPoolManager");
    const adapter = await deploy("AchV4ExecutionAdapter",[executor.address,manager.target,executor.address]);
    await rejected(adapter.renounceOwnership(), "ownership required");
    await a.mint(adapter.target,1017);
    await b.mint(manager.target,10000);
    const sorted = BigInt(a.target) < BigInt(b.target);
    const key = [sorted?a.target:b.target, sorted?b.target:a.target,500,10,hook.target];
    const payload = (hookData = "0x") => abi.encode([keyType,"bool","uint160","bytes"],[key,sorted,0,hookData]);
    await rejected(adapter.connect(stranger).setHookAllowed(hook.target,true), "OwnableUnauthorizedAccount");
    await rejected(adapter.execute(a.target,b.target,1000,payload(),executor.address), "hook not allowed");
    await adapter.setHookAllowed(hook.target,true);
    await manager.setFillBps(9000);
    await rejected(adapter.execute(a.target,b.target,1000,payload(),executor.address), "partial fill");
    assert.equal(await a.balanceOf(adapter.target),1017n);
    await manager.setFillBps(10000);
    await rejected(adapter.execute(a.target,b.target,1000,payload("0x"+"01".repeat(1025)),executor.address), "hook data");
    await adapter.execute(a.target,b.target,1000,payload("0x1234"),executor.address);
    assert.equal(await a.balanceOf(adapter.target),17n);
    assert.equal(await b.balanceOf(executor.address),2000n);
    await adapter.setHookAllowed(hook.target,false);
    await rejected(adapter.execute(a.target,b.target,1,payload(),executor.address), "hook not allowed");
    await rejected(adapter.unlockCallback("0x"), "not manager");
    await network.provider.send("hardhat_setBalance",[manager.target,"0x100000000000000000"]);
    await network.provider.send("hardhat_impersonateAccount",[manager.target]);
    const managerSigner = await ethers.getSigner(manager.target);
    await rejected(adapter.connect(managerSigner).unlockCallback("0x"), "callback context");
    await network.provider.send("hardhat_stopImpersonatingAccount",[manager.target]);
  });

  it("V4 handles raw native input and output without wrappers", async function () {
    const [executor] = await ethers.getSigners();
    const [a] = await tokens();
    const manager = await deploy("MockPoolManager");
    const adapter = await deploy("AchV4ExecutionAdapter",[executor.address,manager.target,executor.address]);
    const key = [ethers.ZeroAddress,a.target,500,10,ethers.ZeroAddress];
    const payload = (direction) => abi.encode([keyType,"bool","uint160","bytes"],[key,direction,0,"0x"]);
    await a.mint(manager.target,10000);
    await adapter.execute(ethers.ZeroAddress,a.target,1000,payload(true),executor.address,{value:1000});
    assert.equal(await a.balanceOf(executor.address),2000n);
    assert.equal(await ethers.provider.getBalance(adapter.target),0n);
    await a.mint(adapter.target,1017);
    await executor.sendTransaction({to:manager.target,value:10000});
    assert.equal(await adapter.execute.staticCall(a.target,ethers.ZeroAddress,1000,payload(false),executor.address),2000n);
    await adapter.execute(a.target,ethers.ZeroAddress,1000,payload(false),executor.address);
    assert.equal(await a.balanceOf(adapter.target),17n);
    assert.equal(await ethers.provider.getBalance(adapter.target),0n);
  });

  it("V4 rejects changed, missing and replayed callbacks and an unsettled manager exit", async function () {
    const [executor] = await ethers.getSigners();
    const [a,b] = await tokens();
    const manager = await deploy("ExecutionV4ManagerMock");
    const adapter = await deploy("AchV4ExecutionAdapter",[executor.address,manager.target,executor.address]);
    await a.mint(adapter.target,1017);
    await b.mint(manager.target,10000);
    const sorted = BigInt(a.target) < BigInt(b.target);
    const key = [sorted?a.target:b.target,sorted?b.target:a.target,500,10,ethers.ZeroAddress];
    const data = abi.encode([keyType,"bool","uint160","bytes"],[key,sorted,0,"0x"]);
    for (const [mode, reason] of [[1,"callback context"],[2,"missing callback"],[3,"callback context"],[4,"currency not settled"]]) {
      await manager.setMode(mode);
      await rejected(adapter.execute(a.target,b.target,1000,data,executor.address),reason);
      assert.equal(await a.balanceOf(adapter.target),1017n);
      assert.equal(await b.balanceOf(executor.address),0n);
    }
    await manager.setMode(0);
    await adapter.execute(a.target,b.target,1000,data,executor.address);
    assert.equal(await a.balanceOf(adapter.target),17n);
    assert.equal(await b.balanceOf(executor.address),2000n);
  });

  it("Aerodrome stable/volatile path checks factories, continuity and exact consumption", async function () {
    const [executor] = await ethers.getSigners();
    const [a,b,c] = await tokens();
    const router = await deploy("ExecutionAeroRouterMock");
    const adapter = await deploy("AchAerodromeExecutionAdapter",[executor.address,router.target,router.target]);
    await router.setPool(a.target,b.target,true,router.target);
    await router.setPool(b.target,c.target,false,router.target);
    await a.mint(adapter.target,1017);
    await c.mint(router.target,10000);
    const legs = [[a.target,b.target,true,router.target],[b.target,c.target,false,router.target]];
    const payload = (r) => abi.encode([aeroType],[r]);
    const wrongFactory = [[a.target,b.target,true,a.target],legs[1]];
    await rejected(adapter.execute(a.target,c.target,1000,payload(wrongFactory),executor.address), "route");
    await router.setFillBps(9000);
    await rejected(adapter.execute(a.target,c.target,1000,payload(legs),executor.address), "partial input");
    assert.equal(await a.balanceOf(adapter.target),1017n);
    assert.equal(await c.balanceOf(executor.address),0n);
    await router.setFillBps(10000);
    await adapter.execute(a.target,c.target,1000,payload(legs),executor.address);
    assert.equal(await a.balanceOf(adapter.target),17n);
    assert.equal(await c.balanceOf(executor.address),2000n);
    assert.equal(await a.allowance(adapter.target,router.target),0n);
    const disconnected = [legs[0],[a.target,c.target,false,router.target]];
    await rejected(adapter.execute(a.target,c.target,1,payload(disconnected),executor.address), "continuity");
  });
});
