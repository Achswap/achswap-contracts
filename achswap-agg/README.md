# AchSwap aggregator — exact-output quoting extension

## V3 pool quote isolation — 2026-09-15

All V3 variants have now been upgraded. Old registry slots **1/4/5/6 are inactive**; they cannot be removed from the append-only registry. Historical source addresses are not eligible for new frontend routes.

| Active slot | Source / preserved model | Adapter |
| --- | --- | --- |
| 7 | Uniswap — Router02 / QuoterV2 | `0x0b5e9c5c603b310563AD6f91A2817f49148221fe` |
| 8 | AchSwap — legacy router / QuoterV2 | `0x121091C3748AD9e14d8d60c69e8943fE7d1f27Fd` |
| 9 | Synthra — Router02 / QuoterV2 | `0x573d00726A0d1308fEf99d330acC6152a17B1a11` |
| 10 | UnitFlow — legacy router / legacy quoter | `0x93379541341480be03aE3E180B33cbF80E3453C3` |

The three additional deployments preserve settings, executor, native conversion and liquidity domains. Proof files are `deployments/arcMainnet-{achswap_v3,synthra_v3,unitflow_v3}-v3-quote-gas-upgrade.json`. Re-run read-only live before/after quotes, native scaling, deployment bytecode and native-input execution simulation with `npx hardhat run scripts/check-upgraded-v3-sources.js --network arcMainnet --no-compile`. Fixtures use existing small seeded pools; they are not production routing exceptions. Full contract suite: **120 passing, 3 pending fork tests**, including adversarial gas-burning/zero-output tests for all five base/native/quoter variants. Explorer source verification for replacement adapters remains pending.

Primary Uniswap V3 source upgraded to `0x0b5e9c5c603b310563AD6f91A2817f49148221fe`, registry slot **7**, mask **128**. Previous slot 1 is inactive. The replacement preserves factory, router, quoter, native scaling, fee tiers, split percentages, intermediate tokens, maximum hops, executor and liquidity domain. See `deployments/arcMainnet-v3-quote-gas-upgrade.json` for deployment/registration/deactivation transactions. Core contracts are unchanged.

Diagnosis: USDC -> TOLLY failed inside the old adapter's unbounded V3 pool simulations. Other fee tiers for that pair had zero active liquidity; their buy-direction tick scans exhausted the aggregate call gas before the healthy 1% pool could be returned. Individual calls to the healthy pool succeeded. This was reproduced directly on chain, independent of the frontend.

`AchV3Adapter` now bounds single-pool quoter calls to 500,000 gas and path calls to 1,500,000, including the legacy-quoter variants. Failed simulations can no longer consume the entire search call. Fee spreads require both slices to produce a quote. These rules apply to every token, including pools whose liquidity begins outside the current price range; zero active liquidity is not blindly treated as no pool. Routes exceeding the quote budget are excluded, so extremely expensive tick-crossing routes can remain unavailable.

Validated: 118 contract tests passed (3 existing fork tests pending), live quotes and route replays in both directions at multiple sizes, frontend exact-in and exact-out, and native-USDC aggregator swap simulation. Production frontend config on `mainnet-test` uses slot 7; old builds must be refreshed/rebuilt to use it. No token/pool-specific frontend rule was added.

Reproduce with `TOKEN=<address>` and `npx hardhat run scripts/check-v3-directions.js --network arcMainnet --no-compile`, or `scripts/check-frontend-swap.js` for the full frontend routing plus read-only swap simulation. `scripts/upgrade-v3-quote-gas.js` records the two-phase deployment and activation. The new adapter's explorer source verification is pending.

## Arc Mainnet deployment (2026-09-15, Asia/Dhaka)

Contract branch: `codex/aggregator-v3`. Frontend branch: `mainnet-test` in `achswapv3`.

| Component | Address |
| --- | --- |
| New `AchExactOutputQuoter` | `0x099163157daFdC4a7819F04442A5Ae686801214d` |
| Existing `AchQuoteEngine` | `0x07A2583092711D15dd9C854C7ec21f8fD5819285` |
| Existing execution router | `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA` |

Chain ID: **5042**, not testnet. Deployment transaction: `0x0ed58be434b0d244a5e14366ce0f6b5d08c3bcd77fc3bb2ac7ed6aebe8abd1ff`, block **20877098**. The public deployment record is `deployments/arcMainnet-exact-output-quoter.json`.

The engine and execution router are not replaced. The router/engine/vault bindings and existing adapter executors remain intact. Fees and approvals are unchanged. No RWA, liquidity, gasless or chart migration is part of this update.

## What was fixed

Previously the frontend's exact-output estimate could return an oversized doubled input, then optimize a split without minimizing that input. Impact could be calculated from the requested output instead of what the route actually returned. Failed finalization could fabricate an empty executable route.

The new companion sizes a discovered route with bounded bisection, reusing each adapter's fixed-path quote. It validates active sources, independent liquidity domains and complete split allocation; mirrors execution's final-segment remainder; and subtracts the engine's base fee. Native Arc input sizing respects the 18-to-6 decimal conversion on every slice. It holds no funds, has no owner and needs no approvals.

All quote methods must be used through `eth_call` (`staticCall` in ethers), never sent as transactions. The result is an **exact-input swap producing at least the requested net output**, not a new exact-output/refund execution primitive. Excess output belongs to the recipient. The bound is refined to one basis point of input or 32 iterations, on the supported input grid; this assumes a monotonic route and is not a guarantee of a globally optimal route. Pool changes, transfer taxes, hooks and slippage still require execution-time minimums and simulation.

Adapters without `supportsPathQuote` (the current V4 adapter) use frontend engine-based refinement and a final validated quote. Fixed-path price impact compares actual net rates at one block; the legacy fallback is a discovery-based approximation and can change paths. Low-precision probes report unknown impact instead of fabricated percentages.

## Reproduce

From `achswap-agg`:

```powershell
npx hardhat test
npx hardhat run scripts/smoke-exact-output.js --network arcMainnet --no-compile
npx hardhat run scripts/smoke-frontend-exact-output.js --network arcMainnet --no-compile
```

The smoke scripts are read-only. They use the already configured `ARC_RPC_URL`; the frontend script defaults to sibling `achswapv3`, with optional `FRONTEND_DIR` for another checkout. The contract smoke verifies creation/runtime bytecode against the compiled source and replays live USDC/EURC quotes, including native USDC. Unit tests also execute a resulting route through the existing router. Arc's custom native precompile is not fully reproduced by Hardhat, so three existing fork tests remain opt-in.

Frontend public configuration: `shared/deployment-config.js`, `contracts.aggregator.exactOutputQuoter`. No additional frontend `.env` variable is needed.

Deployment uses `scripts/deploy-exact-output.js`: read-only by default; `DEPLOY_EXACT_OUTPUT=1` explicitly broadcasts and refuses to overwrite an existing deployment record.

Explorer source verification was not submitted because this session lacks a Cloudflare Access token. After authenticating, the existing verification helper supports `ONLY_CONTRACT=ExactOutputQuoter`. Do not confuse local bytecode matching with explorer verification or an independent security audit.
