const { ethers } = require("hardhat");

const DEFAULT_POOL_MANAGER = "0x016E91490d58dbea85ff91f4b941A9f39057bebb";
const DEFAULT_ROUTER = "0x5813890f6aFc1f2dAc3C753442E3F2D49e9cE4d2";

const SQRT_PRICE_1_1 = 2n ** 96n;
const MIN_SQRT_PRICE_PLUS_ONE = 4295128740n;
const MAX_SQRT_PRICE_MINUS_ONE = 1461446703485210103287273052203988822378723970341n;
const MAX_UINT256 = ethers.MaxUint256;

function getCoreAddresses() {
  return {
    poolManager: process.env.POOL_MANAGER || DEFAULT_POOL_MANAGER,
    router: process.env.ROUTER || DEFAULT_ROUTER,
  };
}

function sortTokens(tokenA, tokenB) {
  const a = ethers.getAddress(tokenA);
  const b = ethers.getAddress(tokenB);
  if (BigInt(a) < BigInt(b)) return [a, b];
  return [b, a];
}

function getPoolKey(tokenA, tokenB, hook) {
  const [currency0, currency1] = sortTokens(tokenA, tokenB);
  return {
    currency0,
    currency1,
    fee: Number(process.env.POOL_FEE || 3000),
    tickSpacing: Number(process.env.TICK_SPACING || 60),
    hooks: ethers.getAddress(hook),
  };
}

function getFullRangeTicks() {
  return {
    tickLower: Number(process.env.TICK_LOWER || -887220),
    tickUpper: Number(process.env.TICK_UPPER || 887220),
  };
}

module.exports = {
  DEFAULT_POOL_MANAGER,
  DEFAULT_ROUTER,
  MAX_UINT256,
  MAX_SQRT_PRICE_MINUS_ONE,
  MIN_SQRT_PRICE_PLUS_ONE,
  SQRT_PRICE_1_1,
  getCoreAddresses,
  getFullRangeTicks,
  getPoolKey,
  sortTokens,
};
