// Verify the deployed Synthra source; SYNTHRA_SEND=1 permits one 0.0001 EURC
// aggregator smoke swap, saved by transaction hash so reruns do not repeat it.
const fs = require("fs");
const path = require("path");
const assert = require("node:assert/strict");
const { ethers: e } = require("hardhat");
const FILE = path.join(__dirname, "../reports/synthra-v3-adapter-verification.json");

async function main() {
  const d = JSON.parse(fs.readFileSync(path.join(__dirname, "../deployments/arcMainnet-aggregator-v3.json")));
  const source = d.extraSources.find(s => s.sourceId === "SYNTHRA_V3");
  assert.ok(source);
  assert.equal((await e.provider.getNetwork()).chainId, 5042n);
  const [signer] = await e.getSigners();
  const adapter = await e.getContractAt("AchV3Router02NativeTokenAdapter", source.adapter);
  const engine = await e.getContractAt("AchQuoteEngine", d.contracts.quoteEngine);
  const router = await e.getContractAt("AchExecutionRouter", d.contracts.executionRouter);
  const fees = await e.getContractAt("AchFeeController", d.contracts.feeController);
  for (const [method, expected] of [["router", source.router], ["factory", source.factory], ["quoter", source.quoter],
    ["wusdc", source.nativeAsset], ["executor", d.contracts.executionRouter], ["owner", signer.address]]) {
    assert.equal(await adapter[method](), expected, `${method} mismatch`);
  }
  assert.equal(await adapter.nativeScale(), 1000000000000n);
  assert.equal(await adapter.routerModel(), 2n);
  assert.equal(await adapter.protocolId(), 2n);
  assert.equal(e.keccak256(await e.provider.getCode(source.adapter)), source.deploymentProof.runtimeCodeHash);
  const info = await engine.adapterExecutionInfo(source.adapterIndex);
  assert.equal(info.adapter, source.adapter);
  assert.equal(info.active, true);
  assert.equal(info.liquidityDomain, source.liquidityDomain);
  const meta = await engine.adapterMetadata(source.adapterIndex);
  assert.equal(meta.sourceId, e.encodeBytes32String("SYNTHRA_V3"));
  assert.equal(meta.factory, source.factory);
  assert.equal(meta.router, source.router);
  assert.equal(meta.quoter, source.quoter);
  const tokenIn = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";
  const tokenOut = e.ZeroAddress;
  const amount = 100n;
  const block = await e.provider.getBlockNumber();
  const [ercOut] = await adapter.quote.staticCall(tokenIn, source.nativeAsset, amount, { blockTag: block });
  const [nativeOut] = await adapter.quote.staticCall(tokenIn, tokenOut, amount, { blockTag: block });
  assert.ok(ercOut > 0n);
  assert.equal(nativeOut, ercOut * 1000000000000n);
  const report = fs.existsSync(FILE) ? JSON.parse(fs.readFileSync(FILE)) : {};
  Object.assign(report, { chainId: 5042, adapter: source.adapter, sourceId: source.sourceId,
    sourceIndex: source.adapterIndex, sourceMask: source.adapterMask, verificationBlock: block,
    configurationVerified: true, erc20QuotedOut: ercOut.toString(), nativeQuotedOut: nativeOut.toString(),
    nativeScaleVerified: true, executionRouter: d.contracts.executionRouter, quoteEngine: d.contracts.quoteEngine });
  const save = () => fs.writeFileSync(FILE, JSON.stringify(report, null, 2) + "\n");
  save();
  console.log("Adapter configuration and native conversion verified", source.adapter);
  if (process.env.SYNTHRA_SEND !== "1" || report.swap?.status === 1) {
    console.log(JSON.stringify(report, null, 2)); return;
  }
  const token = new e.Contract(tokenIn, ["function allowance(address,address) view returns(uint256)", "function approve(address,uint256) returns(bool)"], signer);
  if (!report.swap) {
    if (await token.allowance(signer.address, router.target) < amount) {
      const tx = await token.approve(router.target, amount);
      report.approvalHash = tx.hash;
      save();
      assert.equal((await tx.wait()).status, 1);
    }
    const [gross, net, route] = await engine.quoteNetWithOptions.staticCall(tokenIn, tokenOut, amount, BigInt(source.adapterMask), 1);
    assert.ok(net > 0n && gross > net);
    const [segments] = e.AbiCoder.defaultAbiCoder().decode(["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], route);
    assert.equal(segments.length, 1);
    assert.equal(segments[0].adapterIdx, BigInt(source.adapterIndex));
    const args = [tokenIn, tokenOut, amount, net * 98n / 100n, signer.address, e.ZeroAddress,
      route, BigInt(source.adapterMask), await fees.feeBps(), (await e.provider.getBlock("latest")).timestamp + 1200];
    const method = router.swapWithSourceMaskAndMaxFee;
    const simulated = await method.staticCall(...args);
    assert.ok(simulated >= args[3]);
    const gas = await method.estimateGas(...args);
    const tx = await method(...args, { gasLimit: gas * 125n / 100n });
    report.swap = { hash: tx.hash, amountIn: amount.toString(), tokenIn, tokenOut,
      grossQuoted: gross.toString(), netQuoted: net.toString(), minimum: args[3].toString(), simulated: simulated.toString() };
    save();
    console.log("Aggregator smoke swap", tx.hash);
    await tx.wait();
  }
  const receipt = await e.provider.getTransactionReceipt(report.swap.hash);
  assert.ok(receipt, "Swap pending; rerun to verify the saved hash");
  assert.equal(receipt.status, 1);
  const swap = receipt.logs.filter(l => l.address.toLowerCase() === router.target.toLowerCase())
    .map(l => { try { return router.interface.parseLog(l); } catch { return null; } })
    .find(l => l?.name === "Swapped");
  assert.ok(swap);
  assert.equal(swap.args.tokenIn, tokenIn);
  assert.equal(swap.args.tokenOut, tokenOut);
  assert.equal(swap.args.recipient, signer.address);
  assert.ok(swap.args.netOut >= BigInt(report.swap.minimum));
  Object.assign(report.swap, { status: receipt.status, blockNumber: receipt.blockNumber,
    actualGrossOut: swap.args.grossOut.toString(), actualNetOut: swap.args.netOut.toString(),
    gasUsed: receipt.gasUsed.toString(), gasCostNative: e.formatEther(receipt.gasUsed * receipt.gasPrice) });
  report.verifiedAt = new Date().toISOString();
  save();
  console.log(JSON.stringify(report, null, 2));
}
main().catch(err => { console.error(err.shortMessage || err.reason || err.message); process.exitCode = 1; });
