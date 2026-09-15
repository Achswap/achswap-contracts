// Verify the registered UnitFlow source. UNITFLOW_AGG_SEND=1 permits one tiny
// KTEST -> native-USDC aggregator smoke swap; reruns reuse its saved tx hash.
const fs = require("fs");
const path = require("path");
const assert = require("node:assert/strict");
const { ethers: e } = require("hardhat");

const FILE = path.join(__dirname, "../reports/unitflow-v3-adapter-verification.json");
const KTEST = "0x7555A09d2a6798fd863C014d54226E15b45B5085";
const NATIVE = e.ZeroAddress;
const AMOUNT_IN = 1_000_000_000_000n;

async function main() {
  const deployment = JSON.parse(fs.readFileSync(
    path.join(__dirname, "../deployments/arcMainnet-aggregator-v3.json"), "utf8"));
  const source = deployment.extraSources.find((item) => item.sourceId === "UNITFLOW_V3");
  assert.ok(source, "UNITFLOW_V3 missing from deployment record");
  assert.equal((await e.provider.getNetwork()).chainId, 5042n);
  const [signer] = await e.getSigners();
  const adapter = await e.getContractAt("AchV3LegacyQuoterNativeTokenAdapter", source.adapter);
  const engine = await e.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const router = await e.getContractAt("AchExecutionRouter", deployment.contracts.executionRouter);
  const fees = await e.getContractAt("AchFeeController", deployment.contracts.feeController);

  for (const [method, expected] of [
    ["router", source.router],
    ["factory", source.factory],
    ["quoter", source.quoter],
    ["wusdc", source.nativeAsset],
    ["executor", deployment.contracts.executionRouter],
    ["owner", signer.address],
  ]) assert.equal(await adapter[method](), expected, `${method} mismatch`);
  assert.equal(await adapter.nativeScale(), 1_000_000_000_000n);
  assert.equal(await adapter.routerModel(), 1n);
  assert.equal(await adapter.quoterModel(), 1n);
  assert.equal(await adapter.protocolId(), 2n);
  assert.deepEqual(
    await Promise.all([0, 1, 2, 3].map(async (index) => Number(await adapter.feeTiers(index)))),
    [100, 500, 3000, 10000],
  );
  assert.deepEqual(
    await Promise.all([0, 1, 2, 3, 4].map(async (index) => Number(await adapter.feeSplitBps(index)))),
    [2000, 3000, 5000, 7000, 8000],
  );
  assert.equal(e.keccak256(await e.provider.getCode(source.adapter)), source.deploymentProof.runtimeCodeHash);

  assert.equal(await engine.adapterCount(), BigInt(3 + deployment.extraSources.length + (deployment.retiredSources || []).length));
  const info = await engine.adapterExecutionInfo(source.adapterIndex);
  assert.equal(info.adapter, source.adapter);
  assert.equal(info.active, true);
  assert.equal(info.liquidityDomain, source.liquidityDomain);
  const metadata = await engine.adapterMetadata(source.adapterIndex);
  assert.equal(metadata.sourceId, e.encodeBytes32String("UNITFLOW_V3"));
  assert.equal(metadata.factory, source.factory);
  assert.equal(metadata.router, source.router);
  assert.equal(metadata.quoter, source.quoter);

  const block = await e.provider.getBlockNumber();
  const [ercOut, adapterRoute] = await adapter.quote.staticCall(
    KTEST, source.nativeAsset, AMOUNT_IN, { blockTag: block });
  const [nativeOut, nativeRoute] = await adapter.quote.staticCall(
    KTEST, NATIVE, AMOUNT_IN, { blockTag: block });
  assert.ok(ercOut > 0n);
  assert.equal(nativeOut, ercOut * 1_000_000_000_000n);
  assert.equal(nativeRoute, adapterRoute);
  assert.equal(
    await adapter.quoteOnPath.staticCall(KTEST, NATIVE, AMOUNT_IN / 2n, nativeRoute,
      { blockTag: block }),
    (await adapter.quote.staticCall(KTEST, NATIVE, AMOUNT_IN / 2n, { blockTag: block }))[0],
  );

  const report = fs.existsSync(FILE) ? JSON.parse(fs.readFileSync(FILE, "utf8")) : {};
  Object.assign(report, {
    chainId: 5042,
    adapter: source.adapter,
    sourceId: source.sourceId,
    sourceIndex: source.adapterIndex,
    sourceMask: source.adapterMask,
    verificationBlock: block,
    configurationVerified: true,
    routerModel: "legacy",
    quoterModel: "legacy",
    erc20QuotedOut: ercOut.toString(),
    nativeQuotedOut: nativeOut.toString(),
    nativeScaleVerified: true,
    executionRouter: deployment.contracts.executionRouter,
    quoteEngine: deployment.contracts.quoteEngine,
  });
  const save = () => fs.writeFileSync(FILE, JSON.stringify(report, null, 2) + "\n");
  save();
  console.log("UnitFlow adapter configuration and live quote verified", source.adapter);

  if (process.env.UNITFLOW_AGG_SEND !== "1" || report.swap?.status === 1) {
    console.log(JSON.stringify(report, null, 2));
    return;
  }

  const token = new e.Contract(KTEST, [
    "function allowance(address,address) view returns(uint256)",
    "function approve(address,uint256) returns(bool)",
    "function balanceOf(address) view returns(uint256)",
  ], signer);
  if (!report.swap) {
    if (await token.allowance(signer.address, router.target) < AMOUNT_IN) {
      const approval = await token.approve(router.target, AMOUNT_IN);
      report.approvalHash = approval.hash;
      save();
      assert.equal((await approval.wait()).status, 1);
    }
    const [gross, net, route] = await engine.quoteNetWithOptions.staticCall(
      KTEST, NATIVE, AMOUNT_IN, BigInt(source.adapterMask), 1);
    assert.ok(net > 0n && gross > net);
    const [segments] = e.AbiCoder.defaultAbiCoder().decode(
      ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"], route);
    assert.equal(segments.length, 1);
    assert.equal(segments[0].adapterIdx, BigInt(source.adapterIndex));
    assert.equal(segments[0].bps, 10_000n);
    const latest = await e.provider.getBlock("latest");
    const args = [
      KTEST,
      NATIVE,
      AMOUNT_IN,
      net * 98n / 100n,
      signer.address,
      e.ZeroAddress,
      route,
      BigInt(source.adapterMask),
      await fees.feeBps(),
      latest.timestamp + 1_200,
    ];
    const method = router.swapWithSourceMaskAndMaxFee;
    const simulated = await method.staticCall(...args);
    assert.ok(simulated >= args[3]);
    const gas = await method.estimateGas(...args);
    const transaction = await method(...args, { gasLimit: gas * 125n / 100n });
    report.swap = {
      hash: transaction.hash,
      amountIn: AMOUNT_IN.toString(),
      tokenIn: KTEST,
      tokenOut: NATIVE,
      grossQuoted: gross.toString(),
      netQuoted: net.toString(),
      minimum: args[3].toString(),
      simulated: simulated.toString(),
      estimatedGas: gas.toString(),
    };
    save();
    console.log("UnitFlow aggregator smoke swap", transaction.hash);
    await transaction.wait();
  }

  const receipt = await e.provider.getTransactionReceipt(report.swap.hash);
  assert.ok(receipt, "Swap pending; rerun to verify the saved hash");
  assert.equal(receipt.status, 1);
  const swap = receipt.logs
    .filter((log) => log.address.toLowerCase() === router.target.toLowerCase())
    .map((log) => { try { return router.interface.parseLog(log); } catch { return null; } })
    .find((log) => log?.name === "Swapped");
  assert.ok(swap);
  assert.equal(swap.args.tokenIn, KTEST);
  assert.equal(swap.args.tokenOut, NATIVE);
  assert.equal(swap.args.recipient, signer.address);
  assert.ok(swap.args.netOut >= BigInt(report.swap.minimum));
  assert.equal(await token.balanceOf(adapter.target), 0n, "adapter retained KTEST");
  Object.assign(report.swap, {
    status: receipt.status,
    blockNumber: receipt.blockNumber,
    actualGrossOut: swap.args.grossOut.toString(),
    actualNetOut: swap.args.netOut.toString(),
    gasUsed: receipt.gasUsed.toString(),
    gasCostNative: e.formatEther(receipt.gasUsed * receipt.gasPrice),
  });
  report.verifiedAt = new Date().toISOString();
  save();
  console.log(JSON.stringify(report, null, 2));
}

main().catch((error) => {
  console.error(error.shortMessage || error.reason || error.message);
  process.exitCode = 1;
});
