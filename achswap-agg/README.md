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
| `test-v3/` | Foundry unit, deep stateless fuzz, stateful invariant (`ArcV3FuzzAndInvariant.t.sol`), and Arc Mainnet fork test suites |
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

### Active Arc V3 / Gasless V5 (Foundry)

```bash
# Unit & regression suite (62 non-fork tests)
FOUNDRY_CONFIG=foundry.v3.toml forge test --no-match-contract Fork -vv

# Deep stateless fuzz (2,000 runs/test) + stateful invariants (256 runs × 500 depth)
FOUNDRY_CONFIG=foundry.v3.toml forge test --match-path test-v3/ArcV3FuzzAndInvariant.t.sol --fuzz-runs 2000 -vv
```

### Legacy Hardhat Suite & Bytecode Check

```bash
npm install
npx hardhat test
```

```bash
npx hardhat run scripts/check-aggregator-bytecode.js --network arcMainnet
```

## Security Testing Report — Arc V3 / V5 (2026-12-22)

- **Unit & regression tests:** `62 / 62` passed (`AchRouteExecutorV3Test` 23, `AchSponsoredExecutorV5Test` 13, `AchSponsoredExecutorV4Test` 15, `AchV3RemediationRegressionTest` 11).
- **Deep stateless fuzzing (`test-v3/ArcV3FuzzAndInvariant.t.sol`):** `3 / 3` passed at `2,000` runs each (`6,000` runs total) — covering 5-step diamond DAG arbitrary splits/fees, Arc native USDC (`0x3600` / `address(0)`) dust refunds + whole-scale outputs, and V5 `executeWithPermit` front-run + partial spend + dust preservation.
- **Stateful invariant fuzzing (`StdInvariant`):**
  - `ArcRouteExecutorV3InvariantTest`: **256 runs × 500 depth = 128,000 calls, 0 reverts** — verifies `<= 1%` cap, 48h `CONFIG_DELAY`, Safe-only `disableAdapter`, irreversible `initialized`, linear/DAG/native-USDC/FoT accounting, dust preservation, and hostile adapter `pay()` rejection.
  - `ArcSponsoredExecutorV5InvariantTest`: **256 runs × 500 depth = 128,000 calls, 0 reverts** — verifies zero lingering `allowance(user, PERMIT2)` and `allowance(exec, spender)`, exact refunds, dust preservation, replay/reentrancy/witness-tamper rejection, and operator containment.
- **Slither `0.11.6` (102 detectors):** 61 contracts analyzed, 98 raw alerts manually triaged — **0 Critical / High / Medium vulnerabilities** (see root [`../README.md`](../README.md) for triage notes).

Deployment, verification and administration are in `docs/aggregator.md#operations`; every script that sends transactions is a dry run unless `LIVE=YES`.

Addresses: `../MAINNET_CONTRACTS.md`.
