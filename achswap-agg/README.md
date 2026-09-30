# achswap-agg

AchSwap's swap contracts on Arc: the aggregator (AchRouteExecutor and its adapters), the gasless
executor and the native-USDC liquidity helper. Hardhat, solc 0.8.24 (optimizer 200, cancun, via-IR).

## Layout

| Path | Contents |
| --- | --- |
| `src/AchRouteExecutor.sol` | The aggregator: executes split and multi-hop exact-input plans, one fee to the Safe |
| `src/execution/` | Its adapters: native USDC alias, V2 pairs, V3/Slipstream pools, V4 pools, Lunya pools |
| `src/AchSponsoredExecutorV3.sol` | Gasless swaps with one Permit2 witness signature |
| `src/periphery/AchArcNativeUsdcAdapter.sol` | Liquidity and DEX swaps paid from the native USDC balance |
| `src/lens/AchPoolLens.sol` | Read-only pool reader for off-chain tooling (never deployed; used through eth_call) |
| `src/mocks/`, `src/execution/test/` | Test doubles and live-pool test harnesses |
| `scripts/` | Deploy, verify, check and administer the live contracts |
| `deployments/` | Deployment records (see its README) |
| `docs/` | `aggregator.md`, `sponsored-executor-v3.md` |
| `reports/security-review/` | Security reviews |
| `archive/` | Retired contracts with their tests, scripts and docs (not compiled) |

## Commands

```bash
npm install
npx hardhat test
```

```bash
npx hardhat run scripts/check-aggregator-bytecode.js --network arcMainnet
```

The first runs the live test suite. The second checks, read-only, that the deployed aggregator's
bytecode and configuration match this checkout. Deployment, verification and administration are in
`docs/aggregator.md#operations`; every script that sends transactions is a dry run unless `LIVE=YES`.

Addresses: `../MAINNET_CONTRACTS.md`.
