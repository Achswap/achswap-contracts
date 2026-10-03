# AchSwap contracts — context

Current state as of 2026-10-01. Addresses: [`MAINNET_CONTRACTS.md`](MAINNET_CONTRACTS.md). History
before this release: `achswap-agg/archive/docs/CONTEXT-2026-09.md`.

## What is live

| System | Contracts | Where |
| --- | --- | --- |
| AchSwap DEX | V2 fork (factory, router), V3 fork (factory, router, quoter, position manager, TickLens, migrator) | `achswap-dex/`, `v2/`, `v3/` |
| Aggregator | AchRouteExecutor + 5 adapters (native USDC alias, V2 pairs, V3/Slipstream pools, V4 pools, Lunya pools) | `achswap-agg/src/`, `achswap-agg/docs/aggregator.md` |
| Gasless | AchSponsoredExecutorV3 (targets: KyberSwap, LI.FI, AchRouteExecutor) | `achswap-agg/src/AchSponsoredExecutorV3.sol`, `achswap-agg/docs/sponsored-executor-v3.md` |
| Periphery | AchArcNativeUsdcAdapter (liquidity with native USDC) | `achswap-agg/src/periphery/` |

The aggregator pays its 0.25% fee on every swap directly to the treasury Safe
`0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0`. There is no fee vault.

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
- 2026-10-03, not on chain yet (each needs the owner key; the order is in the app's `DEPLOY.md`
  section G):
  - adapter 6, `AchVirtualsBondingAdapter`, for Virtuals launch curves: fork-tested, deployed and
    scheduled by `scripts/deploy-virtuals-adapter.js`;
  - RETIRE: `configure-aggregator.js` `STEP=RETIRE`, which can now be rehearsed on a fork;
  - ownership of the executor, the V4 adapter and the gasless executor to the treasury Safe:
    `scripts/transfer-ownership-to-safe.js`.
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
