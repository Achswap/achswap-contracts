// Read-only live dependency inspection. Never signs or broadcasts transactions.
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");
let stage = "provider chain id";

async function main() {
  const { ethers } = hre;
  const provider = ethers.provider;
  const network = await provider.getNetwork();
  if (network.chainId !== 5042n) throw new Error("Expected Arc chain 5042");
  stage = "latest block";
  const block = await provider.getBlock("latest");
  console.log(`Read-only inspection: chain ${network.chainId}, block ${block.number}`);
  const at = { blockTag: block.number };
  const record = JSON.parse(fs.readFileSync(path.join(__dirname, "../deployments/arcMainnet-aggregator-v3.json"), "utf8"));
  const safeAddress = ethers.getAddress("0x0dbd33291b0bc85e75465d0d7f261b4cf758bcf0");
  const [signer] = await ethers.getSigners();
  async function codeInfo(address) {
    if (!address || address === ethers.ZeroAddress) return null;
    const code = await provider.getCode(address, block.number);
    return { address, codeBytes: (code.length - 2) / 2, codeHash: ethers.keccak256(code) };
  }
  async function optionalCall(contract, method) {
    try { return await contract[method](at); } catch { return null; }
  }
  const safe = new ethers.Contract(safeAddress, [
    "function VERSION() view returns (string)", "function getOwners() view returns (address[])",
    "function getThreshold() view returns (uint256)", "function nonce() view returns (uint256)",
  ], provider);
  stage = "Safe public configuration";
  const safeValues = await Promise.all([codeInfo(safeAddress), optionalCall(safe, "VERSION"), optionalCall(safe, "getOwners"), optionalCall(safe, "getThreshold"), optionalCall(safe, "nonce")]);
  const engine = new ethers.Contract(record.contracts.quoteEngine, [
    "function adapterCount() view returns (uint256)",
    "function adapters(uint256) view returns (address adapter,bool active,bool feeless,bool pathQuote)",
    "function adapterMetadata(uint256) view returns (uint8 protocol,bytes32 sourceId,bytes32 liquidityDomain,address router,address factory,address quoter,address wrappedNative)",
  ], provider);
  stage = "active adapter count";
  const count = Number(await engine.adapterCount(at));
  const sources = [];
  for (let index = 0; index < count; index++) {
    stage = `adapter ${index} public dependencies`;
    const [info, meta] = await Promise.all([engine.adapters(index, at), engine.adapterMetadata(index, at)]);
    if (!info.active) continue;
    const adapter = new ethers.Contract(info.adapter, [
      "function router() view returns(address)", "function factory() view returns(address)",
      "function quoter() view returns(address)", "function poolManager() view returns(address)",
      "function executor() view returns(address)",
    ], provider);
    const getterNames = ["router", "factory", "quoter", "poolManager", "executor"];
    const actual = Object.fromEntries(await Promise.all(getterNames.map(async name => [name, await optionalCall(adapter, name)])));
    const dependencies = {};
    for (const name of getterNames) if (actual[name]) dependencies[name] = await codeInfo(actual[name]);
    let routerFactoryProof = null;
    if (actual.router && actual.factory) {
      const router = new ethers.Contract(actual.router, [
        "function factory() view returns(address)", "function factoryV3() view returns(address)",
      ], provider);
      const [factory, factoryV3] = await Promise.all([optionalCall(router, "factory"), optionalCall(router, "factoryV3")]);
      routerFactoryProof = { factory, factoryV3, matches: [factory, factoryV3].some(value => value?.toLowerCase() === actual.factory.toLowerCase()) };
    }
    sources.push({ index, adapter: await codeInfo(info.adapter), protocol: Number(meta.protocol), sourceId: meta.sourceId,
      registryRouter: meta.router, registryFactory: meta.factory, registryQuoter: meta.quoter, dependencies, routerFactoryProof });
  }
  stage = "final public balances";
  const result = {
    network: hre.network.name, chainId: Number(network.chainId), blockNumber: block.number,
    blockHash: block.hash, timestamp: block.timestamp, gasPriceWei: (await provider.getFeeData()).gasPrice,
    initialProtocolFeeBps: 25,
    safe: { ...safeValues[0], version: safeValues[1], owners: safeValues[2], threshold: safeValues[3], nonce: safeValues[4] },
    deployer: signer ? { address: signer.address, nativeBalanceWei: await provider.getBalance(signer.address, block.number) } : null,
    quoteEngine: await codeInfo(record.contracts.quoteEngine), activeSources: sources,
  };
  console.log(JSON.stringify(result, (_, value) => typeof value === "bigint" ? value.toString() : value, 2));
  if (!safeValues[0].codeBytes || !safeValues[2]?.length || !safeValues[3]) throw new Error("Safe readiness checks failed");
  if (!signer) throw new Error("No configured deployer signer");
  if (sources.some(source => !source.adapter.codeBytes || Object.values(source.dependencies).some(dep => !dep.codeBytes))) throw new Error("Active dependency has no code");
  if (sources.some(source => source.routerFactoryProof && !source.routerFactoryProof.matches)) throw new Error("Router factory provenance not verified");
}

main().catch((error) => {
  // Never log raw provider/config errors: authenticated RPC URLs can contain secrets.
  const code = /^[A-Z0-9_]+$/.test(String(error.code)) ? error.code : "UNAVAILABLE";
  console.error(`Readiness inspection failed at ${stage}; error code ${code}. No secret/provider configuration is logged.`);
  process.exitCode = 1;
});
