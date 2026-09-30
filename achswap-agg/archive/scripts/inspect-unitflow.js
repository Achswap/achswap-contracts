// Read-only UnitFlow V3 predeployment inspection on Arc mainnet.
const fs = require("fs");
const path = require("path");
const assert = require("node:assert/strict");
const { ethers: e } = require("hardhat");

const ADDRESSES = {
  factory: "0xc9719bF56c4C22BaA1549885B03F38a04897ff10",
  multicall: "0xD4BB7b3b1e4563480cEd52Bf5Ff0b8d0B5012FE9",
  tickLens: "0x1c2eC90a61b238Dc5e0D79F1D737d735E795Df66",
  nftDescriptor: "0xd84Ce312Dc2C1C7bf447ED6ABc38558D7B90BD6b",
  positionDescriptor: "0xbD9B978993c4F48bdc49708e0bf1bAe12999aF06",
  positionManager: "0x771AB382ca3770416D2C71E076fc6C3760Bb0ccf",
  router: "0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6",
  quoter: "0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08",
  migrator: "0xdd3b7F43b1281A3CFea726C0F7F0051467b51A33",
  nativeUsdc: "0x3600000000000000000000000000000000000000",
};
const FILE = path.join(__dirname, "../reports/unitflow-v3-predeployment.json");
const TARGET_TOKENS = {
  USDC: ADDRESSES.nativeUsdc,
  EURC: "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1",
  KTEST: "0x7555A09d2a6798fd863C014d54226E15b45B5085",
  "401K": "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa",
  pUSDC: "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E",
};
const POOL_EVENT = new e.Interface([
  "event PoolCreated(address indexed token0,address indexed token1,uint24 indexed fee,int24 tickSpacing,address pool)",
]);

const serialize = (value) => JSON.parse(JSON.stringify(value, (_, item) =>
  typeof item === "bigint" ? item.toString() : item));

function selector(signature) {
  return e.id(signature).slice(0, 10);
}

async function firstCodeBlock(address, latest) {
  let low = 0;
  let high = latest;
  if (await e.provider.getCode(address, high) === "0x") return null;
  while (low < high) {
    const middle = Math.floor((low + high) / 2);
    if (await e.provider.getCode(address, middle) === "0x") low = middle + 1;
    else high = middle;
  }
  return low;
}

async function safeCall(contract, method, ...args) {
  try {
    const result = await contract[method](...args);
    return Array.isArray(result) || result instanceof e.Result
      ? Array.from(result).map((item) => item.toString())
      : result.toString();
  } catch {
    return null;
  }
}

async function tokenMetadata(address) {
  const token = new e.Contract(address, [
    "function symbol() view returns(string)",
    "function decimals() view returns(uint8)",
  ], e.provider);
  return {
    symbol: await safeCall(token, "symbol"),
    decimals: Number(await safeCall(token, "decimals") ?? -1),
  };
}

async function getPoolLogs(fromBlock, latest) {
  const logs = [];
  // The public Arc archive endpoint accepts at most 10,000 blocks per log query.
  const step = 10_000;
  for (let start = fromBlock; start <= latest; start += step) {
    const end = Math.min(start + step - 1, latest);
    logs.push(...await e.provider.getLogs({
      address: ADDRESSES.factory,
      topics: [POOL_EVENT.getEvent("PoolCreated").topicHash],
      fromBlock: start,
      toBlock: end,
    }));
  }
  return logs;
}

async function poolState(poolAddress) {
  const pool = new e.Contract(poolAddress, [
    "function liquidity() view returns(uint128)",
    "function slot0() view returns(uint160 sqrtPriceX96,int24 tick,uint16,uint16,uint16,uint8,bool)",
  ], e.provider);
  const slot0 = await safeCall(pool, "slot0");
  return {
    liquidity: await safeCall(pool, "liquidity"),
    sqrtPriceX96: slot0?.[0] || null,
    tick: slot0 ? Number(slot0[1]) : null,
    initialized: slot0 ? slot0[6] === "true" : false,
  };
}

async function main() {
  const network = await e.provider.getNetwork();
  assert.equal(network.chainId, 5042n, "Arc mainnet required");
  const latest = await e.provider.getBlockNumber();
  const contracts = {};
  for (const [name, address] of Object.entries(ADDRESSES)) {
    const code = await e.provider.getCode(address);
    contracts[name] = {
      address: e.getAddress(address),
      hasCode: code !== "0x",
      runtimeCodeBytes: (code.length - 2) / 2,
      runtimeCodeHash: code === "0x" ? null : e.keccak256(code),
    };
    assert.ok(contracts[name].hasCode, `${name} has no code`);
  }

  const factoryBlock = await firstCodeBlock(ADDRESSES.factory, latest);
  const factory = new e.Contract(ADDRESSES.factory, [
    "function owner() view returns(address)",
    "function feeAmountTickSpacing(uint24) view returns(int24)",
    "function getPool(address,address,uint24) view returns(address)",
  ], e.provider);
  const supportedFees = [];
  for (const fee of [100, 500, 3000, 10000, 100000]) {
    const tickSpacing = await safeCall(factory, "feeAmountTickSpacing", fee);
    if (tickSpacing && tickSpacing !== "0") supportedFees.push({ fee, tickSpacing: Number(tickSpacing) });
  }

  const router = new e.Contract(ADDRESSES.router, ["function factory() view returns(address)"], e.provider);
  const quoterGetters = new e.Contract(ADDRESSES.quoter, [
    "function factory() view returns(address)",
    "function WETH9() view returns(address)",
  ], e.provider);
  const manager = new e.Contract(ADDRESSES.positionManager, [
    "function factory() view returns(address)",
    "function tokenDescriptor() view returns(address)",
    "function totalSupply() view returns(uint256)",
  ], e.provider);

  const routerCode = (await e.provider.getCode(ADDRESSES.router)).toLowerCase();
  const quoterCode = (await e.provider.getCode(ADDRESSES.quoter)).toLowerCase();
  const selectorEvidence = {
    router: {
      legacySingle: selector("exactInputSingle((address,address,uint24,address,uint256,uint256,uint256,uint160))"),
      legacyMulti: selector("exactInput((bytes,address,uint256,uint256,uint256))"),
      router02Single: selector("exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))"),
      router02Multi: selector("exactInput((bytes,address,uint256,uint256))"),
    },
    quoter: {
      legacySingle: selector("quoteExactInputSingle(address,address,uint24,uint256,uint160)"),
      exactInput: selector("quoteExactInput(bytes,uint256)"),
      v2Single: selector("quoteExactInputSingle((address,address,uint256,uint24,uint160))"),
    },
  };
  for (const [kind, values] of Object.entries(selectorEvidence)) {
    const code = kind === "router" ? routerCode : quoterCode;
    for (const [label, value] of Object.entries(values)) {
      values[label] = { selector: value, foundInRuntime: code.includes(value.slice(2).toLowerCase()) };
    }
  }

  const rawLogs = process.env.SKIP_POOL_LOGS === "1"
    ? []
    : await getPoolLogs(factoryBlock, latest);
  const pools = [];
  const metadata = new Map();
  for (const log of rawLogs) {
    const parsed = POOL_EVENT.parseLog(log);
    const [token0, token1, fee, tickSpacing, poolAddress] = parsed.args;
    for (const token of [token0, token1]) {
      if (!metadata.has(token)) metadata.set(token, await tokenMetadata(token));
    }
    pools.push({
      address: poolAddress,
      token0,
      token0Metadata: metadata.get(token0),
      token1,
      token1Metadata: metadata.get(token1),
      fee: Number(fee),
      tickSpacing: Number(tickSpacing),
      ...await poolState(poolAddress),
      createdAtBlock: log.blockNumber,
      creationTransactionHash: log.transactionHash,
    });
  }

  const targetedPools = [];
  const entries = Object.entries(TARGET_TOKENS);
  for (let i = 0; i < entries.length; i++) {
    for (let j = i + 1; j < entries.length; j++) {
      for (const { fee } of supportedFees) {
        const poolAddress = await factory.getPool(entries[i][1], entries[j][1], fee);
        if (poolAddress === e.ZeroAddress) continue;
        targetedPools.push({
          tokenA: entries[i][0],
          tokenAAddress: entries[i][1],
          tokenB: entries[j][0],
          tokenBAddress: entries[j][1],
          fee,
          address: poolAddress,
          ...await poolState(poolAddress),
        });
      }
    }
  }

  const [signer] = await e.getSigners();
  const walletBalances = {};
  for (const [symbol, address] of entries) {
    const token = new e.Contract(address, ["function balanceOf(address) view returns(uint256)"], e.provider);
    walletBalances[symbol] = await safeCall(token, "balanceOf", signer.address);
  }

  const report = {
    chainId: Number(network.chainId),
    inspectedAtBlock: latest,
    factoryDeploymentBlock: factoryBlock,
    contracts,
    wiring: {
      factoryOwner: await safeCall(factory, "owner"),
      routerFactory: await safeCall(router, "factory"),
      quoterFactory: await safeCall(quoterGetters, "factory"),
      quoterWETH9: await safeCall(quoterGetters, "WETH9"),
      positionManagerFactory: await safeCall(manager, "factory"),
      positionManagerTokenDescriptor: await safeCall(manager, "tokenDescriptor"),
      positionCount: await safeCall(manager, "totalSupply"),
    },
    selectorEvidence,
    supportedFees,
    targetedPoolChecks: entries.length * (entries.length - 1) / 2 * supportedFees.length,
    targetedPools,
    wallet: signer.address,
    walletBalances,
    poolLogScanComplete: process.env.SKIP_POOL_LOGS !== "1",
    factoryEventPoolCount: pools.length,
    pools,
    generatedAt: new Date().toISOString(),
  };
  assert.equal(report.wiring.routerFactory?.toLowerCase(), ADDRESSES.factory.toLowerCase());
  assert.equal(report.wiring.quoterFactory?.toLowerCase(), ADDRESSES.factory.toLowerCase());
  assert.equal(report.wiring.positionManagerFactory?.toLowerCase(), ADDRESSES.factory.toLowerCase());
  fs.mkdirSync(path.dirname(FILE), { recursive: true });
  fs.writeFileSync(FILE, JSON.stringify(serialize(report), null, 2) + "\n");
  console.log(JSON.stringify(serialize(report), null, 2));
}

main().catch((error) => {
  console.error(error.shortMessage || error.reason || error.message);
  process.exitCode = 1;
});
