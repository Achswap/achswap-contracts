# AchSwap aggregator — exact-output quoting extension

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
