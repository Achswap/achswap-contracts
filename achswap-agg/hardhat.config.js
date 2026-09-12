const path = require("path");
const dotenv = require("dotenv");
require("@nomicfoundation/hardhat-ethers");

// Reuse the V4 repo .env by default so the same PRIVATE_KEY works here too.
dotenv.config({ path: path.resolve(__dirname, "../v4/.env") });
// Allow a local achswap-agg/.env to override only when explicitly created.
dotenv.config({ path: path.resolve(__dirname, ".env"), override: true });
// One more layer for per-source configuration (adding a second V2/V3 router
// needs a different router/factory/quoter set than the primary .env holds).
// ENV_FILE is read from the real environment, so .env cannot redirect it.
if (process.env.ENV_FILE) {
  const extra = dotenv.config({ path: path.resolve(__dirname, process.env.ENV_FILE), override: true });
  if (extra.error) throw extra.error;
}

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
    /**
     * Arc Mainnet forked into a local chain.
     *
     * Enabled only when FORK_ARC=1, so the ordinary suite stays offline and fast. Arc
     * serves historical state (eth_getCode and eth_getStorageAt at an older block both
     * answer), which is what makes forking possible at all — and forking is the only
     * way to exercise the real adapters against the real pools, since a unit test has
     * no Uniswap deployment behind them.
     */
    hardhat: process.env.FORK_ARC === "1"
      ? {
          chainId: 5042,
          // Hardhat has no hardfork history for chain 5042, so it must be told which
          // rules to execute historical blocks under.
          hardfork: "cancun",
          enableTransientStorage: true,
          // Hardhat ships a hardfork history only for chains it knows. Without this it
          // refuses to execute any historical block on 5042.
          chains: { 5042: { hardforkHistory: { cancun: 0 } } },
          // The quote engine's search is a long chain of external calls; the default
          // cap cuts an eth_call off mid-search on a fork.
          blockGasLimit: 200_000_000,
          forking: {
            url: process.env.ARC_RPC_URL || "",
            blockNumber: process.env.FORK_BLOCK ? Number(process.env.FORK_BLOCK) : undefined,
          },
        }
      : {},
    arcTestnet: {
      url: process.env.ARC_TESTNET_RPC || "https://rpc.testnet.arc.network",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 5042002,
    },
    // Arc Mainnet. The base fee sits on a fixed 20 gwei floor and blocks are
    // near-empty, so a legacy tx priced at the floor pays no priority tip.
    // Override ARC_GAS_PRICE_GWEI if the floor ever moves.
    arcMainnet: {
      url: process.env.ARC_RPC_URL || "",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 5042,
      gasPrice: Math.round(Number(process.env.ARC_GAS_PRICE_GWEI || "20") * 1e9),
    },
  },
};
