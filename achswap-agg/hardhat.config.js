const path = require("path");
const dotenv = require("dotenv");
require("@nomicfoundation/hardhat-ethers");

// Reuse the V4 repo .env by default so the same PRIVATE_KEY works here too.
dotenv.config({ path: path.resolve(__dirname, "../v4/.env") });
// Allow a local achswap-agg/.env to override only when explicitly created.
dotenv.config({ path: path.resolve(__dirname, ".env"), override: true });

const PRIVATE_KEY = process.env.PRIVATE_KEY || "";

module.exports = {
  solidity: {
    version: "0.8.24",
    settings: {
      optimizer: {
        enabled: true,
        runs: 200,
      },
      evmVersion: "cancun",
      viaIR: true,
    },
  },
  paths: {
    sources: "./src",
    tests: "./test",
    cache: "./cache",
    artifacts: "./artifacts",
  },
  networks: {
    arcTestnet: {
      url: process.env.ARC_TESTNET_RPC || "https://rpc.testnet.arc.network",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 5042002,
    },
  },
};
