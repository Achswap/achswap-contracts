# AchSwap Base Mainnet (`8453`) Execution Suite

Standalone Base Mainnet smart contract suite built for Solidity `0.8.24` (`cancun` / EIP-1153, `via_ir = true`), completely isolated from the Arc Mainnet (`5042`) contracts in `../achswap-agg/`.

- **Live Deployments:**
  - `AchRouteExecutorBase` **`0x57F8C5C1950E70162778EE9643A9455D830407e1`** (2026-12-11, blocks `69149018–69149315`) with **23 active execution adapters** (IDs `2, 3, 4, 6, 8–26`) covering **88 verified Base DEX factories, pools, vaults, and prop-AMMs** (see `deployments/baseMainnet-route-executor.json`).
  - `AchSponsoredExecutorBaseV5` **`0x75DF8C95b31F0Dac9a68720C072f3d5da40Aa784`** (2026-12-14, block `70079234`, BaseScan + Sourcify verified): zero-approval-tx gasless execution (`executeWithPermit` + `execute`) for Base EIP-2612 tokens (`USDC`, `EURC`, `cbBTC`) with ERC-20 and native ETH (`address(0)`) outputs (see `deployments/baseMainnet-sponsored-executor-v5.json`).
- **Scope & Roadmap:** 0 bps regular swap protocol fee (no AchSwap AMM liquidity deployed on Base). **Agent Wallet (Automatic mode) on Base is next upcoming**; **Base Developer Portal / API expansion is on hold** pending full onboarding and access across all Base liquidity pools. All pre-mainnet internal security audit fixes are completed.

## Architecture

| Contract | Role | Key Features |
|---|---|---|
| `src/AchRouteExecutorBase.sol` | Flagship swap executor | ETH↔WETH9 wrapping, linear (`v3`) + strict topological DAG (`v4`) routes with `consumedMask`, `FLAG_SINGLE_PULL`, optional non-payable Permit2 `executeWithPermit2`, single-slot `FeeConfig` + `paused` + `initialized`, `L-02` fee credit measurement, `Owner (Safe)` + `Operator (EOA)` role split, `Ownable2Step` + `CONFIG_DELAY = 2 days` |
| `src/AchSponsoredExecutorBaseV5.sol` | Active zero-approval gasless executor (`0x75DF…A784`) | Atomic 1-tx Safe-owned deployment; `executeWithPermit` exact-amount EIP-2612 + Permit2 (`allowance == 0` post-tx) for `USDC`/`EURC`/`cbBTC` with ERC-20 & native ETH outputs (`order.value == 0`), EOA + EIP-1271 + EIP-7702 fallback, containment-only `operator` |
| `src/AchSponsoredExecutorBase.sol` | Superseded (undeployed) | Earlier 1-sig Base gasless executor superseded by `AchSponsoredExecutorBaseV5` |
| `src/adapters/AchV2PairAdapterBase.sol` | Adapter ID `2` | 9 Base V2 factories (Uniswap V2, Alien Base `9984/10000`, BaseSwap `9975/10000`, Sushi, SwapBased, Pancake `9975/10000`, Dackie `9975/10000`, SharkSwap, Omni `9975/10000`); `Math.mulDiv` overflow-safe formula; 20B packed or 32B legacy |
| `src/adapters/AchV3PoolAdapterBase.sol` | Adapter ID `3` | 11 Base V3 / Slipstream factories (Aero CL / Slipstream v1–v3 + new, Uniswap V3, Pancake V3, Sushi V3, Alien Base CL, BaseSwap V3, Dackie V3, Thick); 23B packed (`20B factory \| 3B int24 key`) or 64B legacy |
| `src/adapters/AchV4HookAdapterBase.sol` | Adapter ID `4` | Uniswap V4 `PoolManager` with native ETH (`currency0 == address(0)`) WETH9 unwrap/wrap in `unlockCallback`, Owner (Safe) + Operator (deny-only) hook deny-list, compact **7B** hookless / **27B** hooked (`+20B` limit / `+hookData`) or 288B+ legacy |
| `src/adapters/AchInfinityCLAdapterBase.sol` | Adapter ID `8` | PancakeSwap Infinity CL (`CLPoolManager` + `Vault`) with native ETH (`currency0 == address(0)`) WETH9 unwrap/wrap in `lockAcquired`, hook-free fixed-fee enforcement, compact **6B** / **26B** or 224B legacy |
| `src/adapters/AchSolidlyV2AdapterBase.sol` | Adapter ID `9` | 3-mode factory registry (Aerodrome V1/V2 3-arg, Aero Basic Volatile 2-arg, Aero Basic Stable 2-arg); **20B** packed (2-arg), **21B** packed (`20B factory \| 1B stable`), or 64B legacy |
| `src/adapters/AchAlgebraAdapterBase.sol` | Adapter ID `10` | QuickSwap V4, Hydrex Integral, Treble V4 (Algebra Integral); **20B** packed (`20B factory`) or 32B legacy; transient callback guard |

All 9 V2 fees, 11 V3/Slipstream selectors, 3 Solidly modes, and 3 Algebra factories in `script/DeployBase.s.sol` were fork-verified against Base Mainnet block `68133381`.

## Adapter Compact Calldata Summary

| Adapter | Compact Payload | Legacy Payload | L1 Calldata Savings |
|---|---|---|---|
| `AchV2PairAdapterBase` (`2`) | **20B** (`address factory`) | 32B | -37.5% |
| `AchV3PoolAdapterBase` (`3`) | **23B** (`address factory \| int24 key`) | 64B | -64.1% |
| `AchV4HookAdapterBase` (`4`) | **7B** hookless / **27B** hooked (`0x80` header flags + `fee` + `tickSpacing` + opt `hooks`/`limit`/`hookData`) | 288B+ | **-97.6%** / **-90.6%** |
| `AchInfinityCLAdapterBase` (`8`) | **6B** (`flags \| fee \| tickSpacing`) / **26B** (`+limit`) | 224B | **-97.3%** / -88.4% |
| `AchSolidlyV2AdapterBase` (`9`) | **20B** (2-arg factories) / **21B** (`address factory \| uint8 stable`) | 64B | **-68.8%** / -67.2% |
| `AchAlgebraAdapterBase` (`10`) | **20B** (`address factory`) | 32B | -37.5% |

## Solidly V2 Factory Modes (`AchSolidlyV2AdapterBase`)

| Factory | Address | Mode | `getPool` Signature | Compact Payloads |
|---|---|---|---|---|
| `AERODROME_V2_FACTORY` | `0x420DD381b31aEf6683db6B902084cB0FFECe40Da` | `1` (`MODE_3ARG_STABLE_FLAG`) | `getPool(token0, token1, bool stable)` | 21B (`20B \| uint8`) or 64B |
| `AERO_BASIC_VOLATILE_FACTORY` | `0x8E6a9FCd1d638CC760Ffba397605Fe3355dE76D2` | `2` (`MODE_2ARG_VOLATILE`) | `getPool(token0, token1)` | **20B** (`20B`), 21B (`0x00`), or 64B (`false`) |
| `AERO_BASIC_STABLE_FACTORY` | `0x78589E876edcEbdce72ee3436ab3c9AD3a7cEF2D` | `3` (`MODE_2ARG_STABLE`) | `getPool(token0, token1)` | **20B** (`20B`), 21B (`0x01`), or 64B (`true`) |

## Base ETH / WETH9 Mechanics

Unlike Arc (`5042`) where native USDC and `0x3600` share a single balance, Base (`8453`) treats native **ETH** (`address(0)`, 18 decimals) and **WETH9** (`0x4200000000000000000000000000000000000006`, 18 decimals) as two distinct balances:

1. **Native ETH Input (`request.tokenIn == address(0)`):** `execute()` requires `msg.value == request.amountIn`, wraps ETH via `WETH.deposit{value: msg.value}()` once upfront, and runs all route steps in WETH.
2. **Native ETH Output (`request.tokenOut == address(0)`):** Route steps deliver WETH to `AchRouteExecutorBase`. Protocol and partner fees are paid in **WETH** (so Safe/contract fee recipients never revert on ETH `receive()`), `nominalNet` is checked against `minNetAmountOut`, unwrapped via `WETH.withdraw(nominalNet)`, and sent to `request.recipient`.
3. **ETH↔WETH No-op Rejection:** `tokenIn` and `tokenOut` both normalize `address(0)` to `address(WETH)` and revert with `InvalidRoute()` if `tokenIn == tokenOut`.
4. **Native ETH V4 / Infinity CL Pools (`currency0 == address(0)`):** `AchV4HookAdapterBase` and `AchInfinityCLAdapterBase` bridge WETH↔ETH directly inside their manager/vault callbacks (`WETH.withdraw` before `settle{value}`, `WETH.deposit{value}` after `take`) and restrict `receive()` strictly to `WETH` and `poolManager`/`vault`.

## Route Byte Layouts

### Version `3` — Linear Multi-Branch
```
[0]      uint8   version (3)
[1]      uint8   flags (0x00 = per-branch pull, 0x01 = FLAG_SINGLE_PULL)
[2]      uint8   branchCount (1..8)
per branch:
  [0:16] uint128 amountIn
  [16]   uint8   steps (1..8, total <= 48)
  per step:
    [0:2]   uint16  adapterId
    [2:22]  address tokenOut
    [22:24] uint16  dataLen
    [24..]  bytes   data
```

### Version `4` — Topological DAG / Node-Merge Execution
```
[0]      uint8   version (4)
[1]      uint8   flags (0x00 = per-input-step pull, 0x01 = FLAG_SINGLE_PULL)
[2]      uint8   tokenCount (2..16; index 0 = tokenIn, index tokenCount-1 = tokenOut)
[3..]    address[tokenCount - 2] intermediateTokens (strictly nonzero & pairwise distinct)
[+1]     uint8   stepCount (1..48)
per step (strict topological ordering: inIdx < outIdx <= tokenCount - 1):
  [0]    uint8   inIdx (< outIdx)
  [1]    uint8   outIdx (1..tokenCount - 1)
  [2:4]  uint16  adapterId
  [4:6]  uint16  shareBps (1..10000; 10000 uses entire remaining bal[inIdx])
  [6:8]  uint16  dataLen
  [8..]  bytes   data
```
Every input and intermediate token (`0 .. tokenCount - 2`) is strictly verified to have been consumed (`(consumedMask & (1 << k)) != 0` for `1 <= k < tokenCount - 1`) and to end with `bal[k] == 0`.

## Governance & Deployment (`Owner (Safe)` + `Operator (EOA)`)

Base Mainnet (`8453`) deploys **swap execution only**: `script/DeployBase.s.sol` deploys `AchRouteExecutorBase` + all 6 DEX adapters (`2, 3, 4, 8, 9, 10`). Gasless execution is **Arc-only** — `AchSponsoredExecutorBase` is **not deployed on Base** (kept cleanly in `src/AchSponsoredExecutorBase.sol` with its test suite as optional future infrastructure).

### Two-Role Permission Matrix

| Role | `AchRouteExecutorBase` Permissions | `AchV4HookAdapterBase` Permissions |
|---|---|---|
| **Owner (`BASE_SAFE`, multisig)** | Post-launch unpause via `activate()` (after any `pause()`), `activateAdapter(id)` (after 48h timelock), `disableAdapter(id)`, `decreaseProtocolFee`, `scheduleProtocolFee`, `cancelProtocolFee`, `executeProtocolFee()` (after 48h), `scheduleProtocolFeeRecipient`, `cancelProtocolFeeRecipient`, `setOperator` (rotate or revoke to `address(0)`), `transferOwnership` (`Ownable2Step`), plus all Operator actions | `setHookDenied(hook, true \| false)`, `setOperator`, `transferOwnership` (`Ownable2Step`) |
| **Operator (`BASE_OPERATOR`, EOA)** | `addInitialAdapter(id, impl)` (only while `!initialized()`), initial `activate()` (only while `!initialized()`, permanently sealing bootstrap), `scheduleAdapter(id, impl)` (starts 48h timelock), `cancelAdapter(id)`, `pause()` | `setHookDenied(hook, true)` **only** (instant emergency block of malicious hooks; `denied == false` reverts `Unauthorized()`) |
| **Pending Recipient / Owner** | `acceptProtocolFeeRecipient()` (after 48h timelock), `acceptOwnership()` | `acceptOwnership()` |

- `operator` sits in admin storage slot 7 (`pendingRecipientValidAt | operator`) and is never read during `execute()` or `executeWithPermit2()` (**0 extra swap gas**), preserving `_feeConfig` single-slot packing in slot 2.
- Both `AchRouteExecutorBase` and `AchV4HookAdapterBase` support `initialOperator_ = address(0)` (Safe-only mode) and `renounceOwnership()` permanently reverts.

### Deployment & Post-Launch Safe Governance

1. Configure `BASE_SAFE` (deployed Base Safe multisig) and `BASE_OPERATOR` (operations EOA; falls back to `msg.sender` via `vm.envOr("BASE_OPERATOR", msg.sender)`).
2. Run `DeployBase.s.sol` from `BASE_OPERATOR`: `preflight(baseSafe, baseOperator)` checks `chainid == 8453`, Safe bytecode, nonzero operator, and all Base singletons/factories; `_deploy` deploys `AchRouteExecutorBase` + 6 adapters (`2, 3, 4, 8, 9, 10`), wires `addInitialAdapter(2, 3, 4, 8, 9, 10)`, and calls initial `activate()` so the deployment is **immediately live & sealed** (`initialized() == true`, `paused() == false`) with zero Safe approvals needed for initial launch.
3. Verify bytecode on BaseScan and confirm `owner() == BASE_SAFE`, `operator() == BASE_OPERATOR`, `initialized() == true`, `paused() == false`, `feeConfig()`, and all 6 active adapters.
4. All post-launch sensitive actions — unpausing via `activate()` after a `pause()`, `activateAdapter(id)` (after 48h), `disableAdapter(id)`, protocol fee/recipient changes, and `setOperator(...)` — strictly require **`BASE_SAFE`** (`onlyOwner`).

## Commands

```powershell
# Compile & print runtime bytecode sizes (excluding tests)
forge build --sizes --skip "test/**"

# Run full non-fork Foundry test suite
forge test --no-match-contract Fork -vv

# Run deep stateless fuzz (2,000 runs/test) + stateful invariants (256 runs × 500 depth)
forge test --match-path test/BaseFuzzAndInvariant.t.sol --fuzz-runs 2000 -vv

# Dry-run deployment simulation against a Base fork (never broadcast without review)
forge script script/DeployBase.s.sol --rpc-url $BASE_RPC_URL
```

## Security Testing Report — Base Router, V5 & 23 Adapters (2026-12-22)

- **Unit & adapter tests:** `103 / 103` non-fork tests passed (`AchRouteExecutorBaseTest` 20, `AchSponsoredExecutorBaseV5Test` 20, `AchSponsoredExecutorBaseTest` 10, `BaseAdaptersTest` 15, `AdaptersWave1CoreTest` 10, `AdaptersWave1CustomTest` 8, `AdaptersWave1VaultsAndPropTest` 12, `AdaptersWave2Test` 8).
- **Deep stateless fuzzing (`test/BaseFuzzAndInvariant.t.sol`):** `2 / 2` passed at `2,000` runs each (`4,000` runs total) — covering Base Router ETH↔ERC-20 round-trips with WETH fee payouts to an ETH-rejecting Safe, and `AchSponsoredExecutorBaseV5` (`0x75DF8C95b31F0Dac9a68720C072f3d5da40Aa784`) native ETH output (direct & forwarded), partial spend, pre-existing dust, and front-run permit resilience.
- **Stateful invariant fuzzing (`StdInvariant`):**
  - `BaseRouteExecutorInvariantTest`: **256 runs × 500 depth = 128,000 calls, 0 reverts** — verifies `<= 1%` cap, 48h `CONFIG_DELAY`, Safe vs operator role split (`disableAdapter` / `activateAdapter` / post-init unpause strictly Safe-only), ETH/WETH/DAG/Permit2/FoT conservation, dust preservation, and hostile adapter rejection.
  - `BaseSponsoredExecutorV5InvariantTest`: **256 runs × 500 depth = 128,000 calls, 0 reverts** — verifies EOA + EIP-1271 `executeWithPermit` (ERC-20 & native ETH outputs), `order.value == 0` enforcement, zero lingering Permit2/spender allowances, stray ETH & leftover input refunds, dust preservation, replay/reentrancy rejection, and operator containment.
- **Slither `0.11.6` (102 detectors):** 101 contracts analyzed (full inheritance resolved), 196 raw alerts manually triaged — **0 Critical / High / Medium vulnerabilities** (see root [`../README.md`](../README.md) for triage notes).
