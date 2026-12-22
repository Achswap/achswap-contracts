# AchSwap Smart Contracts

Verified smart contracts, deployment manifests, and security test suites for **AchSwap** on **Arc Mainnet (`5042`)** and **Base Mainnet (`8453`)**.

See [`MAINNET_CONTRACTS.md`](MAINNET_CONTRACTS.md) for deployed mainnet addresses and [`security.md`](security.md) for security guarantees and vulnerability disclosure.

## Active Contract Suites

| Suite | Chains | Compiler | Core Production Contracts |
|---|---|---|---|
| [`limit-orders/`](limit-orders/README.md) | Arc (`5042`), Base (`8453`) | Solc `0.8.30` (`cancun`, `via_ir`) | `AchLimitOrderProtocol` (Arc), `AchFeeTakerV2` (Arc & Base, CreateX CREATE3), `AchLimitFiller` (Arc & Base) |
| [`achswap-agg/`](achswap-agg/README.md) | Arc (`5042`) | Solc `0.8.24` (`cancun`, `via_ir`) | `AchRouteExecutorV3`, `AchSponsoredExecutorV5` (zero-approval EIP-2612 + Permit2), 6 consolidated V3 adapters (IDs `2, 3, 4, 5, 6, 8`) |
| [`base/`](base/README.md) | Base (`8453`) | Solc `0.8.24` (`cancun`, `via_ir`) | `AchRouteExecutorBase`, `AchSponsoredExecutorBaseV5` (zero-approval EIP-2612 + Permit2), 23 DEX adapters (IDs `2, 3, 4, 6, 8–26`) |

---

## Security Testing & Static Analysis Report (2026-12-22)

Internal automated security testing campaign covering **Foundry unit/regression tests**, **deep stateless fuzzing**, **stateful invariant fuzzing (`StdInvariant`)**, and **Slither static analysis (`0.11.6`, 102 detectors)** across all active mainnet suites. *(Internal verification campaign — not a third-party audit.)*

### Summary Matrix

| Suite | Unit & Regression | Stateless Fuzz (2,000 runs / test) | Stateful Invariants (256 runs × 500 depth) | Slither `0.11.6` Static Analysis | Real Findings |
|---|---|---|---|---|---|
| [`limit-orders/`](limit-orders/README.md) | **24 / 24** passed | **4 / 4** passed (**8,000** runs) | **2 handlers / 10 invariants** — **256,000** calls (**0** reverts) | **63** contracts analyzed (51 raw alerts triaged) | **0** Critical / High / Medium |
| [`achswap-agg/`](achswap-agg/README.md) (Arc V3/V5) | **62 / 62** passed | **3 / 3** passed (**6,000** runs) | **2 handlers** — **256,000** calls (**0** reverts) | **61** contracts analyzed (98 raw alerts triaged) | **0** Critical / High / Medium |
| [`base/`](base/README.md) (Base Router/V5/23 Adapters) | **103 / 103** non-fork passed | **2 / 2** passed (**4,000** runs) | **2 handlers** — **256,000** calls (**0** reverts) | **101** contracts analyzed (196 raw alerts triaged) | **0** Critical / High / Medium |
| **Total** | **189 / 189 passed** | **9 tests / 18,000 runs** | **6 handlers / 768,000 calls (0 reverts)** | **225 contracts analyzed (345 raw alerts triaged)** | **0 exploitable issues** |

### Verified Invariant Properties

- **Limit Orders (`limit-orders/test/LimitOrdersFuzzAndInvariant.t.sol`):**
  - `AchFeeTakerV2`: `protocolFee1e5 <= 500` (`0.50%` immutable cap); no fee increase can activate without explicit Safe `approveFeeIncrease(exactProposedFee)` + full 48-hour cooldown + `releaseFeeIncrease()`; immediate decreases and overwritten requests wipe pending approval state; `Ownable2Step` enforced with `renounceOwnership()` disabled.
  - Full lifecycle (`AchLimitOrderProtocol` + `AchFeeTakerV2` + `AchLimitFiller`): zero residual router/LOP allowances; strict pre-existing dust preservation; zero resting balances on `AchFeeTakerV2` beyond explicit donations; exact `maker + Safe == grossTaking` conservation; maker always receives `>=` signed net rate across full fills, multi-step partial fills, dynamic mid-order fee changes, and both `isMakingAmount` modes; FoT inputs, unauthorized routers, and operator escalations revert.
- **Arc V3 / V5 (`achswap-agg/test-v3/ArcV3FuzzAndInvariant.t.sol`):**
  - `AchRouteExecutorV3`: `protocolFeeBps <= 100` (`1%` cap); `initialized` irreversible (`addInitialAdapter` permanently dead post-activation); 48-hour `CONFIG_DELAY` enforced on fee increases, fee recipient changes, and post-init adapter activations; `disableAdapter` strictly Safe-only and permanent; exact linear (`v3`) + diamond DAG (`v4`) + Arc native USDC (`0x3600` / `address(0)`) conservation and sub-scale dust refunds; FoT output measurement and hostile adapter `pay()` rejection.
  - `AchSponsoredExecutorV5`: zero lingering `allowance(user, PERMIT2)` after `executeWithPermit` (including front-run permit resilience); zero lingering `allowance(executor, spender)`; exact partial-fill leftover refunds; stray native refunds; strict dust preservation; nonce replay, witness tampering, and permit reentrancy revert; operator restricted to containment-only (`pause` / `remove*`).
- **Base Router / V5 (`base/test/BaseFuzzAndInvariant.t.sol`):**
  - `AchRouteExecutorBase`: 48-hour timelocks, Safe vs operator role boundaries (`operator` may `scheduleAdapter`/`cancelAdapter`/`pause` but cannot `activateAdapter`/`disableAdapter`/unpause), ETH↔WETH9 wrapping with WETH fee delivery to ETH-rejecting Safes, topological DAG conservation, FoT output measurement, dust preservation, and hostile adapter rejection.
  - `AchSponsoredExecutorBaseV5`: EOA and EIP-1271 smart-wallet `executeWithPermit` across ERC-20 and native ETH (`address(0)`) outputs (direct and forwarded), `order.value == 0` enforcement, zero lingering Permit2/spender allowances, stray ETH and partial-input refunds, dust preservation, nonce replay and permit reentrancy rejection, and operator containment.

### Slither Static Analysis Triage

All 345 raw alerts across 225 contracts (97 High, 78 Medium, 49 Low, 121 Informational; zero unresolved inheritance) were manually inspected:
- **All 97 High alerts are confirmed false positives:**
  - `reentrancy-balance` (89): Slither `0.11.6` does not model EIP-1153 `ReentrancyGuardTransient` (`tload`/`tstore`) or `onlyExecutor` adapters protected by executor transient locks and per-adapter `CTX_SWAP`/`CTX_LOCK` guards.
  - `arbitrary-send-eth` (6): Native recipients are cryptographically bound in signed Permit2 witnesses, signed LOP orders, or `onlyOwner`.
  - `encode-packed-collision` (1, `AchLimitFiller.sol`): Length-delimited 1inch `TakerTraits` buffer (lengths encoded in bit-packed traits), never hashed.
  - `controlled-delegatecall` (1, 1inch vendor `OrderMixin.simulate()`): Unconditionally reverts via `SimulationResults`.
- **Minor / Informational defense-in-depth notes (non-exploitable):**
  - `AchV4HookAdapterV3.sol` (Arc) ignores the `uint256` return value of `poolManager.settle()` (unlike `AchV4HookAdapterBase.sol`, which asserts `== d.amountIn`); safe on-chain because Uniswap V4 `PoolManager.unlock()` reverts `CurrencyNotSettled()` on any shortfall.
  - `AchLimitFiller.sol` `rescueTokens`/`rescueEth` are `onlyOwner` (Safe) without `nonReentrant` (unlike V5 sponsored executors); safe because the Safe multisig is never an active keeper mid-fill.
  - `AchFeeTakerV2.sol` reverts `FeeTooHigh()` on custom non-open whitelisted orders if `effectiveResolverFee + protocolFee1e5 > 500` after a future 48h fee increase; standard open AchSwap orders (`whitelist == 0x00`, `effectiveResolverFee == 0`) are unaffected up to the 0.50% cap.
  - Verbatim 1inch `FeeTaker.sol` sends unwrapped WETH fees via `.call{value: amount}("")` when `unwrapWeth == true` (compatible with Gnosis Safe `0x0dbd…BCf0`; avoid ETH-rejecting fee recipients on unwrapped orders).
  - `AchIziSwapAdapterBase.sol` tolerates bounded discrete-point rounding dust up to `max(1 wei, 1 bps)` in the pool so `PAY_LEFT` clears to zero; user slippage (`minNetAmountOut`) protects final output.

---

## Reproducing All Test Suites

```bash
# 1. Limit Orders (Arc & Base)
cd limit-orders
forge test --no-match-contract Fork -vv
forge test --match-path test/LimitOrdersFuzzAndInvariant.t.sol --fuzz-runs 2000 -vv

# 2. Arc Mainnet V3 Aggregator & Gasless V5
cd ../achswap-agg
FOUNDRY_CONFIG=foundry.v3.toml forge test --no-match-contract Fork -vv
FOUNDRY_CONFIG=foundry.v3.toml forge test --match-path test-v3/ArcV3FuzzAndInvariant.t.sol --fuzz-runs 2000 -vv

# 3. Base Mainnet 23-Adapter Router & Gasless Base V5
cd ../base
forge test --no-match-contract Fork -vv
forge test --match-path test/BaseFuzzAndInvariant.t.sol --fuzz-runs 2000 -vv
```
