# AchSwap Local AI Handoff

The current workspace context is maintained in [`../CONTEXT.md`](../CONTEXT.md). Read it before changing contracts, scripts, deployments, frontend ABIs, gasless signatures, or router registrations.

Current aggregator release:

- release: `2026-07-production-aggregator-v3`
- deployment schema: `3`
- fee: 5 bps initially, immutable maximum 15 bps, two-day increase delay
- EIP-712 gasless domain version: `2`
- tests: 37 passing

## Live networks

| Network | Chain | Deployment record | Profile |
|---|---|---|---|
| Arc Mainnet | `5042` | `deployments/arcMainnet-aggregator-v3.json` | `arc-native`, no gasless |
| Arc Testnet | `5042002` | `deployments/arcTestnet-aggregator-v3.json` | `wrapped` (WUSDC), gasless deployed |

Mainnet aggregates five sources: official Uniswap V2/V3/V4 plus the AchSwap
V2/V3 forks deployed from `../achswap-dex`. Do not mix mainnet and testnet
addresses; they use different native profiles and different adapter contracts.

On mainnet there is no WUSDC wrapper and none is needed. Native Arc USDC and the
`0x3600...` ERC20 are one balance at 18 and 6 decimals, so the Arc-native
adapters convert with a fixed `1e12` scale and never wrap. A user swaps native
USDC in a single transaction via
`AchExecutionRouter.swapWithSourceMaskAndMaxFee{value: amountIn}` with
`tokenIn = address(0)`.

## Fork init code hashes

`../v2` and `../v3` are rename-only Uniswap forks, so their pair/pool creation
hashes differ from the stock Uniswap constants. `AchSwapV2Library.pairFor` and
`PoolAddress.POOL_INIT_CODE_HASH` were updated to match this build. If fork
sources or compiler settings change, regenerate them from `../achswap-dex`
(`npm run init-hash`) and re-verify against a live factory
(`scripts/verify-create2.js`). A stale constant makes every router, quoter and
position-manager lookup resolve to an address with no code — silent at deploy
time, total at swap time.

## Cautions

Do not use older addresses or schema-2 records from historical notes. Do not use the `0xffff...fffe` Arc native transfer-event sentinel as a token. Do not touch Heroku as part of contract work.

Every token sampled on Arc mainnet taxes transfers (3% to 23%), and one reverts
on transfer outright. Quotes reflect pool maths only, so `amountOutMin` must
absorb the shortfall; it is enforced against the recipient's real balance
increase. Use `scripts/detect-token-tax.js` to measure a token before trusting
a quote.

Before handing off a change:

1. Run `npm test`.
2. Run JavaScript syntax checks for changed scripts.
3. Run `npm run smoke:arcmain` (or `smoke:arc` for testnet) after any live deployment/configuration change.
4. Preserve liquidity-domain identity for adapters sharing pools.
5. Record real deployment transactions and runtime code hashes; never invent or reuse addresses.
6. Update `../CONTEXT.md` and the schema-3 deployment JSON.
7. Simulate with `staticCall` before broadcasting anything that spends funds. The
   live smoke scripts do this automatically and only broadcast with `LIVE=true`.
