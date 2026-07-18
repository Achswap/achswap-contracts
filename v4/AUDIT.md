# AchSwap V4 Router Audit Notes

Date: 2026-06-05

Scope:
- `src/AchSwapV4Router.sol`
- `src/AchSwapV4Hook.sol`
- Frontend V4 LP/swap integration contract assumptions

## Fixes Applied

- Removed production/demo dependency on temporary ACHA/ACHB test tokens.
- Removed `AchSwapTestToken.sol`, demo token deployment script, and demo setup script.
- Replaced fixed demo-pair routing with arbitrary V4 `PoolKey` support in the frontend.
- Added amount-based liquidity entrypoint: `addLiquidityFromAmounts`.
- Added on-chain quote simulation: `quoteExactInputSingle`.
- Added pool initialization through router: `initializePool`.
- Added payer-derived salts for router-owned liquidity positions.
- Added explicit pool-key and tick-range validation across router entrypoints.
- Added safe low-level ERC20 `transferFrom` settlement for standard and no-return tokens.
- Added frontend hook-address permission-bit validation and tick-spacing bounds.
- Added V4 remove-liquidity router entrypoint with min-output checks.
- Added frontend V4 remove-liquidity flow for app-tracked V4 pools.
- Added manual V4 pool-key import fallback for positions created outside the current browser storage.

## Automated Coverage

Run with:

```bash
npm test
```

Covered cases:
- Multiple ERC20 pairs.
- Zero-hook pools.
- Two distinct CREATE2-deployed swap hooks with valid V4 permission bits.
- Pool initialization.
- Amount-based liquidity adds.
- Quote and swap in both directions.
- Invalid unordered pool keys.
- Add-liquidity before initialization.
- Expired deadlines.
- Impossible slippage.
- Payer-derived salt isolation for router-owned positions.
- V4 position liquidity discovery and removal.
- ERC20s that do not return bool from `transferFrom`.

## Remaining Risks

- This is not a third-party formal audit.
- Each production custom hook must be audited independently; hooks can change swap/liquidity behavior or revert.
- Frontend V4 pool discovery currently remembers pools created/used in the app and supports manual pool-key import; production-wide discovery should use an indexer/subgraph/event service.
- Mainnet deployment should include source verification, monitoring, and an incident rollback plan.
