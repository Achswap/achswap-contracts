const path = require("path");
const dotenv = require("dotenv");
require("@nomicfoundation/hardhat-ethers");

// Same key/RPC as the rest of the monorepo.
dotenv.config({ path: path.resolve(__dirname, "../v4/.env") });
dotenv.config({ path: path.resolve(__dirname, ".env"), override: true });

const PRIVATE_KEY = process.env.PRIVATE_KEY || "";

// contracts/ holds directory junctions to the untouched fork trees:
//   v2-core      -> ../v2/contracts                (solc 0.5.16)
//   v2-periphery -> ../v2/periphery/contracts      (solc 0.6.6)
//   v3-core      -> ../v3/contracts                (solc 0.7.6)
//   v3-periphery -> ../v3/periphery/contracts      (solc 0.7.6)
// Each compiler below reproduces that project's own upstream settings, because
// the V2 pair and V3 pool creation-bytecode hashes are consumed as constants by
// the periphery libraries and change if the settings change.

const V2_SETTINGS = {
  evmVersion: "istanbul",
  optimizer: { enabled: true, runs: 999999 },
};

const V3_CORE_SETTINGS = {
  evmVersion: "istanbul",
  optimizer: { enabled: true, runs: 800 },
  metadata: { bytecodeHash: "none" },
};

const V3_PERIPHERY_DEFAULT = {
  evmVersion: "istanbul",
  optimizer: { enabled: true, runs: 1000000 },
  metadata: { bytecodeHash: "none" },
};

const V3_PERIPHERY_LOW = {
  evmVersion: "istanbul",
  optimizer: { enabled: true, runs: 2000 },
  metadata: { bytecodeHash: "none" },
};

const V3_PERIPHERY_LOWEST = {
  evmVersion: "istanbul",
  optimizer: { enabled: true, runs: 1000 },
  metadata: { bytecodeHash: "none" },
};

module.exports = {
  solidity: {
    // Version is selected per file from its pragma.
    compilers: [
      { version: "0.5.16", settings: V2_SETTINGS },
      { version: "0.6.6", settings: V2_SETTINGS },
      { version: "0.7.6", settings: V3_PERIPHERY_DEFAULT },
    ],
    overrides: {
      // V3 core keeps runs=800; the pool creation code hash depends on it.
      "contracts/v3-core/AchSwapV3Factory.sol": { version: "0.7.6", settings: V3_CORE_SETTINGS },
      "contracts/v3-core/AchSwapV3Pool.sol": { version: "0.7.6", settings: V3_CORE_SETTINGS },
      "contracts/v3-core/AchSwapV3PoolDeployer.sol": { version: "0.7.6", settings: V3_CORE_SETTINGS },
      // Size-constrained periphery contracts, per upstream v3-periphery config.
      "contracts/v3-periphery/NonfungiblePositionManager.sol": { version: "0.7.6", settings: V3_PERIPHERY_LOW },
      "contracts/v3-periphery/NonfungibleTokenPositionDescriptor.sol": { version: "0.7.6", settings: V3_PERIPHERY_LOWEST },
      "contracts/v3-periphery/libraries/NFTDescriptor.sol": { version: "0.7.6", settings: V3_PERIPHERY_LOWEST },
    },
  },
  networks: {
    arcMainnet: {
      url: process.env.ARC_RPC_URL || "",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 5042,
      gasPrice: Math.round(Number(process.env.ARC_GAS_PRICE_GWEI || "20") * 1e9),
    },
  },
};
