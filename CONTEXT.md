# AchSwap Contracts Context

Last updated: 2026-07-28
Current working branch: `codex/aggregator-v3`

This is the current source of truth for the contracts workspace. Historical addresses and audit narratives may remain in older documents; use this file and the schema-3 deployment records for current integration work.

## Workspace scope

- `achswap-agg/`: production-oriented V2/V3/V4 aggregator, fee vault/controller, adapters, and Permit2/EIP-712 gasless entry point.
- `v4/`: separate V4 foundation/router project.
- `Rwa+ADPOTOR/` and `rwa-contracts-current`: separate RWA oracle/vault/synth subsystem.
- `achswapv3` frontend is outside this repository. It was intentionally not changed during the aggregator-v3 contract work.
- Heroku was not touched.

The many contracts under `src/mocks` are test doubles. They simulate routers, quoters, tokens, Permit2, PoolManager, taxed tokens, and recipient behavior. No production contract imports them, and deployment scripts never deploy them.

## Arc currency behavior

Arc Testnet chain ID is `5042002`.

- Raw native gas currency is USDC with 18-decimal EVM value units.
- Canonical native/ERC20 interface: `0x3600000000000000000000000000000000000000`, 6 decimals.
- `0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE` is the native transfer event-emitter/sentinel observed in explorer logs. It is not a token address and must never be approved or passed to a pool as an ERC20.
- AchSwap WUSDC: `0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA`, 18 decimals.
- Canonical-native adapters use a fixed `1e12` conversion between 18-decimal raw native units and the 6-decimal canonical interface.

The wrapped and canonical-native adapter variants are separate deployments. This permits each added router to use its own custom wrapped-native contract, or no wrapper when the router uses Arc's canonical native interface.

## Aggregator-v3 architecture

### Shared fee governance

`AchFeeController` is the only fee authority used by the quote engine, execution router, and gasless executor.

- Initial fee: 5 bps = 0.05%.
- Immutable maximum: 15 bps = 0.15%.
- Fee increases: two-day timelock, then permissionless execution.
- Fee decreases: immediate.
- Fee-recipient and ownership transfers: two-step.

`AchExecutionRouter` also offers `swapWithMaxFee` and `swapWithSourceMaskAndMaxFee`. Gasless EIP-712 v2 requests include `maxFeeBps`. A user therefore cannot be charged a fee above the value they approved, including if a matured fee increase is executed from a callback during their swap.

### Registry and routing

`AchQuoteEngine` stores:

- adapter address and active state;
- protocol ID;
- source ID;
- immutable liquidity domain;
- router/factory/quoter/native-asset metadata.

Every adapter must be registered with `addAdapterWithMetadata`. The old metadata-free registration shortcut was removed. Adapters backed by the same factory or PoolManager must receive the same liquidity domain. The quote engine and execution router both reject duplicate-domain splits, preventing the same underlying pool from being presented as independent liquidity.

Limits:

- 32 registered adapters;
- 16 adapters in one single-route quote call;
- 8 adapters in one split quote call;
- 1-3 execution segments;
- V2: at most 6 curated intermediates and 4 hops;
- V3: at most 8 intermediates, 8 fee tiers, and 16 fee-split ratios;
- V4: at most 32 registered pools.

With 9-16 active sources, the default `quote()` returns the best single route. The frontend should quote sources individually, retain the top eight independent liquidity domains, then request or locally construct split candidates. `scripts/benchmark-routes.js` implements this serverless selection pattern.

### Adapter variants

- `AchV2Adapter`: V2 router with fee-on-transfer-supporting swap methods.
- `AchV2StandardAdapter`: V2 router exposing only standard swap methods.
- `AchV2NativeTokenAdapter` / `AchV2StandardNativeTokenAdapter`: Arc canonical-native versions.
- `AchV3Adapter`: legacy V3 router structs containing a deadline.
- `AchV3Router02Adapter`: Uniswap SwapRouter02 structs without an inner deadline.
- `AchV3NativeTokenAdapter` / `AchV3Router02NativeTokenAdapter`: Arc canonical-native versions.
- `AchV4Adapter`: direct PoolManager adapter using `address(0)` for native currency.

Every production adapter has a set-once execution-router binding. V4 pools are inactive unless registered, are individually deactivatable, and nonzero hooks must first be explicitly allowlisted.

### Taxed-token behavior

- Execution uses measured balance deltas rather than trusting router return values.
- V2 fee-on-transfer mode supports taxed inputs and measured taxed outputs.
- Standard V2, V3, and V4 reject detected taxed inputs because those protocols cannot safely guarantee arbitrary transfer-tax settlement.
- Output minimums are enforced on the recipient's actual balance increase after protocol fee and output-token transfer tax.
- A quote cannot universally discover a token's tax. The frontend must simulate execution or use a conservative final-net minimum for unknown/taxed tokens.

### Gasless

`AchSwapGasless` EIP-712 domain is:

- name: `AchSwapGasless`
- version: `2`

Execution kinds remain:

- `0`: Aggregator
- `1`: V2
- `2`: V3 single
- `3`: V3 multi
- `4`: V4

All three signed request structures now include `uint16 maxFeeBps`. Old EIP-712 v1 signatures and old ABIs are incompatible with this release.

Direct V2/V3/V4 outputs are routed back through the gasless contract, measured, charged once, and settled through `AchVault`. Aggregator-kind gasless routes are not charged twice. The vault authorizes the execution router and one set-once gasless collector.

Direct gasless router models are constructor-configured:

- V2 model `0`: fee-on-transfer methods.
- V2 model `1`: standard methods.
- V3 model `0`: legacy deadline structs.
- V3 model `1`: Router02 no-deadline structs.

Arc-canonical adapters should be reached through gasless `Aggregator` routes. The deployment script intentionally disallows an `arc-native` primary profile with direct gasless enabled.

## Current Arc Testnet deployment

Release: `2026-07-production-aggregator-v3`
Schema: `3`
Deployment record: `achswap-agg/deployments/arcTestnet-aggregator-v3.json`

| Contract | Address |
|---|---|
| AchFeeController | `0x83A818d52239F035fE1A0654b76440d74607227d` |
| AchVault | `0x77F9f4aa5F3A5DC13e995C6cdB5ee77fedD11A19` |
| AchV2Adapter | `0xE7f8FB2A0A41b13d5e5D7358a5Ba9aC3B1064f64` |
| AchV3Adapter | `0xAe58Fd3e5aC653d3634B961B8281144EB22FB40c` |
| AchV4Adapter | `0xD1dd4311893e3477F0A2e72FdB123BBDbB586d77` |
| AchQuoteEngine | `0x8446370Edc5605E2B52Bd99A751cdC13440BbCf6` |
| AchExecutionRouter | `0xB7C10E6C9995021D5BEbd589d75BBa74f5f89977` |
| AchSwapGasless | `0xe08A2c51a29E199923b5aaC975d9E45e9a6DE9F0` |

Primary dependencies:

| Dependency | Address / model |
|---|---|
| V2 router | `0xB92428D440c335546b69138F7fAF689F5ba8D436` |
| V2 factory | `0x7cC023C7184810B84657D55c1943eBfF8603B72B` |
| V2 model | fee-on-transfer |
| V3 router | `0x8ceD4213F72dEB449a9e2D9855bDF4b9e2e913B6` |
| V3 factory | `0x65fa500712D451b521bA114a4D3962565969F06a` |
| V3 quoter | `0xcC3d26f4811B6861cD8fD2BC547629D6701c6F5F` |
| V3 model | legacy deadline-bearing |
| WUSDC | `0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA` |
| PoolManager | `0xa45Cfe5eAc143De3Df3f028AA3799C2f24420619` |
| V4 router | `0x80E9cB575Ceb00081af61cCe40f09B8063f187f9` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |

Adapter indexes/masks:

- V2: index 0, mask `1`.
- V3: index 1, mask `2`.
- V4: index 2, mask `4`.

The V4 adapter currently has no registered pool keys. V4 remains unavailable until reviewed initialized/funded pools are supplied. Do not treat contract deployment as liquidity.

The deployment JSON records each creation transaction, block, creation-bytecode hash, runtime-code hash, runtime size, compiler settings, and all configuration transactions. `scripts/smoke.js` verifies those proofs against Arc.

## Verification status

- Hardhat compile: passed with Solidity 0.8.24, optimizer 200, Cancun, via-IR.
- Contract tests: 37 passing.
- Gasless runtime size: 24,396 bytes; below the 24,576-byte EIP-170 limit.
- JavaScript syntax checks: passed for every script.
- Hardhat deployment dry run: passed.
- Arc deployment structural/code-hash smoke: passed.
- Live V2/V3 quotes: passed.
- The live on-chain split fallback grid is deliberately bounded to five two-way
  ratios (`10/90`, `30/70`, `50/50`, `70/30`, `90/10`) and three three-way
  ratios (`33.34/33.33/33.33`, `50/25/25`, `25/50/25`). This keeps the
  two-source gasless quote within Arc's 30M RPC gas ceiling; the frontend/local
  benchmark remains responsible for finer route exploration.
- Two-source gasless aggregate quotes: passed in both native-USDC-to-ACHS and
  ACHS-to-native-USDC directions after the bounded-grid update.
  - Configuration transaction: `0x56531cab12ffc96978538aebd63e4a6aec427f5b4064605b6178f8b0fa4fe662`
  - Block: `54102463`
- Execution-router static native-to-ACHS execution: passed.
- Live gasless native-USDC-to-ACHS swap: passed.
  - Swap transaction: `0x03a7b1eb3a2913e7c512a222fb6e260c41708f3538fa00d3e1ec867ff166b026`
  - Limited Permit2 approval transaction: `0xbe3189a0bdab5c9f6c68f974358f5bf81a55757a0057a39ab15ecdcfd440eee6`
  - Permit2 allowance was consumed to zero.
  - Vault ACHS fee credit after the swap: `54359504068105`.
- Foundry was not available on this workstation; the corrected Foundry script was not executed locally.

## Important ABI and constructor changes

```text
AchFeeController(initialFeeRecipient)
AchQuoteEngine(feeController)
AchExecutionRouter(quoteEngine, vault, feeController)
AchSwapGasless(v2Router, v3Router, wusdc, permit2, executionRouter, v4Router, v2Model, v3Model)
```

`addAdapterWithMetadata` parameters:

```text
adapter, protocol, sourceId, liquidityDomain,
sourceRouter, sourceFactory, sourceQuoter, wrappedNative
```

Frontend/relayer integration must:

1. Export fresh ABIs from `achswap-agg/artifacts/src`.
2. Use the schema-3 addresses above.
3. Sign EIP-712 version 2 and include `maxFeeBps`.
4. Treat `amountOutMin` as final recipient output after protocol fee and token tax.
5. Prefer `swapWithSourceMaskAndMaxFee` for normal direct transactions.
6. Build candidate masks from current registry metadata rather than hardcoding future adapter indexes.

## Operator commands

Run from `achswap-agg`:

```text
npm test
npm run smoke:arc
npm run inspect-router:arc
npm run benchmark:arc
npm run add-source:arc
npm run configure:arc
npm run manage-fee:arc
```

Useful scripts:

- `scripts/inspect-router.js`: code hashes, getter probes, selector evidence, wrapper metadata.
- `scripts/benchmark-routes.js`: individual-source and independent-domain split comparison over multiple amounts.
- `scripts/route-smoke.js`: configurable static route execution; live mode requires explicit confirmation.
- `scripts/gasless-live-smoke.js`: EIP-712 v2 verification; optional exact-amount/one-hour Permit2 live mode requires explicit confirmation.
- `scripts/add-source.js`: deploy/register V2, V3, Router02, standard V2, Arc-native, or V4 sources with deployment proof.
- `scripts/sync-v4-pools.js`: allowlisted discovery, deployment, registration, and deployment-record update.
- `scripts/manage-fee.js`: confirmation-gated fee scheduling/execution/decrease and recipient operations.

## Work still intentionally pending

- Frontend ABI/address/signature integration was not performed in this contract phase.
- RWA contracts were not modified in this contract phase.
- Additional external routers and custom wrapper addresses have not yet been supplied. Inspect them first, then add each source with the correct model, native asset, and liquidity domain.
- V4 needs real reviewed pool keys and liquidity.
- Current testnet admin and fee recipient are the deployer address. A production launch should move ownership and fee receipt to reviewed multisig/timelock accounts.
- This is hardened and tested code, not a substitute for an independent external audit before mainnet value is at risk.
