// Dedicated Hardhat config to compile + test the RWA subsystem that lives in
// ../Rwa+ADPOTOR, reusing this project's node_modules.
//
// One-time setup (creates the `rwa-contracts` junction Hardhat compiles from;
// it is gitignored, so recreate it after a fresh checkout):
//   Windows:  cmd /c mklink /J rwa-contracts-current ..\Rwa+ADPOTOR
//   macOS/Linux:  ln -s "../Rwa+ADPOTOR" rwa-contracts-current
//
// Then run:
//   npx hardhat --config hardhat.rwa.config.js test
const path = require("path");
const dotenv = require("dotenv");
require("@nomicfoundation/hardhat-ethers");

dotenv.config({ path: path.resolve(__dirname, "../v4/.env") });
dotenv.config({ path: path.resolve(__dirname, ".env"), override: true });

const PRIVATE_KEY = process.env.PRIVATE_KEY || "";

module.exports = {
  solidity: {
    version: "0.8.24",
    settings: {
      optimizer: { enabled: true, runs: 200 },
      evmVersion: "cancun",
      viaIR: true,
    },
  },
  paths: {
    sources: path.resolve(__dirname, "rwa-contracts-current"),
    tests: path.resolve(__dirname, "test-rwa"),
    cache: path.resolve(__dirname, "cache-rwa"),
    artifacts: path.resolve(__dirname, "artifacts-rwa"),
  },
  networks: {
    arcTestnet: {
      url: process.env.ARC_TESTNET_RPC || "https://rpc.testnet.arc.network",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 5042002,
    },
  },
};
