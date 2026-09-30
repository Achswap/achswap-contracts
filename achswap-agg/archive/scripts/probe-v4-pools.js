const hre = require("hardhat");

/**
 * The Arc RPC caps eth_getLogs at a 10-block range, so V4 pools cannot be
 * discovered by scanning Initialize events. Instead this derives pool ids
 * directly and asks the PoolManager whether each one is initialized.
 *
 * A pool with sqrtPriceX96 == 0 has never been initialized, so there is nothing
 * for AchV4Adapter to route through.
 */
const POOL_MANAGER = "0x8366a39CC670B4001A1121B8F6A443A643e40951";
const NATIVE = hre.ethers.ZeroAddress;
const ARC_USDC = "0x3600000000000000000000000000000000000000";

const TOKENS = {
  "401K": "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa",
  pUSDC: "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E",
  pUSDC2: "0x6CB831472cF6A75485442AbA1cAeaBf3811849F1",
  KTEST: "0x7555A09d2a6798fd863C014d54226E15b45B5085",
  PRNT: "0x9103e15339Fd3CdAc860f0554748ece4B7fD238B",
  TTA: "0x41146292d48504EbF2a0F5812F1591d5097be347",
  TTH: "0x52d207903Ba1dc6A5e3f78b351C4D5B0D4465a77",
};

const FEE_TIERS = [[100, 1], [500, 10], [3000, 60], [10000, 200]];

/// PoolId is keccak256 of the abi-encoded PoolKey.
function poolId(currency0, currency1, fee, tickSpacing, hooks) {
  return hre.ethers.keccak256(
    hre.ethers.AbiCoder.defaultAbiCoder().encode(
      ["address", "address", "uint24", "int24", "address"],
      [currency0, currency1, fee, tickSpacing, hooks],
    ),
  );
}

function sorted(a, b) {
  return a.toLowerCase() < b.toLowerCase() ? [a, b] : [b, a];
}

async function main() {
  const manager = new hre.ethers.Contract(POOL_MANAGER, [
    "function getSlot0(bytes32) view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)",
    "function getLiquidity(bytes32) view returns (uint128)",
  ], hre.ethers.provider);

  // Both candidate representations of Arc USDC: the native currency and the
  // 0x3600 ERC20 view of the same balance.
  const bases = [["native", NATIVE], ["0x3600", ARC_USDC]];
  let initialized = 0;
  let probed = 0;

  for (const [baseLabel, base] of bases) {
    for (const [symbol, token] of Object.entries(TOKENS)) {
      for (const [fee, tickSpacing] of FEE_TIERS) {
        const [c0, c1] = sorted(base, token);
        const id = poolId(c0, c1, fee, tickSpacing, hre.ethers.ZeroAddress);
        probed++;
        try {
          const slot0 = await manager.getSlot0(id);
          if (slot0.sqrtPriceX96 !== 0n) {
            initialized++;
            const liquidity = await manager.getLiquidity(id);
            console.log(`INITIALIZED ${baseLabel}/${symbol} fee=${fee} ts=${tickSpacing}`);
            console.log(`   id=${id} sqrtPriceX96=${slot0.sqrtPriceX96} liquidity=${liquidity}`);
          }
        } catch {
          // getSlot0 reverting means the manager exposes a different accessor;
          // treat as unknown rather than as an initialized pool.
        }
      }
    }
  }

  console.log(`\nProbed ${probed} candidate V4 pool keys (no hooks), found ${initialized} initialized.`);
  if (initialized === 0) {
    console.log("No Uniswap V4 liquidity to route through yet. AchV4Adapter is deployed and");
    console.log("registered but holds no pool keys, so it correctly quotes zero. Register real");
    console.log("keys with scripts/sync-v4-pools.js once pools exist.");
  }
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
