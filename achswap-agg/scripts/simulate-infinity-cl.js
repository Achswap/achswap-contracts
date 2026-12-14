// Real Arc eth_call, including native-USDC and blacklist precompiles. Never signs.
const fs = require("node:fs");
const { ethers } = require("ethers");
const EX = "0xF69036De0e32566CfF7C79c29229D441cdE3e48E";
const MANAGER = "0xa0ffb9c1ce1fe56963b0321b32e7a0302114058b";
const VAULT = "0x238a358808379702088667322f80ac48bad5e6c4";
const USDC = "0x3600000000000000000000000000000000000000";
const WETH = "0x128cc466b61f542da60c70e3aa11c10e19b84edb";
const KEY = "tuple(address currency0,address currency1,address hooks,address poolManager,uint24 fee,bytes32 parameters)";
const key = [WETH, USDC, ethers.ZeroAddress, MANAGER, 90, ethers.toBeHex(65536, 32)];
const managerHash = "0x3caf72836cb6603c6af03bba1578ec70ece8c3e5b1d0ef73667b5fbd74b02a0f";
const vaultHash = "0x79d6412f6d93607104d7c2fa76d4e5f5d77c29002187d818f24f04e54127e90b";
async function main() {
  const proof = JSON.parse(fs.readFileSync("reports/infinity-cl-fork-2026-11-07.json", "utf8"));
  if (!proof.localForkOnly || !proof.timelockEnforced || !proof.registryOverride || proof.realExecutor !== EX) throw new Error("Missing fork proof");
  const provider = new ethers.JsonRpcProvider("https://rpc.mainnet.arc.io", 5042, { staticNetwork: true, batchMaxCount: 5 });
  try {
    if (Number(BigInt(await provider.send("eth_chainId", []))) !== 5042) throw new Error("Wrong chain");
    const deployed = process.env.DEPLOYED_INFINITY === "YES"
      ? JSON.parse(fs.readFileSync("deployments/arcMainnet-infinity-cl-adapter.json", "utf8")) : null;
    const adapter = deployed ? ethers.getAddress(deployed.contract.address)
      : ethers.getAddress("0x" + ethers.id("achswap.infinity.adapter.simulation.2026-11-07").slice(-40));
    const probe = ethers.getAddress("0x" + ethers.id("achswap.infinity.roundtrip.simulation.2026-11-07").slice(-40));
    const sender = ethers.getAddress("0x" + ethers.id("achswap.infinity.funder.simulation.2026-11-07").slice(-40));
    const iface = new ethers.Interface([`function roundTrip(address executor,uint16 adapterId,${KEY} key) payable returns(uint256 bought,uint256 nativeReturned)`]);
    const amount = 100000000000000000n; // 0.1 native USDC, routed as 100000 ERC20 units.
    const overrides = {
      [EX]: { stateDiff: { [proof.registryOverride.slot]: ethers.toBeHex(BigInt(adapter) | (1n << 160n), 32) } },
      ...(!deployed ? { [adapter]: { code: proof.adapterRuntime } } : {}),
      [probe]: { code: proof.probeRuntime },
      [sender]: { balance: ethers.toQuantity(10n ** 21n) },
    };
    const safe = (await provider.getBlockNumber()) - 64;
    if (deployed && safe < deployed.contract.blockNumber) throw new Error("Wait for 64 deployment confirmations before the post-deployment proof");
    const blocks = deployed ? [safe] : [...new Set([proof.forkBlock, safe])];
    const runs = [];
    for (const block of blocks) {
      const tag = ethers.toQuantity(block);
      const [a, p, f, manager, vault, header] = await Promise.all([
        provider.send("eth_getCode", [adapter, tag]), provider.send("eth_getCode", [probe, tag]),
        provider.send("eth_getCode", [sender, tag]), provider.send("eth_getCode", [MANAGER, tag]),
        provider.send("eth_getCode", [VAULT, tag]), provider.send("eth_getBlockByNumber", [tag, false]),
      ]);
      if ([p, f].some(code => code !== "0x") || (!deployed && a !== "0x")) throw new Error("Simulation address already has code");
      if (deployed && ethers.keccak256(a) !== ethers.keccak256(proof.adapterRuntime)) throw new Error("Deployed adapter differs from tested runtime");
      if (ethers.keccak256(manager) !== managerHash || ethers.keccak256(vault) !== vaultHash) throw new Error("Infinity code changed");
      const result = await provider.send("eth_call", [{ from: sender, to: probe, value: ethers.toQuantity(amount),
        gas: "0x989680", data: iface.encodeFunctionData("roundTrip", [EX, 8, key]) }, tag, overrides]);
      const [bought, returned] = iface.decodeFunctionResult("roundTrip", result);
      if (bought <= 0n || returned <= 0n) throw new Error("Nonpositive round trip");
      runs.push({ block, blockHash: header.hash, nativeIn: amount.toString(), bought: bought.toString(), nativeReturned: returned.toString() });
    }
    const report = { checkedAt: new Date().toISOString(), chainId: 5042, passed: true, publicRPCOnly: true,
      nativeUSDCMocked: false, blacklistPolicyMocked: false, infinityContractsMocked: false, executorCodeMocked: false,
      registryOverrideSlot: proof.registryOverride.slot, simulatedAdapter: adapter, adapterRuntimeHash: ethers.keccak256(proof.adapterRuntime),
      deployedAdapterCodeUsed: Boolean(deployed), adapterCodeOverridden: !deployed,
      stateOverridesOnly: true, transactionsSigned: 0, transactionsSent: 0, runs };
    const output = deployed ? "reports/infinity-cl-arc-deployed-simulation-2026-11-07.json"
      : "reports/infinity-cl-arc-simulation-2026-11-07.json";
    fs.writeFileSync(output, JSON.stringify(report, null, 2) + "\n");
    console.log(JSON.stringify(report));
  } finally { provider.destroy(); }
}
main().catch(error => { console.error(JSON.stringify({ simulationFailed: true, message: error.shortMessage || error.message })); process.exitCode = 1; });
