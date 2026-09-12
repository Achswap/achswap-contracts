# UnitFlow Finance V3 — Arc mainnet

Completed 2026-09-13. UnitFlow is registered in the existing aggregator and enabled in the frontend source manifest.

## Adapter and registration

| Field | Value |
| --- | --- |
| Chain ID | 5042 |
| Contract | AchV3LegacyQuoterNativeTokenAdapter |
| Adapter | `0xE9C9f26a11c69f901bEeb37f84d4a4f913314f4f` |
| Source ID | `UNITFLOW_V3` |
| Registry index / mask | `6` / `64` |
| Liquidity domain | `0x8d5250c80ceee16f610cad134082a31e754383c0cbf25b70083a83066915a9bf` |
| Existing quote engine | `0x07A2583092711D15dd9C854C7ec21f8fD5819285` |
| Existing execution router | `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA` |
| UnitFlow factory | `0xc9719bF56c4C22BaA1549885B03F38a04897ff10` |
| UnitFlow legacy SwapRouter | `0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6` |
| UnitFlow legacy Quoter | `0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08` |
| Native asset / scale | `0x3600000000000000000000000000000000000000` / `1000000000000` |
| Fee tiers | 100, 500, 3000, 10000 |

Only the UnitFlow adapter was deployed. The quote engine, execution router, fee controller, vault, and the six existing adapters retain their addresses. Adapter deployment transaction: `0xc9b624b1b88dbf6fabf21ec931e358093d14f44f1d7e3291f72ae914f61a3885`. Registration transaction: `0x95833d8b9d013668602afe27ed8e9a98f552847f5432aeb187efe90a5f8d328a`.

## Compatibility and live validation

The supplied UnitFlow router exposes the original deadline-bearing V3 selectors and does not expose Router02 selectors. Its quoter exposes the original five-argument `quoteExactInputSingle` selector and not the QuoterV2 tuple selector. The adapter therefore reuses the existing optimized V3 route search and execution code while overriding only the two quoter calls.

- All nine supplied UnitFlow addresses contain contract code. Factory getters on the router, quoter, and position manager all resolve to the supplied factory.
- Before testing, the position manager had zero positions and 40 targeted checks across USDC, EURC, KTEST, 401K, pUSDC, and all four enabled fee tiers found no pools.
- Test pool: `0x725e369fB581EaCcFe684F6Dd8BB95C0AF665040`, USDC/KTEST, 0.3% fee tier.
- Position NFT #1 belongs to `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11` at the UnitFlow position manager.
- The position used exactly 0.025 USDC and `0.000039958915242966` KTEST. The 0.025 USDC cap was asserted against the mint receipt.
- Direct legacy-router `exactInputSingle` and packed-path `exactInput` swaps passed in transaction `0xc69ba1b1e30a5b98814d6e843d233fa81312b1c461aea23cbadcaeca79dec090`.
- The existing aggregator, restricted to source mask 64, swapped `0.000001` KTEST for `0.000615149` native USDC after protocol fees in transaction `0x23e62e393aee40a6d2ac72562eb33f1d29f665553866990b1175dfb1808f3151`.
- The aggregator quote, simulation, and actual swap output matched exactly. Execution used 314,923 gas.
- Adapter runtime code hash, immutable dependencies, executor, owner, fee configuration, registration metadata, path repricing, and native decimal conversion were asserted against live chain state.

The test position is intentionally tiny and validates compatibility and settlement, not capacity for ordinary trade sizes. UnitFlow will be selected only when its real quoted output improves the final aggregator result.

## Frontend and validation

The frontend source manifest now includes UnitFlow at index 6. The all-source mask is 127 and the V3-source mask is 114. The existing route map decodes UnitFlow V3 paths, pool fees, percentages, and hops from real route calldata. No UnitFlow logo was supplied, so the UI uses the source label and V3 badge rather than showing an unrelated image. LI.FI remains a separate route family.

- Aggregator contracts: 110 passing tests, 3 fork-environment tests skipped as documented.
- Frontend: TypeScript check passed, 252 tests passed, production Vite build passed.
- Solidity production build: optimizer 200, Cancun EVM, via-IR; deployed adapter runtime is 15,150 bytes.

Machine-readable evidence is in `unitflow-v3-predeployment.json`, `unitflow-v3-seed-and-swaps.json`, `unitflow-v3-adapter-verification.json`, and `../deployments/arcMainnet-aggregator-v3.json`.
