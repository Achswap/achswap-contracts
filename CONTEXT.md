# AchSwap contracts — context

## 2026-12-14: Arc V3, Zero-Approval Gasless V5, and Base 23-Adapter Executor (`feat/base`)

All internal multi-pass contract and application security audit fixes (Batches 1–14 plus Gasless V5 contract/relayer hardening) are complete.

- **Arc Mainnet (`5042`) — `AchRouteExecutorV3`** (`0xC78789b1c32DF7Dc2d92CE5795777AC5F3E0c1Cb`, block `35529169`) with 6 consolidated V3 adapters (IDs `2, 3, 4, 5, 6, 8`) in `achswap-agg/src/v3/` (`DeployArcV3.s.sol`, manifest `achswap-agg/deployments/arcMainnet-route-executor-v3.json`).
  - Safe `0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0` is `onlyOwner`; restricted containment operator `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11` can schedule/cancel adapter upgrades and trigger emergency pause (pause-only / V4 deny-only), while only the Safe activates upgrades after the timelock and unpauses.
  - `feeConfig()` is `0` bps on regular swaps today.
- **Arc Mainnet (`5042`) — `AchSponsoredExecutorV5`** (`0xc71698D0992749315BE73D23F23F1876A3997643`, atomic single-tx deploy `0x71200cdb15366c59fd07a6783a6839400aaa552f19bd6d877d92286cf0c1be5d`, block `36202636`, manifest `achswap-agg/deployments/arcMainnet-sponsored-executor-v5.json`).
  - Truly zero-approval-transaction gasless swaps for standard EOAs via `executeWithPermit` (EIP-2612 permit for exact `amountIn` + EIP-712 `SponsoredSwapOrder` signature, with optional Permit2 fallback for non-permit tokens). Zero standing token allowance and `$0.00` user gas.
  - Hardened against permit front-running (try/catch permit + exact-amount allowance check), approval-residue / arbitrary-call drains (allowlisted swap targets + spenders, selector-validated calls, post-swap approval reset to `0`, EIP-712 target & `callDataHash` binding, `nonReentrant`), and Safe ownership from block 0 (`owner() == 0x0dbd…BCf0`).
  - Verified with 16/16 Foundry tests (`AchSponsoredExecutorV5.t.sol` + `AchSponsoredExecutorV5Fork.t.sol`) and 26/26 live Arc Mainnet read-only proofs across USDC (`0x3600`), EURC, and cirBTC.
- **Base Mainnet (`8453`) — `AchRouteExecutorBase`** (`0x57F8C5C1950E70162778EE9643A9455D830407e1`, deployed across blocks `69149018–69149315`, manifest `base/deployments/baseMainnet-route-executor.json`) in its isolated `base/` Foundry workspace.
  - 23 active protocol adapters (`1–23`, covering 88 indexed Base DEX sources), `0` bps regular swap fee, Safe `0x0dbd…BCf0` as `onlyOwner`, containment operator `0x5820…DC11`, completely isolated from `achswap-agg/`.
- **Roadmap:**
  - **Next upcoming:** Base Mainnet Agent Wallet (Automatic mode) integration.
  - **On hold:** Base Mainnet Developer Portal & Developer API expansion (long onboarding process pending full access across all Base pools; Arc Mainnet Developer API/Portal remain live).

## 2026-11-07: Infinity CL adapter 8 work

The maintainer authorized building, testing, deploying and registering an Infinity
CL adapter on the current executor. Implementation and limits are documented in
[`achswap-agg/docs/infinity-cl-adapter.md`](achswap-agg/docs/infinity-cl-adapter.md).
The manager/vault come from Kyber's observed Arc Infinity source, not the empty
published Pancake V2/V3 factory addresses. Tests distinguish the local fork's USDC
fixtures from real-Arc read-only simulations using the actual native precompiles.
Live transaction identities and registry status belong only in the deployment
record after they are observed. A pending registration must not be called active;
the existing two-day delay and separate application-routing release remain required.

Observed release: adapter **8** deployed at
`0xFD12643beFdaec51f98A35fdf95920F63175b42D`, creation transaction
`0xd5671aeeb8e4dd4cb4ee19fd423b7d2dd182d79c10110ff96944ae336b719f80`.
Scheduled by `0x7ce808f51cf67152d1a15b67662b32af3184013852a881be2d04b5bf70799889`;
earliest activation is **10 November 2026 00:03:54 Asia/Dhaka**. It is not active.
Full suite: 144 passing; the separate local real-manager fork test and public Arc
native-USDC round trips passed. A further public simulation used the deployed
adapter's actual code without overriding it. Read-only smoke checks confirmed
both receipts, exact runtime, early-activation rejection and unchanged adapters 2–7.
Public source publication was explicitly approved. ArcScan now reports **Source
Code Verified — Exact Match** for the deployed address. Only the exact adapter and
three imported dependencies were submitted; their restricted compiler input
reproduces the original creation/runtime bytecode. No key was saved or published.
Fresh Arc reads at block 30,051,429 still find no code at the six published Pancake
V2/V3 factory variants. Infinity is a distinct protocol, not a V2/V3 deployment.

Current state as of 2026-10-20. Addresses: [`MAINNET_CONTRACTS.md`](MAINNET_CONTRACTS.md). History
before this release: `achswap-agg/archive/docs/CONTEXT-2026-09.md`.

## What is live

| System | Contracts | Where |
| --- | --- | --- |
| AchSwap DEX | V2 fork (factory, router), V3 fork (factory, router, quoter, position manager, TickLens, migrator) | `achswap-dex/`, `v2/`, `v3/` |
| Aggregator | AchRouteExecutorV2 + 5 adapters (V2 pairs, V3/Slipstream pools, V4 pools, Lunya pools, Virtuals curves) | `achswap-agg/src/v2/`, `achswap-agg/docs/aggregator.md` |
| Gasless | AchSponsoredExecutorV3 (targets: KyberSwap, LI.FI, AchRouteExecutorV2, AchRouteExecutor until removed) | `achswap-agg/src/AchSponsoredExecutorV3.sol`, `achswap-agg/docs/sponsored-executor-v3.md` |
| Periphery | AchArcNativeUsdcAdapter (liquidity with native USDC) | `achswap-agg/src/periphery/` |

The aggregator pays its 0.25% fee on every swap directly to the treasury Safe
`0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0`. There is no fee vault.

## 2026-10-20: AchRouteExecutorV2

- AchRouteExecutorV2 `0xF69036De0e32566CfF7C79c29229D441cdE3e48E` and adapters 2-6 (`achswap-agg/src/v2/`) replace
  AchRouteExecutor and its adapters: the same sources, fee, limits, administration and `Executed` event, ~22% less gas
  on the same routes with identical output (`achswap-agg/reports/gas/route-executor-v2-before-after.md`). Registered
  before activation (no two-day wait). Deploy: `achswap-agg/scripts/deploy-route-executor-v2.js`, record
  `achswap-agg/deployments/arcMainnet-route-executor-v2.json`; design: `achswap-agg/docs/aggregator.md`.
- What changed: adapters pay pools through the executor (`pay`: only the running adapter, its step's token, all of
  it), each output is measured once, native USDC is the 0x3600 balance (no alias adapter or step), the route is packed
  calldata, and an ERC20 input is pulled per branch (ARGUS taxes a transfer into its 1% V3 pool out of the sender's
  surplus balance; per-branch pulls leave none).
- The gasless executor allows it as target and spender (`manage-sponsored-executor.js`, immediate). AchRouteExecutor
  stays unpaused until nothing uses it, then it is paused and removed from the gasless lists.
- Ownership stays with the deployer key `0x5820…DC11`.

## Release 2026-10: clean aggregator

- One executor, five adapters, all active from deployment (registered before activation), source
  verified, bytecode reproducible from `achswap-agg` (`scripts/check-aggregator-bytecode.js`).
- Replaces the aggregator v3 stack (quote engine, execution router, fee controller, fee vault,
  exact-output quoter, multi-hop router and their adapters) and the first route executor with its
  router-based adapters. Those are retired: sources, tests and scripts are in `achswap-agg/archive/`.
- The gasless executor was not redeployed; it now also targets the new executor. Removing the old
  targets and pausing the old swap contracts is the `STEP=RETIRE` run of
  `achswap-agg/scripts/configure-aggregator.js`, done once the application runs on this release.
- Security review: `achswap-agg/reports/security-review/SECURITY-REVIEW-2026-10.md`.
- 2026-10-03 (the app's `DEPLOY.md` section G):
  - adapter 6, `AchVirtualsBondingAdapter` (`0x416660F95772Eb502E1B3E18025477EAF551c106`), for Virtuals
    launch curves: deployed, scheduled, and activated 2026-10-05 (`activateAdapter(6)` tx
    `0x852e0d5a1526a2471bdccda6d62966d9955983327b42365ebc3fbfdd0e6c9780`, block 24349221). The app
    already lists it; its router routes Virtuals from this activation;
  - RETIRE done: the old route executor, aggregator v3's execution router and both earlier gasless
    executors are paused, and the first two are no longer gasless targets;
  - ownership stays with the deployer key `0x5820…DC11` for now (team decision: more adapters are
    coming, and each schedule would otherwise be a Safe transaction). `scripts/transfer-ownership-to-safe.js`
    moves it when that changes.
- The application (off-chain router, quote API, frontend) lives in the `achswapv3-sponsored`
  repository; routes come from its indexed router and every quote is simulated on chain before it
  is shown.

## Arc currency behaviour

- The gas currency is USDC with 18-decimal units. The ERC-20 interface
  `0x3600000000000000000000000000000000000000` (6 decimals) reads and moves the **same balance**;
  1 unit of the ERC-20 is 10¹² native units. There is no wrapper.
- Every Uniswap and AchSwap router on Arc is deployed with `WETH9 = UnsupportedProtocol`
  (`0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f`), which reverts on every call, so no `*ETH*` router
  entry point works; pools and routers use the `0x3600` interface.
- The aggregator accepts USDC as `msg.value` and converts it with its alias adapter (id 1), so a
  USDC swap needs no approval. The gasless executor encodes USDC output as `address(0)` and
  measures it in native units.

## AchSwap DEX notes

- V3 fee tiers: 100, 500, 3000, 10000 (and 100000 where enabled). The fork ships the legacy
  deadline-bearing `SwapRouter`, not `SwapRouter02`.
- The position manager has no token descriptor (`tokenURI` is unavailable; everything else works).
- CREATE2 init code hashes (regenerated because the contracts were renamed):
  V2 `AchSwapV2Library.pairFor` `0x52bc3a9ede21654ca0b4595b6a2a4d0a825464a29dd5ec4a065bed4d6a82a5b0`,
  V3 `PoolAddress.POOL_INIT_CODE_HASH` `0x86a79abdb3735ffdb1ded2e8eb23e704e9d72d535c11d5462cafaa7cb269cc85`.
  `achswap-dex/scripts/init-code-hash.js` recomputes them; `achswap-dex/scripts/verify-create2.js`
  proves the deployed factories agree. Rerun both after any change to fork sources or compiler
  settings.

## Working in this repository

- `achswap-agg/`: Hardhat project for the aggregator, gasless executor and periphery. `src/` holds
  live contracts only (plus test mocks in `src/mocks` and `src/execution/test`); `archive/` holds
  retired ones and is not compiled.
- `npx hardhat test` in `achswap-agg` runs the live suite. Deployment and admin scripts default to
  dry runs and need `LIVE=YES` to broadcast.
- Keys come from the environment (`PRIVATE_KEY`, `ETHERSCAN_API_KEY`); never commit `.env` files.
