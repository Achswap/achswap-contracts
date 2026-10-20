require("@nomicfoundation/hardhat-ethers");

// Compiler settings are exactly those of the deployed bytecode on Arc Mainnet (chain 5042),
// so `npx hardhat compile` reproduces what is verified on arc.etherscan.io.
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
    sources: "./src",
    tests: "./test",
    cache: "./cache",
    artifacts: "./artifacts",
  },
};
