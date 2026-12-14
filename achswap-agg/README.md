# achswap-agg

AchSwap's swap contracts on Arc: the aggregator (AchRouteExecutor and its adapters), the gasless
executor and the native-USDC liquidity helper. Hardhat, solc 0.8.24 (optimizer 200, cancun, via-IR).

## Layout

| Path | Contents |
| --- | --- |
| `src/v3/AchRouteExecutorV3.sol` | Active Arc Mainnet (`5042`) V3 aggregator (`v3` linear + `v4` DAG, Safe-owned, 6 consolidated adapters) |
| `src/v3/AchSponsoredExecutorV5.sol` | Active Arc Mainnet truly-gasless zero-approval-tx executor (`executeWithPermit` exact-amount EIP-2612 + Permit2, atomic 1-tx Safe-owned deployment) |
| `src/v3/adapters/` | Consolidated Arc V3 adapters (IDs `2, 3, 4, 5, 6, 8`) |
| `script/DeployArcV3.s.sol`, `script/DeployArcSponsoredV5.s.sol` | Foundry deployment scripts (`FOUNDRY_CONFIG=foundry.v3.toml`) |
| `test-v3/` | Foundry unit, fuzz, and Arc Mainnet fork test suites |
| `src/AchRouteExecutor.sol` | Earlier V1/V2 aggregators (retained for history/verification) |
| `src/execution/` | Earlier V1/V2 execution adapters |
| `src/AchSponsoredExecutorV3.sol` | Earlier V3 one-signature gasless executor |
| `src/periphery/AchArcNativeUsdcAdapter.sol` | Liquidity and DEX swaps paid from the native USDC balance |
| `src/lens/AchPoolLens.sol` | Read-only pool reader for off-chain tooling (never deployed; used through eth_call) |
| `src/mocks/`, `src/execution/test/` | Test doubles and live-pool test harnesses |
| `scripts/` | Deploy, verify, check and administer the live contracts |
| `deployments/` | Deployment records (`arcMainnet-route-executor-v3.json`, `arcMainnet-sponsored-executor-v5.json`, historical records) |
| `docs/` | `aggregator.md`, `sponsored-executor-v3.md`, `infinity-cl-adapter.md` |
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
