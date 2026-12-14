// Dedicated offline/fork/deployment configuration: never reads .env or paid RPC URLs.
require("@nomicfoundation/hardhat-ethers");
module.exports = {
  solidity: { version: "0.8.24", settings: { optimizer: { enabled: true, runs: 200 }, evmVersion: "cancun", viaIR: true } },
  paths: { sources: "./src", tests: "./test", cache: "./cache", artifacts: "./artifacts" },
  networks: {
    hardhat: {
      hardfork: "cancun", enableTransientStorage: true,
      ...(process.env.FORK_INFINITY === "1" ? {
        chainId: 5042, chains: { 5042: { hardforkHistory: { cancun: 0 } } },
        forking: { url: "https://rpc.mainnet.arc.io", blockNumber: Number(process.env.INFINITY_FORK_BLOCK || "30042646") },
      } : {}),
    },
    arcMainnet: { url: "https://rpc.mainnet.arc.io", chainId: 5042, accounts: [], gasPrice: 20_000_000_000 },
  },
};
