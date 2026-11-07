// Public Arc RPC seeds a local fork. No live transactions or real keys are used.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const { ethers, network } = require("hardhat");
const FORK = process.env.FORK_INFINITY === "1";
const EX = "0xF69036De0e32566CfF7C79c29229D441cdE3e48E";
const OWNER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";
const MANAGER = "0xa0ffb9c1ce1fe56963b0321b32e7a0302114058b";
const VAULT = "0x238a358808379702088667322f80ac48bad5e6c4";
const USDC = "0x3600000000000000000000000000000000000000";
const WETH = "0x128cc466b61f542da60c70e3aa11c10e19b84edb";
const KEY = "tuple(address currency0,address currency1,address hooks,address poolManager,uint24 fee,bytes32 parameters)";
const abi = ethers.AbiCoder.defaultAbiCoder();
const word = (v, n) => BigInt(v).toString(16).padStart(n * 2, "0");
const key = [WETH, USDC, ethers.ZeroAddress, MANAGER, 90, "0x" + word(65536, 32)];
const data = abi.encode([KEY, "uint160"], [key, 0]);
const pack = (amount, out) => "0x0201" + word(amount, 16) + "01" + word(8, 2) + out.slice(2) + word((data.length - 2) / 2, 2) + data.slice(2);
const tokenABI = ["function balanceOf(address) view returns(uint256)", "function approve(address,uint256) returns(bool)", "function transfer(address,uint256) returns(bool)"];
async function impersonate(address) {
  await network.provider.send("hardhat_impersonateAccount", [address]);
  await network.provider.send("hardhat_setBalance", [address, "0x3635c9adc5dea00000"]);
  return ethers.getSigner(address);
}
(FORK ? describe : describe.skip)("Infinity CL real Arc manager/vault fork", function () {
  this.timeout(240000);
  it("deploys, schedules, waits, activates and executes both directions through the live executor", async () => {
    await network.provider.send("evm_mine", []);
    const [user] = await ethers.getSigners();
    const executor = await ethers.getContractAt("AchRouteExecutorV2", EX);
    const slot = await executor.adapters(8), pending = await executor.pendingAdapters(8);
    assert.equal(slot.implementation, ethers.ZeroAddress, "never reuse a live adapter ID");
    assert.equal(pending.implementation, ethers.ZeroAddress, "never overwrite a pending registration");
    const adapter = await (await ethers.getContractFactory("AchInfinityCLAdapterV2")).deploy(EX, MANAGER, VAULT);
    await adapter.waitForDeployment();
    const owner = await impersonate(OWNER);
    await executor.connect(owner).scheduleAdapter(8, adapter.target);
    await assert.rejects(executor.activateAdapter(8), /Timelocked/);
    await network.provider.send("evm_increaseTime", [172801]);
    await network.provider.send("evm_mine", []);
    await executor.activateAdapter(8);
    assert.equal((await executor.adapters(8)).implementation, adapter.target);
    const usdc = new ethers.Contract(USDC, tokenABI, user);
    const weth = new ethers.Contract(WETH, tokenABI, user);
    const nativeBalance = await ethers.provider.getBalance(user.address);
    const usdcBalance = await usdc.balanceOf(user.address);
    console.log("Arc fork native/ERC20 starting balances", nativeBalance.toString(), usdcBalance.toString());
    // Hardhat cannot execute Arc's native transfer precompile 0x1800... . Keep
    // the real manager/vault/executor and replace only the ERC20 view on this local fork.
    // Native transfers are separately verified by public Arc eth_call overrides.
    const originalImplementation = await new ethers.Contract(USDC,
      ["function implementation() view returns(address)"], ethers.provider).implementation();
    assert.notEqual(originalImplementation, ethers.ZeroAddress);
    const shim = await (await ethers.getContractFactory("ArcUsdcForkShim")).deploy(originalImplementation);
    await shim.waitForDeployment();
    await network.provider.send("hardhat_setCode", [USDC, await ethers.provider.getCode(shim.target)]);
    // Native input follows the real executor's alias path and needs no ERC20 approval.
    const fee = await executor.feeConfig();
    const deadline = BigInt((await ethers.provider.getBlock("latest")).timestamp + 600);
    const amountIn = 100000n; // 0.1 USDC, small enough for this real pool's current depth.
    const wethBefore = await weth.balanceOf(user.address);
    const buy = [ethers.ZeroAddress, WETH, user.address, amountIn * 10n ** 12n, 1, deadline, fee.version];
    let quoted;
    try {
      quoted = await executor.connect(user).execute.staticCall(buy, [ethers.ZeroAddress, 0], pack(amountIn, WETH), { value: amountIn * 10n ** 12n });
    } catch (error) {
      const trace = await network.provider.send("debug_traceCall", [{ from: user.address, to: EX,
        data: executor.interface.encodeFunctionData("execute", [buy, [ethers.ZeroAddress, 0], pack(amountIn, WETH)]),
        value: ethers.toQuantity(amountIn * 10n ** 12n), gas: "0x989680" }, "latest", { disableMemory: false, disableStorage: true }]);
      const tail = trace.structLogs.filter(row => ["CALL", "STATICCALL", "DELEGATECALL", "REVERT", "INVALID"].includes(row.op))
        .slice(-20).map(row => ({ pc: row.pc, op: row.op, depth: row.depth, stack: row.stack.slice(-7),
          input: ["CALL", "STATICCALL", "DELEGATECALL"].includes(row.op)
            ? "0x" + row.memory.join("").slice(Number(BigInt("0x" + row.stack.at(row.op === "CALL" ? -4 : -3))) * 2,
              Number(BigInt("0x" + row.stack.at(row.op === "CALL" ? -4 : -3))) * 2 + 136) : null }));
      fs.writeFileSync("reports/infinity-cl-fork-diagnostic.json", JSON.stringify({ failed: trace.failed, returnValue: trace.returnValue, tail }, null, 2));
      console.log("Fork diagnostic saved; no live writes");
      throw error;
    }
    assert.ok(quoted > 0n);
    await executor.connect(user).execute(buy, [ethers.ZeroAddress, 0], pack(amountIn, WETH), { value: amountIn * 10n ** 12n });
    const bought = (await weth.balanceOf(user.address)) - wethBefore;
    assert.equal(bought, quoted);
    await weth.approve(EX, bought);
    const usdcBefore = await usdc.balanceOf(OWNER);
    const sell = [WETH, USDC, OWNER, bought, 1, deadline, fee.version];
    const soldQuote = await executor.connect(user).execute.staticCall(sell, [ethers.ZeroAddress, 0], pack(bought, USDC));
    await executor.connect(user).execute(sell, [ethers.ZeroAddress, 0], pack(bought, USDC));
    assert.equal((await usdc.balanceOf(OWNER)) - usdcBefore, soldQuote);
    for (const token of [usdc, weth]) assert.equal(await token.balanceOf(adapter.target), 0n);
    const receipt = { checkedAt: new Date().toISOString(), forkBlock: Number(process.env.INFINITY_FORK_BLOCK || 30042646),
      publicRPCOnly: true, localForkOnly: true, usdcMocked: true, blacklistPrecompileMocked: true,
      nativePrecompileEmulated: false,
      realExecutor: EX, manager: MANAGER, vault: VAULT,
      timelockEnforced: true, adapterId: 8, amountIn: amountIn.toString(), bought: bought.toString(), sold: soldQuote.toString(),
      adapterRuntime: await ethers.provider.getCode(adapter.target), adapterAddressOnFork: adapter.target };
    const wanted = BigInt(adapter.target) | (1n << 160n);
    for (let slot = 0; slot < 24; slot++) {
      const storageKey = ethers.keccak256(abi.encode(["uint256", "uint256"], [8, slot]));
      const value = await ethers.provider.getStorage(EX, storageKey);
      if (BigInt(value) === wanted) receipt.registryOverride = { slot: storageKey, value, mappingSlot: slot };
    }
    assert.ok(receipt.registryOverride, "derive exact registry storage proof from the local registration");
    const probe = await (await ethers.getContractFactory("InfinityRoundTripProbe")).deploy();
    await probe.waitForDeployment();
    receipt.probeRuntime = await ethers.provider.getCode(probe.target);
    fs.writeFileSync("reports/infinity-cl-fork-2026-11-07.json", JSON.stringify(receipt, null, 2) + "\n");
  });
});
