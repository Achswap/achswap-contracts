// Factories, fees, key modes and callback selectors for the direct-pool adapters. Every entry
// was fingerprinted against live Arc pools (the adapter reproduced the pool's own exact quote
// inside an eth_call). Shared by deploy-direct-adapters.js and export-preview-adapters.js.
const UNI_CALLBACK = "0xfa461e33"; // uniswapV3SwapCallback(int256,int256,bytes)

const V2_FACTORIES = [
  ["Uniswap V2", "0x89e5DB8B5aA49aA85AC63f691524311AEB649eba", 997, 1000],
  ["AchSwap V2", "0xb0C2B0acb9c13079dDd871eDaF43Aabf6e88C530", 997, 1000],
  ["V2 fork 0x942b", "0x942bd5bfdc5317c5507e326f8eb4bb6058ab5c10", 997, 1000],
  ["V2 fork 0x96e4 (Uniswap V2 bytecode)", "0x96e4955fde3f1adddc2c8202b23a319bb9cf5034", 997, 1000],
  ["V2 fork 0x3648", "0x3648cc1323b4729e472cffdc570c6096565b0923", 997, 1000],
];
// [label, factory, keyMode (1 fee, 2 tick spacing), callback selector]
const CL_FACTORIES = [
  ["Uniswap V3", "0xf0db7b58379503491d857dB50AC9ece64c653918", 1, UNI_CALLBACK],
  ["AchSwap V3", "0xaE54BF4C8078BaAAf7e17f8e01659Ea470a989FC", 1, "0x0e380b8a"],
  ["Synthra V3", "0x6307fc239C7964942c1BfFE51930E55606619c74", 1, "0x13abb0ca"],
  ["UnitFlow V3", "0x5bfBCeb73d39F722B1cB83fD2F11736b28c1Be6d", 1, "0x82800e84"],
  ["Synthra V3 (second factory)", "0x84169f9adf4f5f0e483bfc350498a85b1d7ec638", 1, "0x13abb0ca"],
  ["V3 fork 0x3890", "0x389016a3c28150881fd91a0063109f7107c3f193", 1, UNI_CALLBACK],
  ["V3 fork 0x7282", "0x7282249282902e1f99c2cb0a04230091bd30fe3a", 1, UNI_CALLBACK],
  ["V3 fork 0xb09f", "0xb09f790a1907a1db006e88f14c4f0168fbee9598", 1, UNI_CALLBACK],
  ["Slipstream 0xb89d", "0xb89df768af2cfe637ceb352c587fe8edaf491d03", 2, UNI_CALLBACK],
  ["Slipstream 0xc481", "0xc481038c013fe96f38ce7a2dc417b2b1b78b16a4", 2, UNI_CALLBACK],
  ["Slipstream 0xaa58", "0xaa5865dc3a60b25d305226d66fd573021f0d8ffb", 2, UNI_CALLBACK],
  ["Slipstream 0x0462", "0x04625b046c69577efc40e6c0bb83cdbafab5a55f", 2, UNI_CALLBACK],
];

module.exports = { UNI_CALLBACK, V2_FACTORIES, CL_FACTORIES };
