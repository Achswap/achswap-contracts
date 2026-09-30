const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;

function requiredAddress(name) {
  const value = process.env[name] || "";
  if (!hre.ethers.isAddress(value) || value === ZERO) throw new Error(`${name} must be a non-zero address`);
  return hre.ethers.getAddress(value);
}

function optionalAddress(name) {
  const value = process.env[name];
  if (!value) return null;
  if (!hre.ethers.isAddress(value) || value === ZERO) throw new Error(`${name} must be a non-zero address`);
  return hre.ethers.getAddress(value);
}

function selector(signature) {
  return hre.ethers.id(signature).slice(0, 10);
}

async function probeGetter(address, signature) {
  const iface = new hre.ethers.Interface([`function ${signature}`]);
  const fragment = iface.fragments[0];
  try {
    const raw = await hre.ethers.provider.call({ to: address, data: iface.encodeFunctionData(fragment) });
    return iface.decodeFunctionResult(fragment, raw).map((value) => value.toString());
  } catch {
    return null;
  }
}

async function describeAddress(address) {
  const code = await hre.ethers.provider.getCode(address);
  return {
    address,
    hasCode: code !== "0x",
    runtimeCodeBytes: (code.length - 2) / 2,
    runtimeCodeHash: code === "0x" ? null : hre.ethers.keccak256(code),
  };
}

async function main() {
  const router = requiredAddress("ROUTER");
  const kind = String(process.env.SOURCE_KIND || "").trim().toLowerCase();
  if (!['v2', 'v3', 'v4'].includes(kind)) throw new Error("SOURCE_KIND must be v2, v3, or v4");
  const model = String(process.env.ROUTER_MODEL || "").trim().toLowerCase();
  const factory = optionalAddress("FACTORY");
  const quoter = optionalAddress("QUOTER");
  const nativeAsset = optionalAddress("NATIVE_ASSET");
  const routerInfo = await describeAddress(router);
  if (!routerInfo.hasCode) throw new Error(`ROUTER has no code at ${router}`);
  const code = (await hre.ethers.provider.getCode(router)).toLowerCase();

  const signatures = kind === "v2" ? {
    standard: "swapExactTokensForTokens(uint256,uint256,address[],address,uint256)",
    feeOnTransfer: "swapExactTokensForTokensSupportingFeeOnTransferTokens(uint256,uint256,address[],address,uint256)",
    quote: "getAmountsOut(uint256,address[])",
  } : kind === "v3" ? {
    legacySingle: "exactInputSingle((address,address,uint24,address,uint256,uint256,uint256,uint160))",
    legacyMulti: "exactInput((bytes,address,uint256,uint256,uint256))",
    router02Single: "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
    router02Multi: "exactInput((bytes,address,uint256,uint256))",
  } : {
    exactInputSingle: "exactInputSingle(((address,address,uint24,int24,address),bool,uint128,uint128,uint160,address,uint256,bytes))",
  };

  const selectorEvidence = {};
  for (const [label, signature] of Object.entries(signatures)) {
    const value = selector(signature);
    selectorEvidence[label] = { signature, selector: value, foundInRuntime: code.includes(value.slice(2).toLowerCase()) };
  }

  const getters = {};
  for (const signature of [
    "factory() view returns (address)",
    "factoryV3() view returns (address)",
    "WETH() view returns (address)",
    "WETH9() view returns (address)",
    "poolManager() view returns (address)",
  ]) getters[signature.split("(")[0]] = await probeGetter(router, signature);

  const result = {
    network: hre.network.name,
    chainId: (await hre.ethers.provider.getNetwork()).chainId.toString(),
    kind,
    configuredModel: model || null,
    router: routerInfo,
    selectorEvidence,
    getters,
    factory: factory ? await describeAddress(factory) : null,
    quoter: quoter ? await describeAddress(quoter) : null,
    nativeAsset: null,
  };

  if (nativeAsset) {
    const token = new hre.ethers.Contract(nativeAsset, [
      "function symbol() view returns (string)",
      "function decimals() view returns (uint8)",
    ], hre.ethers.provider);
    result.nativeAsset = {
      ...(await describeAddress(nativeAsset)),
      symbol: await token.symbol().catch(() => null),
      decimals: Number(await token.decimals().catch(() => -1)),
    };
  }

  const tokenIn = optionalAddress("TOKEN_IN");
  const tokenOut = optionalAddress("TOKEN_OUT");
  const amountIn = process.env.AMOUNT_IN ? BigInt(process.env.AMOUNT_IN) : null;
  if (kind === "v2" && tokenIn && tokenOut && amountIn) {
    const v2 = new hre.ethers.Contract(router, [
      "function getAmountsOut(uint256,address[]) view returns (uint256[])",
    ], hre.ethers.provider);
    result.liveQuote = await v2.getAmountsOut(amountIn, [tokenIn, tokenOut])
      .then((amounts) => amounts.map((amount) => amount.toString()))
      .catch((error) => ({ error: error.shortMessage || error.message }));
  }

  console.log(JSON.stringify(result, null, 2));
  console.log("Selector presence is supporting evidence only; proxies and optimized dispatchers require a live model-specific smoke swap.");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
