# AchSwap — Pre-Audit Security Review

## 2026-07-28 aggregator-v3 superseding addendum

The detailed finding narratives below are retained as historical audit evidence and include old addresses, constructor arities, line numbers, fixed-fee assumptions, and test totals. For current integration state, read [`CONTEXT.md`](CONTEXT.md) and `achswap-agg/deployments/arcTestnet-aggregator-v3.json`.

Current internal hardening status:

- 37 aggregator/gasless tests pass.
- Shared fee governance starts at 5 bps, is capped permanently at 15 bps, and timelocks increases for two days.
- Gasless direct V2/V3/V4 routes no longer bypass fees; direct output is measured and settled through the vault.
- Gasless EIP-712 version 2 binds `maxFeeBps`; execution rechecks the cap after external calls.
- Normal execution adds max-fee entry points.
- Every adapter registration requires an immutable liquidity domain; duplicate-domain split quotes and executions are rejected.
- V2 standard/FOT and V3 legacy/Router02 models have separate adapter behavior and gasless model configuration.
- Adapter/intermediate/fee-tier/pool counts are bounded.
- V4 nonzero hooks require explicit allowlisting and registered pools can be deactivated.
- Deployment records contain creation receipts and runtime code hashes; Arc smoke verification passed.
- A live gasless native-USDC-to-ACHS transaction passed: `0x03a7b1eb3a2913e7c512a222fb6e260c41708f3538fa00d3e1ec867ff166b026`.

Remaining release risks:

- Testnet ownership and fee receipt are still controlled by the deployer EOA; production should use reviewed multisig/timelock accounts.
- Tax rates cannot be universally discovered from a quote; unknown tokens still require simulation/conservative minimums.
- The current V4 adapter has no registered/liquid pools.
- `AchSwapGasless` runtime is 24,396 bytes, only 180 bytes below the EIP-170 limit.
- This internal pass is not a substitute for an independent external audit.

**Reviewer:** Internal pass (Claude) before external audit
**Date:** 2026-06-24
**Goal:** Find and explain every correctness / safety issue in the *custom* Solidity so they can be fixed before the formal audit, maximizing the audit score.

> How to use this file: each finding has an ID, a severity, the exact file + lines, a plain-English explanation of *what* is wrong and *why* it is a risk, and a concrete **Fix**. You can paste a single finding (or the whole file) into an AI coding agent as a fix prompt. Findings are independent unless noted.

---

## 1. Scope

### In scope (custom code — reviewed line by line)
**Aggregator (`achswap-agg/src/`)**
- `AchExecutionRouter.sol`
- `AchQuoteEngine.sol`
- `AchVault.sol`
- `AchV2Adapter.sol`
- `AchV3Adapter.sol`
- `AchV4Adapter.sol`
- `interfaces/IShared.sol`
- `libraries/SafeTransferLib.sol`
- `AchSwapGasless.sol` (meta-tx / Permit2 relayer)
- `script/Deploy.s.sol`

**Custom Uniswap-V4 integration (inside `v4/`)**
- `v4/src/AchSwapV4Router.sol`
- `v4/src/AchSwapV4Hook.sol`
- `v4/src/Create2Factory.sol` (not re-derived here; trivial)
- `v4/src/libraries/LiquidityAmounts.sol` (Uniswap periphery copy)

**RWA subsystem (`Rwa+ADPOTOR/`, currently stored as `.sol.txt`)**
- `AchRWAOracle.sol`
- `RWAVault.sol`
- `RWASynth.sol`
- `AchSwapAdapter_v2.sol` (standalone/legacy aggregator)

### Out of scope (treated as trusted / not re-audited)
- `v4/src/` canonical `v4-core` (PoolManager, libraries, types…). The working tree is the upstream `Uniswap/v4-core` commit with **no modifications** other than the added `AchSwap*` files and a `.env`. Do **not** spend audit budget re-auditing canonical V4.
- `node_modules/`, OpenZeppelin, `forge-std`.
- `achswap-agg/src/mocks/*` — test doubles. **Confirmed not imported by any production contract.** They must be excluded from production builds/deployments (see L-02).

### Severity legend
- **Critical** — direct loss of user/protocol funds, or trivially triggerable.
- **High** — loss of funds under realistic conditions (misconfig, oracle latency, compromised privileged role with low bar).
- **Medium** — fund loss only in edge cases, griefing/DoS, or strong trust assumptions.
- **Low / Informational** — hardening, dead code, maintainability, footguns.

---

## 2. Findings summary

| ID | Severity | Component | Title |
|----|----------|-----------|-------|
| H-01 | High | RWAVault + Oracle | Synthetic vault is uncollateralized → oracle-latency arbitrage / bank-run drains reserve |
| H-02 | High | Oracle | Single trusted submitter + 100%/update deviation + no min-interval = price manipulation |
| H-03 | High | AchExecutionRouter | Native V4 routing depends on unvalidated owner-set `protocol` metadata; mismatch breaks native swaps (DoS), can strand native output |
| ~~H-04~~ | Info ✓ | AchSwapGasless | **CORRECTED — not a bug.** Arc native-USDC `0x3600` ↔ native `×1e12` scaling is correct (one asset, dual representation). Optional deploy-time assertion only. |
| H-05 | High | AchSwapGasless | Legacy relayer paths (`execute`/`executeSplit`) let a trusted relayer choose the route → value extraction |
| M-01 | Medium | All adapters | No real swap deadline (`block.timestamp` passed as deadline) |
| M-02 | Medium | AchV4Adapter / V4Router | Partial fills strand input; V4Router native refund goes to `msg.sender` (the relayer), not the user |
| M-03 | Medium | AchV4Adapter | Quote revert decoded by `length == 32`; spoofable by a registered hook (griefing) |
| M-04 | Medium | AchSwapAdapter_v2 | Unchecked ERC20 calls + "send full balance" delivery |
| M-05 | Medium | Router/Vault/QuoteEngine | Centralization: trusted router can credit arbitrary vault balances; single-step ownership |
| M-06 | Medium | SafeTransferLib | Transfers to a code-less address silently "succeed" |
| M-07 | Medium | RWAVault | All pairs share one global reserve (cross-pair contamination) |
| L-01 | Low | AchExecutionRouter | `REF_FEE_BPS = 0` → entire referrer code path is dead/misleading |
| L-02 | Low | mocks | Mock contracts live under `src/` and could be deployed by mistake |
| L-03 | Low | Deploy.s.sol | Historical script drift; current Forge path is explicitly wrapped-only |
| L-04 | Low | V4 | Two independent V4 integrations (`AchV4Adapter` vs `AchSwapV4Router`) |
| L-05 | Low | Oracle | First price has no deviation bound; deviation cap configurable up to 100% |
| L-06 | Low | All | Floating / mixed pragmas (`^0.8.24` and `0.8.26`) |
| L-07 | Info | AchVault | `credit()` trusts the router to have actually transferred tokens (accounting only) |

---

## 2.5 Resolution status (updated 2026-06-24)

**Aggregator + gasless core — FIXED, tested (21/21 Hardhat tests pass), and redeployed to arcTestnet + smoke-verified:**

| ID | Status | What changed |
|----|--------|--------------|
| H-03 | ✅ Fixed | Added immutable `protocolId()` to `IAdapter`; each adapter self-declares 1/2/3; `AchExecutionRouter` reads `adapter.protocolId()` instead of owner-set metadata. New test proves native-V4 routing works with **no** metadata set. |
| H-05 | ✅ Fixed | Deleted the untested legacy `execute`/`executeSplit` relayer paths and all their machinery (`onlyLegacyRelayer`, `trustedRelayers`, `legacyDirectEnabled`, helpers, types, events). Only the signature-bound `executeSigned`/`executeAggregator`/`executeV4` remain. |
| H-04 | ✅ N/A | Withdrawn — was a misread of Arc's native-USDC dual representation. No change needed. |
| M-01 | ✅ Fixed | Added a `deadline` parameter + `notExpired` modifier to `swap`/`swapWithSourceMask`/`batchSwap`; gasless forwards the already-signed `request.deadline`. New test asserts expired swaps revert. |
| M-02 | ✅ Fixed | `AchV4Adapter` requires full exact-input consumption (reverts instead of stranding input). Gasless `executeV4`/`_executeSignedV4` now forward any V4 native partial-fill refund to the user via a measured balance delta (`_refundNativeTo`). New test confirms nothing is left stranded in the contract. |
| M-03 | ✅ Fixed | `AchV4Adapter` quote now reverts with a selector-tagged `QuoteResult(uint256)` error; decode checks selector + length (a hook can no longer spoof a quote). |
| M-05 | ✅ Fixed | Two-step ownership (`transferOwnership`/`acceptOwnership`) on router/vault/quote-engine; vault & quote-engine `setRouter` made **set-once**. New test covers it. |
| M-06 | ✅ Fixed | `SafeTransferLib` now reverts (`TokenHasNoCode`) on a transfer/approve to a code-less address. |
| L-01 | ✅ Fixed | Removed the dead `REF_FEE_BPS`/referrer-fee branch; `referrer` kept as a documented (currently unpaid) field. |
| L-03 | ✅ Fixed | Updated Foundry constructor arity, adapter metadata, and executor binding. It is explicitly wrapped-only; Hardhat `deploy.js` is the supported profile-aware path. |

**RWA subsystem — renamed to `.sol`, hardened where there were code bugs, and now covered by a 15-test Hardhat suite (`test-rwa/`, run via `hardhat.rwa.config.js`):**

| ID | Status | Reason |
|----|--------|--------|
| M-04 | ✅ Fixed | RWA `AchSwapAdapter_v2`: checked ERC20 transfers/approves (reverts on failure / code-less token), delivers a **measured** output amount instead of dumping the full balance, rejects `tokenIn == tokenOut`. Tested. |
| H-02 | ⚠️ Partly | Added a per-pair `minUpdateInterval` (+ `setMinUpdateInterval`) to rate-limit price walking, with a test. The **single-submitter trust model / quorum** is a deliberate product choice (off-chain keeper) — see below. |
| L-06 | ✅ Fixed | Production aggregator contracts pinned to exact `pragma solidity 0.8.24`. (Custom V4 contracts in `v4/` stay on `0.8.26` to match `v4-core`.) |
| H-01, M-07, L-05, L-07 | 🟡 Accepted / documented | These are **design properties**, not code bugs: the synth is backed only by the owner-funded reserve (H-01), pairs share that reserve (M-07), the first oracle price has no external anchor (L-05), and `credit()` trusts the router by construction (L-07). The code is reentrancy-safe, access-controlled, slippage-checked, and the redeem path **reverts** rather than over-paying when the reserve is short (proven by the `insolvency guard` test). An auditor will still *comment* on the uncollateralized-synth + centralized-oracle model regardless of code quality — that is inherent to the product design, so it cannot be "coded away." See §3 H-01/H-02. |
| M-02 (gasless V4 refund) | ✅ Fixed | See the aggregator table above — native partial-fill refund is now forwarded to the user and tested. |
| L-02 (mocks in `src/`) | 🟡 Accepted | Cosmetic; mocks confirmed not referenced by `deploy.js`, so they are compiled but never deployed. |
| L-04 | 🟡 Accepted | Two V4 integrations (`AchV4Adapter` + `AchSwapV4Router`) kept intentionally; both reviewed. |

**RWA files renamed** `Rwa+ADPOTOR/*.sol.txt` → `*.sol` (real, compilable Solidity; 4/4 compile). Frontend impact of all changes is documented in `INTEGRATION.md`.

**Historical regression totals at the time of this section:** aggregator/gasless **28** tests + RWA **15** tests + direct V4 router **5** integration tests. The superseding aggregator-v3 suite now has **37** passing aggregator/gasless tests.

**Previous testnet deployment (chainId 5042002):** vault `0x392B052A29fE895C35739DbcC7Ac442DEFDF1255`, v2Adapter `0x2E48b6C9357e62951E9d99a0D2Ba32C97AFFacc6`, v3Adapter `0x598D1dc441F9A1B6Afcaf8A87654e2c122680671`, v4Adapter `0x9aF1140Fd19C0243db4A693ab4c65cb38A88bAFA`, quoteEngine `0x8A7149e0D1A0ddBDa0a5Fb28302ce720615c80F5`, executionRouter `0x7fC867fe811Dc438Eea1b9c64B04A4cbCE536F68`, gasless `0x781ace93f8EE4C7B0BC9792303CA27F25E6DC87F`. These addresses predate the July 2026 changes below and do not contain the current code.

**Current aggregator-v3 testnet deployment (chainId 5042002):** fee controller `0x83A818d52239F035fE1A0654b76440d74607227d`, vault `0x77F9f4aa5F3A5DC13e995C6cdB5ee77fedD11A19`, V2/V3/V4 adapters `0xE7f8FB2A0A41b13d5e5D7358a5Ba9aC3B1064f64` / `0xAe58Fd3e5aC653d3634B961B8281144EB22FB40c` / `0xD1dd4311893e3477F0A2e72FdB123BBDbB586d77`, quote engine `0x8446370Edc5605E2B52Bd99A751cdC13440BbCf6`, execution router `0xB7C10E6C9995021D5BEbd589d75BBa74f5f89977`, and gasless `0xe08A2c51a29E199923b5aaC975d9E45e9a6DE9F0`. The V4 manager/router are `0xa45Cfe5eAc143De3Df3f028AA3799C2f24420619` / `0x80E9cB575Ceb00081af61cCe40f09B8063f187f9`. Creation-receipt, runtime-code-hash, immutable-wiring, quote, static execution, and live gasless checks pass. The V4 adapter currently has no registered pools.

## 2.6 July 2026 native-adapter and transfer-tax audit addendum

This addendum records a new internal pass over the aggregator changes. The older finding narratives below are retained as historical audit evidence and their old line numbers/constructor descriptions may no longer match current source.

| ID | Severity | Status | Result |
|----|----------|--------|--------|
| J-01 | High | ✅ Fixed | Taxed output tokens could satisfy slippage before the final taxed transfer, while vault liabilities used the nominal fee. The execution router now enforces `amountOutMin` on the recipient's measured balance increase and credits only the vault's measured receipt. |
| J-02 | Medium | ✅ Fixed | A global WUSDC in the execution router prevented adapters for routers with different wrappers. Raw native value is now forwarded per segment and each adapter performs its own wrap/unwrap and measured accounting. |
| J-03 | Medium | ✅ Fixed | Production adapter `execute` functions were callable by anyone, allowing arbitrary callers to sweep stranded dust. Every adapter is now bound once to the execution router with `setExecutor`; adapter ownership is two-step. |
| J-04 | Medium | ✅ Fixed | Gasless V4 ERC20 partial-fill refunds could remain in the gasless contract, and nominal return values did not protect taxed outputs. Both signed V4 paths now refund measured unused ERC20 input and enforce the signed minimum on actual recipient balance increase. |
| J-05 | Medium | ✅ Fixed / bounded | V2 adapters explicitly support common fee-on-transfer inputs; V3/V4 reject inputs when a tax is observed before an unsupported adapter. `quoteFeeOnTransferWithOptions` filters to opted-in sources. Arbitrary dynamic/address-exempt taxes cannot be universally detected, so simulation and conservative slippage remain required. |
| J-06 | High (credential) | ✅ Removed; rotation required | A tracked subgraph bearer credential in `scripts/sync-v4-pools.js` was replaced with required `GRAPH_AUTH` environment input. Because the prior value remains in Git history, revoke/rotate it before using the script again. |
| J-07 | Informational | ✅ Clarified | Arc `0xfffffffffffffffffffffffffffffffffffffffe` is a native-transfer system event-emitter, not a Uniswap token sentinel. No adapter treats it as a token. V4 uses `address(0)`; the no-wrapper V2/V3 profile uses Arc's canonical `0x3600...` USDC interface with exact `1e12` scaling. |
| J-08 | Medium | ✅ Fixed | Mutation scripts could trust the historical deployment JSON or auto-register permissionless subgraph pools. New deployment records are schema/release tagged; configure/add-source/V4-sync validate chain, code, router/executor wiring, and reject old records. V4 sync additionally requires token/hook allowlists, minimum liquidity, a 32-pool default cap, and explicit confirmation. |

New deployment profiles are `wrapped` (custom wrapper per source) and `arc-native` (canonical dual interface). The current constructors are `AchFeeController(initialFeeRecipient)`, `AchQuoteEngine(feeController)`, `AchExecutionRouter(quoteEngine,vault,feeController)`, and `AchV4Adapter(poolManager)`. Router-specific variants cover V2 standard/FOT and V3 legacy/Router02 calldata. The RWA oracle/vault/standalone adapter remain separate; their deployment does not resolve the accepted economic risks in §3.

---

## 3. High severity

### H-01 — RWA synthetic vault is uncollateralized; oracle latency lets arbitrageurs drain the reserve
**Severity:** High (economic / design)
**Files:** `Rwa+ADPOTOR/RWAVault.sol` (`buy` L174–210, `redeem` L217–266), `Rwa+ADPOTOR/AchRWAOracle.sol`

**What happens**
`buy()` mints `synth = netUsdc * 1e18 / price` and adds only `netUsdc` to `totalReserve`. `redeem()` pays out `synthAmount * price / 1e18` at the *current* oracle price. The only solvency guard is `require(netOut <= totalReserve)`.

There is **no mechanism keeping the reserve ≥ the USD value of outstanding synths.** The synth tracks an external real-world price (stocks/forex/commodities) that is *publicly known off-chain before* the keeper posts it on-chain every ~60s.

**Why it is a risk**
1. **Latency arbitrage (no collusion needed).** When the real asset ticks up, an arbitrageur who already holds synth (or buys in the same block before the update) redeems right after the update is posted, extracting `Δprice` from the shared reserve. With a 0.3% fee and 60s updates, any real move > 0.3% inside the latency window is risk-free profit paid out of `totalReserve`. Liquid assets routinely move > 0.3% per minute. This bleeds the reserve over time.
2. **Bank run / first-come-first-served insolvency.** Because mint price ≠ guaranteed redeem price, a price rally makes the reserve unable to cover all redemptions. Early redeemers are paid in full; late redeemers hit `insufficient reserve` and are stuck holding synth they cannot redeem.

**Fix (design-level — discuss with the team)**
- Treat this as an *owner-funded, owner-risk* product and make that explicit, **or**
- Add protections: (a) charge a spread/fee large enough to beat realistic per-interval moves, (b) add per-block / per-update mint+redeem caps, (c) require fresh on-chain price with a short `maxStaleness` *and* a commit-delay so users cannot redeem against a price they already knew, (d) enforce a collateralization invariant (block mint when `reserveRatio()` would drop below a floor), (e) consider an oracle with a short TWAP / heartbeat + multiple independent submitters (see H-02).
- At minimum, document the trust + insolvency model prominently for auditors and users.

---

### H-02 — Oracle: single authorized submitter, 100%-per-update deviation cap, no minimum update interval
**Severity:** High
**File:** `Rwa+ADPOTOR/AchRWAOracle.sol`
**Lines:** `MAX_DEVIATION = 10_000` (L17), `createPair` deviation bound `_maxDeviation <= MAX_DEVIATION` (L216–219), deviation check in `_submitPrice` (L354–361) and `submitPriceBatch` (L335–342). No per-pair `lastUpdated`-based rate limit on writes.

**What happens**
Any address in `isSubmitter` can call `submitPrice`/`submitPriceBatch`. The only bound on a price write is the deviation check `diff * 10_000 <= prev * maxDeviation`. `maxDeviation` may be set as high as `10_000` bps = **100% move per update**, and there is **no minimum time between updates** — a submitter can write again in the very next block.

**Why it is a risk**
- A **single** compromised/malicious submitter is enough (no quorum, no median). The whole RWAVault mints/redeems real USDC at whatever this one feed says.
- Even with a tighter `maxDeviation`, the absence of a per-update interval means the bound is applied *per write*, so price can be walked arbitrarily far across consecutive blocks. Combined with H-01, a submitter can pump a thinly-held synth and redeem it for the shared reserve.

**Fix**
- Require ≥ N independent submitters and aggregate (median) before committing a price; or integrate a reputable push oracle.
- Add a per-pair minimum interval between accepted writes, and keep `maxDeviation` realistic (e.g. ≤ a few %).
- Keep submitter keys in HSM/multisig; log and alarm on near-cap deviations.

---

### H-03 — Aggregator native-V4 routing correctness depends on unvalidated `protocol` metadata; a wrong value breaks native swaps (DoS) and can strand native output
**Severity:** High (config-dependent; the production path uses native V4 pools)
**Files:** `achswap-agg/src/AchExecutionRouter.sol` (`isV4` derivation L223 + `_adapterProtocol` L286–288; `_fundAdapter` L290–312; native-out measurement L230–242), `achswap-agg/src/AchV4Adapter.sol` (`execute` native check L141)

**What happens**
The router decides how to fund an adapter and how to measure its output solely from off-chain-set metadata:
```solidity
bool isV4 = _adapterProtocol(seg.adapterIdx) == 3;          // L223
// reads adapterMetadata[idx].protocol, set by the OWNER off-chain (or never set → 0)
```
- For native **input**, `_fundAdapter` only forwards raw native (`callValue = amount`) when `isV4`; otherwise it wraps to WUSDC and sends WUSDC. (L298–306)
- For native **output**, the router measures the received amount as `address(this).balance` delta only when `isV4`; otherwise it measures a WUSDC `balanceOf` delta. (L230–242)

The `AchV4Adapter` for a native pool **requires raw native** (`require(msg.value == amountIn)`, L141) and **delivers raw native** (`poolManager.take(nativeCurrency, recipient, amtOut)`).

If the V4 adapter's `protocol` is **not** 3 (e.g. registered with `addAdapter` instead of `addAdapterWithMetadata`, or `setAdapterMetadata` called with a wrong value):
- **Native-in:** router sends WUSDC + `value: 0` → adapter reverts (`msg.value != amountIn`, `AchV4Adapter` L141). The whole tx reverts (the WUSDC wrap rolls back), so this is a clean **DoS** — no fund loss, but native V4 routing is simply broken.
- **Native-out:** the router measures a WUSDC `balanceOf` delta (L232/L241) while the adapter actually delivers raw native to the router → `out = 0`, `grossOut` undercounts the V4 leg by its full amount.
  - With a sane `amountOutMin > 0` (single V4 leg): `netOut = 0 < amountOutMin` → `require` at L253 **reverts** and rolls back → **DoS**, no loss.
  - **Fund-loss tail:** only when the swap is *not* reverted by the slippage check — i.e. `amountOutMin == 0`, or a multi-leg native-out route whose correctly-counted legs already clear `amountOutMin`. Then the V4 leg's native sits in the router outside `nativeRemaining`, lost to the user (and capturable by the next native-out swap's `address(this).balance` measurement). A frontend that derives `amountOutMin` from the full quote makes this tail unlikely; a 0/low `amountOutMin` makes it real.

**Net:** the realistic impact of a metadata mismatch is a **silent break of native V4 routing (DoS)**, with conditional fund-loss in the low/zero-`amountOutMin` edge. Either way it is a serious correctness break with no on-chain guard.

**Status in this repo:** the *production* `scripts/deploy.js` uses `addAdapterWithMetadata(...,3,...)` and `scripts/smoke.js` asserts `protocol == 1/2/3`, so the live config is currently correct. The risk is that **nothing on-chain enforces this invariant** — a single bad `setAdapterMetadata` call (or using the Foundry `Deploy.s.sol`, see L-03) silently corrupts native routing. The deployed config *does* include a native pool (`currency0 = address(0)`), so this path is live.

**Fix**
- Make the protocol type an **immutable property of the adapter** rather than mutable metadata: add `function protocolId() external pure returns (uint8)` to `IAdapter`, have each adapter return its own (V2=1/V3=2/V4=3), and have the router read that instead of `adapterMetadata`. This removes the human-error surface entirely.
- If metadata must stay mutable, validate on `setAdapterMetadata`/`addAdapterWithMetadata` (e.g. cross-check the adapter reports the same protocol), and add an invariant test that every adapter's `protocol` matches its real type.

---

### H-04 — WITHDRAWN / CORRECTED (Informational): Arc native-USDC `0x3600` ↔ native `×1e12` scaling is **correct**
**Severity:** Informational (this finding was originally rated High in error — see correction note)
**File:** `achswap-agg/src/AchSwapGasless.sol`
**Lines:** `USDC_NATIVE = 0x3600…0000` + `USDC_SCALE = 1e12` (L210–211), `_scaleNativeUsdc` (L958–960), `_pullNativeUsdc` (L962–973), `_pullViaPermit2` native-balance branch (L920–943), `_wrapNativeUsdc` (L975–979)

**Correction note (2026-06-24).** The original write-up claimed the `×1e12` scaling was unverified and contradicted `RWAVault`. That was **wrong** and based on a misunderstanding of Arc's native-asset model. There is **no bug here and no contradiction.**

**How Arc actually works (confirmed by the team).** On Arc, the gas token *is* USDC, and a single underlying balance is exposed in two representations:
- **Native** — accessed via normal EVM calls / `msg.value`, **18 decimals** (this is what `RWAVault` uses).
- **ERC-20 at `0x3600…0000`** — **6 decimals**, used for payment rails and (critically) for Permit2 gasless flows.

Both are the *same* asset; transferring one moves the same underlying balance. Therefore:
- Pulling `amount` (6-dec) of `0x3600` through Permit2 and observing the contract's **native** balance rise by `amount × 1e12` (18-dec) is exactly correct — `USDC_SCALE = 1e12` encodes the 6→18 representation gap.
- `_pullNativeUsdc` measuring the native-balance delta after an ERC-20 Permit2 transfer is valid precisely because the two representations share one balance.
- `RWAVault` treating `msg.value` as 18-dec USDC is also correct.

This dual representation is what makes a **gasless swap of the actual gas token** possible (Permit2 needs an ERC-20 handle; `0x3600` provides one for an asset that is otherwise the native token) — a genuinely novel capability, not a mismatch.

**Optional hardening (Informational only — not a vulnerability)**
- Add a deploy-time / constructor assertion documenting the assumption, e.g. `require(IERC20Metadata(WUSDC).decimals() == 18)`, and a comment explaining that `USDC_SCALE = 1e12` is Arc's 6-dec(`0x3600`)→18-dec(native) gap. This is purely for readability and to guard against deploying on a chain without this representation.
- Keep an end-to-end fork test of the `USDC_NATIVE` path (good practice for any novel mechanism), but no code change is required.

---

### H-05 — Gasless legacy paths let a trusted relayer pick the route and output token
**Severity:** High if ever enabled (mitigated: disabled by default + trusted-only)
**File:** `achswap-agg/src/AchSwapGasless.sol`
**Lines:** `execute` (L421–445), `executeSplit` (L447–481), `onlyLegacyRelayer` (L270–274), self-described caveat (L419–420)

**What happens**
In `execute`/`executeSplit`, the user only authorizes a **Permit2 token pull** of `totalAmountIn` of `tokenIn`. The **route** (`segment.params`, the per-leg `amountOutMin`, and even the output token via `_getTokenOut`) all come from the **relayer's calldata**, not from anything the user signed. The code itself admits: *"Permit2 alone does not bind route bytes; enable only for a trusted relayer path."*

**Why it is a risk**
A malicious or compromised trusted relayer can pull the user's tokens, route them through a pool it controls, set `amountOutMin ≈ 0`, sandwich the swap, and deliver dust to the user — extracting almost the full input. Output goes to `user`, so it is "griefing-with-value-extraction" rather than outright theft to the relayer's address, but the user's value is still lost.

It is gated behind `legacyDirectEnabled` (off by default) and `trustedRelayers[msg.sender]`, so this is only live if the team turns it on.

**Amplifier (verified):** `_pullViaPermit2` (L924–926) has an empty-signature branch that falls back to Permit2 **allowance** transfer (`PERMIT2.transferFrom`). In the legacy paths there is no user request signature at all, so a trusted relayer can move tokens from *any* user who merely holds a standing Permit2 allowance to this contract, with **zero per-transaction user consent**, and route them at a relayer-chosen `amountOutMin`. This makes "trusted relayer" a very strong trust assumption.

**Fix**
- Prefer to delete `execute`/`executeSplit` and route everything through the signed paths (`executeSigned`/`executeAggregator`), where `amountOutMin`, route hash, and recipient are part of the EIP-712 payload.
- If retained, bind the route to a user signature (hash the segments into the signed message), or keep it permanently disabled in production and document it as relayer-trusted.

---

## 4. Medium severity

### M-01 — No effective swap deadline anywhere; `block.timestamp` is passed as the deadline
**Severity:** Medium
**Files:** `AchV2Adapter.sol` L137, `AchV3Adapter.sol` L173/187/192, `AchSwapAdapter_v2.sol` L332/344/352, `AchV4Adapter` (no deadline at all)

**What happens**
Every adapter passes `block.timestamp` as the underlying router's `deadline`, which by definition never expires. The only protection against a stale execution is the router-level `amountOutMin`.

**Why it is a risk**
A transaction can sit in the mempool and be executed much later. `amountOutMin` does bound the *price*, so this is not catastrophic, but a user-supplied deadline is standard and cheap defense-in-depth; without it a validator can hold and execute the tx at the worst allowed price within the slippage band.

**Fix**
Plumb a real `deadline` from the user/signed request down to the adapters and enforce `require(block.timestamp <= deadline)` at the router entry (`AchExecutionRouter.swap` / `_doSwap`). `AchSwapGasless` and `AchSwapV4Router` already enforce a deadline — make the aggregator consistent.

---

### M-02 — Partial fills strand input; `AchSwapV4Router` native refund goes to `msg.sender` (the relayer), not the end user
**Severity:** Medium
**Files:** `AchV4Adapter.sol` `unlockCallback` settle (L192–203), `v4/src/AchSwapV4Router.sol` `exactInputSingle` refund (L186–188), `AchSwapGasless` V4 paths (`executeV4` L387–417, `_executeSignedV4` L628–663)

**What happens**
- `AchV4Adapter` settles only the consumed `amtIn` to the PoolManager. For an exact-input swap that hits its price limit and consumes < `amountIn`, the leftover tokenIn (or native) stays in the adapter with **no recovery function** → stranded.
- `AchSwapV4Router.exactInputSingle` refunds unused native to `msg.sender`. When the caller is `AchSwapGasless`, the refund lands in the **gasless contract**, and neither `executeV4` nor `_executeSignedV4` forwards it to the user → it sits until `rescueETH` (owner).

**Why it is a risk**
Real, if small, fund loss/misdirection on partial fills. Because the adapters use extreme `sqrtPriceLimitX96` bounds, partial fills are uncommon but possible in thin pools.

**Fix**
- In `AchV4Adapter`, refund any unconsumed input back to `recipient`/router after settlement (or forbid partial fills by requiring `amtIn == amountIn`).
- In `AchSwapGasless` V4 paths, after calling the V4 router, sweep any native/ token refund to the user (or have the V4 router refund to a passed-in `refundTo` rather than `msg.sender`).

---

### M-03 — `AchV4Adapter` decodes the quote via `reason.length == 32`; a registered hook can spoof it
**Severity:** Medium (griefing/DoS; owner controls pool registration)
**File:** `achswap-agg/src/AchV4Adapter.sol` `_quotePool` (L222–231), revert in `unlockCallback` (L186–190)

**What happens**
The quote "revert trick" encodes `abi.encode(amtOut)` (exactly 32 bytes) and the caller treats *any* 32-byte revert as a valid quote. A malicious hook attached to a registered pool can `revert` with arbitrary 32 bytes and impersonate a quote result.

**Why it is a risk**
A spoofed-high quote skews routing/`amountOutMin` derivation. It cannot make the user *receive* less than their real `amountOutMin` (the execution router measures actual balance deltas and enforces slippage), so the impact is failed transactions / route griefing rather than theft — and pools are owner-registered. Still, the sibling `AchSwapV4Router.quoteExactInputSingle` already uses the stronger `length == 68 && selector == QuoteResult.selector` check (L231); `AchV4Adapter` should match it.

**Fix**
Encode the quote as a typed custom error with a selector (e.g. `error QuoteResult(uint256 amountOut)`) and validate both length **and** selector before decoding, exactly as `AchSwapV4Router` does.

---

### M-04 — `AchSwapAdapter_v2` uses unchecked ERC20 calls and delivers its entire balance to the recipient
**Severity:** Medium
**File:** `Rwa+ADPOTOR/AchSwapAdapter_v2.sol`
**Lines:** raw `transferFrom` (L181), raw `transfer` of full balance (L206), raw `approve` (L330/334/339/355), full-balance native unwrap (L201–203)

**What happens**
This standalone/legacy adapter (note: stored as `.txt`, separate from the `achswap-agg` adapters) calls `IERC20.transferFrom/transfer/approve` **without checking return values** and **without SafeERC20**, and on output it sends `IERC20(_out).balanceOf(address(this))` — its *entire* balance — to the recipient.

**Why it is a risk**
- Non-standard tokens that return `false` instead of reverting can desync accounting; tokens needing `approve(0)` before re-approve can break.
- "Send full balance" means any tokens previously stranded in the adapter are paid to whoever swaps next (or can be deliberately swept by a tiny swap front-run). No direct theft of an in-flight user's funds, but it is a leftover-capture / accounting hazard, and `totalOut` (sum of router return values) can diverge from the amount actually delivered, so the `amountOutMin` check is on a different quantity than the payout.

**Fix**
If this contract is still used: switch to SafeERC20/SafeTransferLib, check every return value, and deliver a measured `out` amount (before/after delta) rather than the whole balance. If it is dead/legacy, delete it so auditors do not flag it.

---

### M-05 — Centralization: trusted router can credit arbitrary vault balances; single-step ownership on aggregator contracts
**Severity:** Medium (trust)
**Files:** `AchVault.sol` (`credit` `onlyRouter` L48–53, `setRouter` L34–38), `AchQuoteEngine.sol` (`setRouter` L161–165, `transferOwnership` L167–170), `AchExecutionRouter.sol` (`transferOwnership` L72–76, `pause`)

**What happens**
- `AchVault.credit` is `onlyRouter` and simply increments `feeBalance` for any account/token. Whoever is `router` can credit arbitrary balances; the vault relies on the router to have actually transferred the tokens first (see L-07).
- `setRouter` on both the vault and quote engine can be repointed by the owner at any time to an arbitrary address.
- Ownership transfer in the aggregator contracts is single-step (`owner = newOwner` immediately), unlike the RWA contracts which use a safer two-step `transferOwnership`/`acceptOwnership`.

**Why it is a risk**
A compromised owner can repoint `router` to a malicious contract and drain accumulated vault fees, or set itself up to mis-credit. Single-step ownership risks an accidental transfer to a wrong/dead address bricking admin.

**Fix**
- Make `router` set-once (like RWAOracle's `setVault`) or behind a timelock.
- Adopt two-step ownership (`pendingOwner`/`acceptOwnership`) across all aggregator contracts for consistency with the RWA side.
- Consider a timelock/multisig for `owner`.

---

### M-06 — `SafeTransferLib` treats a call to a code-less address as success
**Severity:** Medium (defense-in-depth)
**File:** `achswap-agg/src/libraries/SafeTransferLib.sol` L9–28

**What happens**
`safeTransfer`/`safeTransferFrom`/`safeApprove` accept the call as successful when `success == true` and `data.length == 0`. A low-level `call` to an address **with no code** returns `success = true` and empty data, so a transfer to a non-contract "succeeds" silently.

**Why it is a risk**
If a token address is ever wrong/self-destructed, transfers no-op silently instead of reverting. In the current flows this is largely masked because the router immediately reads `balanceOf` (which reverts on a code-less address), but relying on that is fragile.

**Fix**
Add an `extcodesize > 0` (or `address.code.length > 0`) check in the library, as Solmate/OZ `SafeERC20` do, and revert if the token has no code.

---

### M-07 — RWAVault: all pairs share one global reserve (cross-pair contamination)
**Severity:** Medium
**File:** `Rwa+ADPOTOR/RWAVault.sol` `redeem` (L245, L254–258), `pairReserve` accounting

**What happens**
Solvency is gated only by the global `totalReserve` (`require(netOut <= totalReserve)`), while `pairReserve[pairId]` is best-effort accounting that is silently zero-clamped (`if (pairReserve >= netOut) pairReserve -= netOut; else pairReserve = 0;`). One pair can redeem against the reserve contributed by another pair.

**Why it is a risk**
A pump/insolvency on a single thin pair (H-01/H-02) drains the **shared** reserve and harms holders of *every* other pair, not just the affected one.

**Fix**
Either enforce per-pair solvency (`require(netOut <= pairReserve[pairId])`) so pairs are isolated, or explicitly document and accept the shared-reserve model and bound exposure per pair.

---

## 5. Low / Informational

### L-01 — Dead referrer fee logic in `AchExecutionRouter`
`REF_FEE_BPS = 0` (L43), so `refFee` is always 0 (L248–250) and the entire `referrer` branch (L266–273) is unreachable. Either remove it or make the referrer share a real, owner-settable parameter. As written it misleads integrators into thinking referrers earn fees.

### L-02 — Mock contracts under `src/`
`achswap-agg/src/mocks/*` (`MockPermit2`, `MockPoolManager`, `MockDexRouters`, `MockERC20`, …) are test doubles but live under `src/`. **Confirmed not imported by production contracts**, but they will be compiled and could be deployed by a careless script. Move them to `test/` (or a `mocks/` excluded from the deploy pipeline) so they cannot be shipped.

### L-03 — Foundry `Deploy.s.sol` profile limitations (historical finding)
Historical note: this finding described an older constructor. The current router takes `(quoteEngine, vault, feeController)` and the V4 adapter takes `(poolManager)`. `Deploy.s.sol` sets the fee controller, liquidity domains, metadata, and adapter executors, but intentionally supports only one shared 1:1 WUSDC and omits gasless. Use `scripts/deploy.js` for model-specific adapters, `arc-native`, different per-router wrappers, deployment proofs, and gasless.

### L-04 — Two independent V4 integrations
The aggregator swaps V4 through `AchV4Adapter` (its own `IUnlockCallback`, talking to `PoolManager` directly), while `AchSwapGasless` swaps V4 through `v4/src/AchSwapV4Router`. Two separate codepaths implementing the same primitive doubles the audit surface and the chance of divergent bugs (e.g. the quote-decode robustness difference in M-03). Consider consolidating on one.

### L-05 — Oracle first-price and deviation configurability
`AchRWAOracle`: the **first** price write (`p.price == 0`) skips the deviation check entirely (`_submitPrice` L354, `submitPriceBatch` L335) — the initial price is unbounded. And `maxDeviation` is configurable up to 100%. Set sane per-pair caps and consider sanity-bounding the initial price. (Closely related to H-02.)

### L-06 — Floating / mixed pragmas
Aggregator + RWA use `^0.8.24` / `^0.8.20`; the custom V4 contracts use `0.8.26`. Pin a single exact compiler version for production builds to make audits and bytecode reproducible.

### L-07 — `AchVault.credit` is accounting-only
`credit` increments `feeBalance` and (for native) checks `msg.value == amount`, but for ERC20 fees it trusts that the router already did `tokenOut.safeTransfer(vault, protoFee)` immediately before (`AchExecutionRouter` L262–263). This is correct in the current router, but the coupling is implicit. Document the invariant, or have `credit` measure a `balanceOf` delta for ERC20 to self-verify.

---

## 6. What I checked and believe is SAFE (so the auditor/AI does not chase ghosts)

These were examined and found **not** to be vulnerabilities, to reduce false positives:

- **`AchExecutionRouter` output accounting.** All gross/output amounts use before/after `balanceOf` (or native balance) deltas, so token donations/leftovers do **not** corrupt a swap, and the router cannot over-send (it pays out exactly the measured `grossOut`). The adapter return values are intentionally ignored. Correct in normal, correctly-configured flows.
- **Reentrancy.** `AchExecutionRouter.swap/batchSwap`, `AchVault.claimFees`, `RWAVault.buy/redeem`, and `AchSwapGasless.*` are `nonReentrant` and follow checks-effects-interactions (state/burn before the external native `call`). `unlockCallback` in both V4 routers is gated by `msg.sender == manager`, and PoolManager's own lock prevents nested unlocks.
- **Permit2 replay.** `AchSwapGasless` consumes `usedNonces[user][nonce]` before executing, binds `permitNonce`/`permitDeadline` + `keccak256(routeData/data)` into the EIP-712 hash, and uses OZ `ECDSA.recover` (rejects malleable `s` and the zero address). Signed paths bind `amountOutMin`/recipient.
- **`RWASynth`.** Minimal ERC20, mint/burn correctly `onlyVault`, standard allowance handling (infinite-allowance shortcut included). No issues found.
- **V4 position isolation.** `AchSwapV4Router` namespaces liquidity positions by `keccak256(payer, salt)`, so a caller cannot remove another user's liquidity.
- **`sourceMask` shift.** `1 << adapterIdx` with `adapterIdx` a `uint8` (≤ 255) cannot overflow the 256-bit word; the `swap` (no-mask) path uses `type(uint256).max`. Fine.
- **Canonical `v4-core`.** Working tree matches upstream `Uniswap/v4-core` (only `.env` + added `AchSwap*` files differ); not re-audited by design.

---

## 7. Re-check / anti-hallucination notes (read before acting)

I re-verified the load-bearing claims against the exact source.

1. **H-04 (native-USDC decimals/scale) — RESOLVED, was a false positive.** The original High rating was a mistake: it assumed the `0x3600`/native `×1e12` scaling contradicted `RWAVault`. The team confirmed Arc exposes one USDC balance as both native (18-dec) and the `0x3600` ERC-20 (6-dec); the scaling is **correct** and there is no contradiction. No fix required (optional deploy-time assertion only). See the corrected H-04 above. Lesson for the next reviewer: chain-specific native-asset models can look like decimal bugs — confirm the chain's representation before rating.
2. **H-03 (metadata).** The *contract* logic is confirmed to depend on `protocol == 3`; the *current production deployment is configured correctly* (`scripts/deploy.js` + `scripts/smoke.js`). The finding is "no on-chain invariant enforces it," not "it is currently broken." Frame it that way for the auditors.

Everything else (constructor arity in `Deploy.s.sol`, dead referrer fee, deadline = `block.timestamp`, unchecked ERC20 in `AchSwapAdapter_v2`, SafeTransferLib code-less-address behavior, oracle deviation/interval, uncollateralized vault math, V4 partial-fill stranding, quote-decode length check) was confirmed directly in the cited lines.

---

## 8. Suggested fix order (highest audit value first)
1. **H-03** — make protocol type immutable on the adapter (cheap, removes a fund-loss footgun, easy to test).
2. **H-01 / H-02 / M-07 / L-05** — decide and document the RWA collateralization + oracle trust model; add caps/intervals/quorum.
3. *(H-04 withdrawn — no action needed; optional deploy-time decimals assertion + fork test for the `0x3600` path as hygiene.)*
4. **H-05 / L-03 / L-02** — keep legacy relayer paths deleted, keep the Forge deployer explicitly wrapped-only, and avoid deploying test mocks.
5. **M-01, M-02, M-03, M-04, M-05, M-06** — defense-in-depth: real deadlines, partial-fill refunds, selector-checked quotes, SafeERC20 everywhere, two-step ownership / set-once router, code-size check.
6. **L-01, L-04, L-06, L-07** — cleanup and consistency.
