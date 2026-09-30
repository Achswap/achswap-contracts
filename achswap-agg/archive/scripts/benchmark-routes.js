const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

function readDeployment() {
  const file = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "deployments", `${hre.network.name}-aggregator-v3.json`);
  if (!fs.existsSync(file)) throw new Error(`Deployment file not found: ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function requiredToken(name) {
  const value = process.env[name];
  if (value === "native" || value === hre.ethers.ZeroAddress) return hre.ethers.ZeroAddress;
  if (!hre.ethers.isAddress(value || "")) throw new Error(`${name} must be an address or native`);
  return hre.ethers.getAddress(value);
}

function amounts() {
  const values = String(process.env.AMOUNTS_IN || process.env.AMOUNT_IN || "").split(",")
    .map((value) => value.trim()).filter(Boolean).map(BigInt);
  if (values.length === 0) throw new Error("Set AMOUNT_IN or comma-separated AMOUNTS_IN in raw token units");
  return values;
}

function sameAddress(a, b) {
  return String(a).toLowerCase() === String(b).toLowerCase();
}

async function main() {
  const deployment = readDeployment();
  const network = await hre.ethers.provider.getNetwork();
  if (deployment.schemaVersion !== 3 || deployment.contractsRelease !== "2026-07-production-aggregator-v3") {
    throw new Error("Deployment file is not aggregator v3");
  }
  if (BigInt(deployment.chainId) !== network.chainId) throw new Error("Deployment chainId mismatch");

  const tokenIn = requiredToken("TOKEN_IN");
  const tokenOut = requiredToken("TOKEN_OUT");
  if (sameAddress(tokenIn, tokenOut)) throw new Error("TOKEN_IN and TOKEN_OUT must differ");
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", deployment.contracts.quoteEngine);
  const feeBps = await quoteEngine.protocolFeeBps();
  const count = Number(await quoteEngine.adapterCount());
  const registry = [];
  for (let index = 0; index < count; index++) {
    const [info, metadata] = await Promise.all([
      quoteEngine.adapters(index),
      quoteEngine.adapterMetadata(index),
    ]);
    if (!info.active) continue;
    registry.push({
      index,
      adapter: info.adapter,
      protocol: Number(metadata.protocol),
      sourceId: metadata.sourceId,
      liquidityDomain: metadata.liquidityDomain,
    });
  }

  const output = [];
  for (const amountIn of amounts()) {
    const singles = [];
    for (const source of registry) {
      const adapter = await hre.ethers.getContractAt("IAdapter", source.adapter);
      try {
        const [grossOut, routeData] = await adapter.quote.staticCall(tokenIn, tokenOut, amountIn);
        if (grossOut > 0n && routeData !== "0x") {
          singles.push({
            ...source,
            grossOut,
            netOut: grossOut - grossOut * feeBps / 10000n,
          });
        }
      } catch {}
    }
    singles.sort((a, b) => a.grossOut > b.grossOut ? -1 : a.grossOut < b.grossOut ? 1 : 0);

    const independent = [];
    const domains = new Set();
    for (const candidate of singles) {
      if (domains.has(candidate.liquidityDomain)) continue;
      domains.add(candidate.liquidityDomain);
      independent.push(candidate);
      if (independent.length === 8) break;
    }
    const mask = independent.reduce((value, candidate) => value | (1n << BigInt(candidate.index)), 0n);
    let optimized = null;
    if (mask !== 0n) {
      const maxSplits = Math.min(3, independent.length);
      const [grossOut, netOut, routeData] = await quoteEngine.quoteNetWithOptions.staticCall(
        tokenIn, tokenOut, amountIn, mask, maxSplits,
      );
      optimized = {
        mask: mask.toString(),
        candidateIndexes: independent.map((candidate) => candidate.index),
        grossOut: grossOut.toString(),
        netOut: netOut.toString(),
        routeBytes: (routeData.length - 2) / 2,
        upliftBpsOverBestSingle: singles.length && singles[0].grossOut > 0n
          ? Number((grossOut - singles[0].grossOut) * 10000n / singles[0].grossOut)
          : 0,
      };
    }

    output.push({
      amountIn: amountIn.toString(),
      optimized,
      singles: singles.map((source) => ({
        ...source,
        grossOut: source.grossOut.toString(),
        netOut: source.netOut.toString(),
      })),
    });
  }

  console.log(JSON.stringify({
    network: hre.network.name,
    chainId: network.chainId.toString(),
    tokenIn,
    tokenOut,
    feeBps: Number(feeBps),
    activeAdapters: registry.length,
    results: output,
  }, null, 2));
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
