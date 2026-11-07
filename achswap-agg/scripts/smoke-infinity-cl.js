// Read-only post-deployment checks. Never reads .env, signs, activates or trades.
const fs = require("node:fs");
const { ethers } = require("ethers");
const equal = (a, b) => a.toLowerCase() === b.toLowerCase();
async function main() {
  const record = JSON.parse(fs.readFileSync("deployments/arcMainnet-infinity-cl-adapter.json", "utf8"));
  const before = JSON.parse(fs.readFileSync("reports/pancake-compatibility-2026-11-07.json", "utf8"));
  const artifact = JSON.parse(fs.readFileSync("artifacts/src/v2/AchRouteExecutorV2.sol/AchRouteExecutorV2.json", "utf8"));
  const provider = new ethers.JsonRpcProvider("https://rpc.mainnet.arc.io", 5042, { staticNetwork: true, batchMaxCount: 5 });
  try {
    if (Number(BigInt(await provider.send("eth_chainId", []))) !== record.chainId) throw new Error("Wrong chain");
    const ex = new ethers.Contract(record.executor, artifact.abi, provider);
    if (await ex.paused()) throw new Error("Executor paused");
    if (!equal(await ex.owner(), record.owner)) throw new Error("Owner changed");
    const hash = ethers.keccak256(await provider.getCode(record.contract.address));
    if (hash !== record.testedRuntimeHash) throw new Error("Deployed runtime differs from tested build");
    const priorAdapters = [];
    for (const old of before.adapters) {
      const current = await ex.adapters(old.id);
      if (!equal(current.implementation, old.implementation) || current.active !== old.active) throw new Error("Existing adapter changed");
      priorAdapters.push({ id: old.id, unchanged: true, active: current.active });
    }
    const current = await ex.adapters(record.adapterId), pending = await ex.pendingAdapters(record.adapterId);
    if (current.active || current.implementation !== ethers.ZeroAddress || !equal(pending.implementation, record.contract.address)) throw new Error("Unexpected pending registry state");
    let earlyActivationRejected = false;
    try { await ex.activateAdapter.staticCall(record.adapterId); }
    catch (error) {
      const data = typeof error.data === "string" ? error.data : error.info?.error?.data;
      earlyActivationRejected = data?.slice(0, 10) === ex.interface.getError("Timelocked").selector;
    }
    if (!earlyActivationRejected) throw new Error("Early activation did not fail with Timelocked");
    const txs = [];
    let totalGasCost = 0n;
    for (const kind of ["deploy", "schedule"]) {
      const intent = record.intents[kind];
      const receipt = await provider.getTransactionReceipt(intent.hash);
      const tx = await provider.getTransaction(intent.hash);
      if (!receipt || receipt.status !== 1 || !tx || !equal(tx.from, record.owner) || tx.nonce !== intent.nonce) throw new Error("Transaction receipt/intent mismatch");
      if (kind === "deploy" && !equal(receipt.contractAddress, record.contract.address)) throw new Error("Creation address mismatch");
      if (kind === "schedule" && (!equal(tx.to, record.executor)
          || tx.data !== ex.interface.encodeFunctionData("scheduleAdapter", [record.adapterId, record.contract.address]))) throw new Error("Schedule calldata mismatch");
      totalGasCost += receipt.gasUsed * receipt.gasPrice;
      txs.push({ kind, hash: receipt.hash, block: receipt.blockNumber, nonce: tx.nonce, gasUsed: receipt.gasUsed.toString() });
    }
    const report = { checkedAt: new Date().toISOString(), chainId: record.chainId, passed: true, readOnly: true,
      adapterId: record.adapterId, address: record.contract.address, runtimeCodeHash: hash,
      deployedRuntimeMatchesTestedBuild: true, pendingImplementation: pending.implementation, active: current.active,
      validAt: pending.validAt.toString(), validAtUTC: new Date(Number(pending.validAt) * 1000).toISOString(),
      earlyActivationRejected, priorAdapters, transactions: txs, totalGasCostUSDC: ethers.formatEther(totalGasCost),
      transactionsSentBySmokeCheck: 0, applicationSourceEnabled: false };
    fs.writeFileSync("reports/infinity-cl-live-smoke-2026-11-07.json", JSON.stringify(report, null, 2) + "\n");
    console.log(JSON.stringify(report));
  } finally { provider.destroy(); }
}
main().catch(error => { console.error(JSON.stringify({ smokeFailed: true, message: error.shortMessage || error.message })); process.exitCode = 1; });
