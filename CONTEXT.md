# AchSwap Contracts Context

## Indexed router release — 2026-09-30

Direct-pool adapters deployed and scheduled on `AchRouteExecutor` (activatable after 2026-10-02 08:56 UTC; `ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-direct-adapters.js --network arcMainnet`, permissionless): 14 `AchV2PairExecutionAdapter` `0x2D3C6053E69c130a868e82Dbf3833fBeF9fE7C63`, 15 `AchV3PoolExecutionAdapter` `0x62a4dcb6D7cbD6eC0d43565dBfd18D4431c3a58f`, 16 `AchV4HookExecutionAdapter` `0x04732F7ACED4ddb0dfa4e10Af02356b8a2b17f61`. All source-verified. Design and evidence: `achswap-agg/docs/direct-pool-adapters.md`. Read-only `AchPoolLens` (`src/lens/`) is never deployed; the router injects it with eth_call state overrides.

Lunya adapter deployed and scheduled the same day as id 17: `AchLunyaPoolExecutionAdapter` `0xEB4b84fFa5943b3b9904a4c78fC712f476C52b36` (Lunya factory `0x711492DF23F320745de6fD7f0ab9564FDBfeA016`, callback `0xd9c40d3a`), activatable after 2026-10-02 16:01 UTC with `ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-lunya-adapter.js --network arcMainnet` (permissionless). Source-verified; record `achswap-agg/deployments/arcMainnet-lunya-adapter.json`. `AchPoolLens` gained `readCLRaw` (Lunya's tick bitmap is indexed by raw tick, not tick / spacing) and `readLunya` (fee, fee token, plugin halt state).

Configuration: `AchSponsoredExecutorV3` now targets and approves `AchRouteExecutor` (gasless router plans); `AchFeeController.transferFeeRecipient(Safe 0x0dbd…BCf0)` sent, **the Safe still has to call `acceptFeeRecipient()`**. `AchRouteExecutor` already pays its 25 bps to the Safe. Record: `achswap-agg/deployments/arcMainnet-router-release-config.json`.

## Gasless V3 live — 2026-09-30

`AchSponsoredExecutorV3` is deployed on Arc Mainnet (5042) at `0x5D5B486D032Da0B9d02651375CEe1107D40bef0b` (tx `0xbfb020e4a99a2bf7d27ce7bf965486344b978e83cb96ef4f561180ebfabfde26`). Gasless swaps now take one user signature, a Permit2 witness, instead of two. Before deployment the output-token allowlist was removed: `tokenOut` is inside the signed witness, so outputs are unrestricted, and only `0x3600` as output is refused because USDC output is `address(0)`. Inputs stay EURC, cirBTC and USDC. Targets and spenders are KyberSwap, LI.FI and the AchSwap execution router, and relayers are unchanged from v2. The bytecode is verified byte-exact against this checkout and recorded in `achswap-agg/deployments/arcMainnet-sponsored-executor-v3.json`. The `achswapv3-sponsored` frontend and relay are switched to it; the v2 executor `0x114FFB915eF00173D1c986c6FF5d445175622442` is unused but not yet paused. See `achswap-agg/docs/sponsored-executor-v3.md`.

## AchSwap V2 security review — 2026-09-30

`achswap-dex/reports/AchSwap-V2-Arc-Security-Review.pdf`: the reported `skim()` pattern on Arc (native USDC showing up as skimmable ERC-20 excess) is inherited V2 push accounting. `swap()` captures the same excess, LP funds are not at risk, and no V2 change or redeploy was made. The frontend's temporary V2 liquidity disable was removed.

## All V3 variants upgraded — 2026-09-15

AchSwap V3, Synthra V3 and UnitFlow V3 shared the unbounded quoter-call vulnerability, including UnitFlow's legacy-quoter overrides. All three are now replaced on Arc Mainnet (5042): slots 8/9/10 respectively; old slots 4/5/6 are inactive alongside old Uniswap slot 1. Active addresses are recorded in `MAINNET_CONTRACTS.md` and `achswap-agg/deployments/arcMainnet-aggregator-v3.json`. Per-source `*-v3-quote-gas-upgrade.json` files contain deployment, registration and deactivation transaction hashes. Existing engine/router/fees and distinct router/quoter models are preserved. Frontend `mainnet-test` uses the new slots, while old receipt decoding uses a history-only source catalog. Historical tables below describe earlier states, not the current active registry.

## V3 quote gas repair — 2026-09-15

Uniswap V3 source 1 was replaced by source 7 (`0x0b5e9c5c603b310563AD6f91A2817f49148221fe`, mask 128) after reproducing USDC -> TOLLY gas exhaustion inside the previous adapter's pool simulations. The new adapter bounds individual quoter calls and rejects partial fee spreads with a failed slice. It preserves the old source's settings and liquidity domain. Core engine/router/fees remain unchanged. Frontend `mainnet-test` now selects slot 7 through its public manifest; no token-specific workaround or new env variable. See `achswap-agg/README.md` and the V3 quote-gas upgrade deployment record for evidence and reproduction commands.

## Latest addendum — exact-output quoting, 2026-09-15

On `codex/aggregator-v3`, deployed the additive `AchExactOutputQuoter` on Arc Mainnet (5042): `0x099163157daFdC4a7819F04442A5Ae686801214d`. Transaction `0x0ed58be434b0d244a5e14366ce0f6b5d08c3bcd77fc3bb2ac7ed6aebe8abd1ff`, block 20877098. It is bound to the existing engine `0x07A2583092711D15dd9C854C7ec21f8fD5819285`; existing router/vault/fees were not changed.

Unlike the historical scope statements below, this update also modifies sibling `achswapv3` on `mainnet-test`: public manifest/ABI integration, real exact-output input refinement, validated final routes and consistent price-impact math. No chart, liquidity, RWA, bridge or Heroku changes. No new frontend environment variable.

See `achswap-agg/README.md` and `deployments/arcMainnet-exact-output-quoter.json` for deployment evidence, commands and limitations. The result is an exact-input route meeting a net-output minimum, not an exact-output refund primitive. Current V4 lacks fixed-path quoting, so the frontend uses its revalidated engine fallback. Source verification still needs explorer Cloudflare authentication; no independent audit is claimed.

## Earlier workspace context

Last updated: 2026-09-01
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
- 32 adapters in one quote call, split or single;
- 1-4 execution segments;
- V2: at most 6 curated intermediates and 4 hops;
- V3: at most 8 intermediates, 8 fee tiers, 16 fee-split ratios, and 3 hops
  (`maxHops` defaults to 2);
- V4: at most 32 registered pools.

#### How a route is chosen

Splitting a trade well means answering two questions with very different costs:
which route each source uses (path discovery, expensive) and how much of the trade
each source gets (sizing, needs many samples). The search answers them separately:

1. **Discovery** — one `quote()` per allowed source, at full size. Linear in sources.
2. **Collapse** — sources sharing a liquidity domain cannot be split against each
   other, so only the best per domain survives. Combinatorics scale with distinct
   liquidity, not with how many adapters point at it.
3. **Matrix** — each surviving route is priced across `splitParts` sizes via
   `IAdapterPathQuote.quoteOnPath`, which reuses the discovered path instead of
   searching for it again.
4. **Allocate** — a dynamic program over that matrix returns the exact best division
   of the trade for each segment count. Not a sampled grid: the optimum over the
   discretisation, with nothing assumed about the shape of the output curve.
5. **Finalize** — each chosen source is re-`quote()`d at its exact size, so the route
   returned is that source's own best path for the size it will receive and the
   quoted figure is one the route can deliver.

Cost is `sources + candidates x splitParts` external quotes, and only step 1 grows
with the number of registered sources. Measured with `scripts/routing-benchmark.js`:

| sources | old search | new search | quote gas |
| --- | --- | --- | --- |
| 8 | 2,024 quotes | 131 | 3.83M |
| 16 | 17,296 quotes | 139 | 4.21M |
| 24 | 59,640 quotes | 147 | 4.62M |

The previous search enumerated every pair and triple of sources against a fixed grid
of ratios, calling the full `quote()` for each — cubic in sources, which is why it
fell back to single-source routing above eight of them. Registering more liquidity
made routing worse; it no longer does.

Search behaviour is tuned by `setSearchParams(parts, candidates, extraSegmentBps,
probeBps)`:

- `splitParts` (20) — granularity; the trade divides into this many parts, so a
  source can take any multiple of 5%. Must divide 10000.
- `splitCandidates` (6) — how many liquidity domains get sized. The cost driver.
- `extraSegmentBps` (15) — output improvement an extra segment must win to be worth
  its gas, since each one is another adapter call at roughly 29k gas.
- `probeBps` (5000) — fraction of the trade a source is re-probed at when it cannot
  quote the full size, so a pool too thin for the whole trade can still take a slice.

**Known limitation.** The native-USDC adapters require native input to divide by
their 1e12 scale exactly, and `execute` reverts otherwise. A split slice of an
awkward native amount is usually not a whole 6-decimal unit, so those slices price
as zero and the allocator cannot assemble a native split from them — it falls back
to the best single route. This is safe rather than merely tolerated: no route is
produced that would revert, and `test/routing.test.js` asserts it. Recovering those
splits means having the native adapters round down and hand back the dust, which
changes execution fund flow and belongs in its own change.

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

## Current Arc Mainnet deployment

Network: Arc Mainnet, chain ID `5042`. Deployer/admin/fee recipient:
`0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`.

Release: `2026-07-production-aggregator-v3`, schema `3`.
Deployment records:

- `achswap-agg/deployments/arcMainnet-aggregator-v3.json`
- `achswap-dex/deployments/arcMainnet-achswap-v2.json`
- `achswap-dex/deployments/arcMainnet-achswap-v3.json`

### Aggregator

| Contract | Address |
|---|---|
| AchFeeController | `0x98a90461f0D4E442914A0848faC7c1fd1630D189` |
| AchVault | `0x4b31cf5a5Ce8cC3C7fB3DcCA244eeE5F6Bd72CAa` |
| AchQuoteEngine | `0x07A2583092711D15dd9C854C7ec21f8fD5819285` |
| AchExecutionRouter | `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA` |
| AchSwapGasless | not deployed (see below) |

### Registered sources

| Idx | Mask | Source | Adapter contract | Adapter |
|---|---|---|---|---|
| 0 | 1 | Uniswap V2 | AchV2NativeTokenAdapter | `0xe44Af61361C865F57d8dD01e23F4A1345e4D8295` |
| 1 | 2 | Uniswap V3 | AchV3Router02NativeTokenAdapter | `0xD4a72c30cDfae65C24BEE00bcc214b336c538da9` |
| 2 | 4 | Uniswap V4 | AchV4Adapter | `0xB131a72daa17c072Ea7819E60991F22b4B8D7063` |
| 3 | 8 | AchSwap V2 | AchV2NativeTokenAdapter | `0x4d6F3B4F9d458D721545b2B870C59A7649304d6b` |
| 4 | 16 | AchSwap V3 | AchV3NativeTokenAdapter | `0x733B9e4Bf981F5fC18E6e3bD39903B9C9E91D7B5` |

Every source uses the `arc-native` profile with native asset
`0x3600000000000000000000000000000000000000` and scale `1e12`. There is no WUSDC
wrapper on mainnet and none is needed.

### Official Uniswap dependencies (Arc Mainnet)

| Dependency | Address |
|---|---|
| V2 factory | `0x89e5DB8B5aA49aA85AC63f691524311AEB649eba` |
| V2 router | `0x1f7d7550B1b028f7571E69A784071F0205FD2EfA` |
| V3 factory | `0xf0db7b58379503491d857dB50AC9ece64c653918` |
| V3 SwapRouter02 | `0x53BF6B0684Ec7eF91e1387Da3D1a1769bC5A6F77` |
| V3 QuoterV2 | `0x7DfD4F31be6814D2906BDE155c3e1B146EAc1468` |
| V3 position manager | `0x39654A85A4C05127f5Fd6ED22CAeC077A0fB1377` |
| V4 PoolManager | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| V4 position manager | `0x6049c9a0e26405C0985f9E3685C87d0aE917f82B` |
| V4 quoter | `0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94` |
| Universal Router | `0x4fcA4a51Ab4F23A7447b3284fBd7D73289A89Fb1` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |
| WETH9 (UnsupportedProtocol) | `0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f` |

Note: several of these addresses are commonly circulated with an incorrect
EIP-55 checksum. The forms above are the correct ones.

The V3 router is SwapRouter02, so its adapter uses the deadline-free `router02`
calldata model. Uniswap's V3 fee tiers on Arc are `100/500/3000/10000`; `100000`
is not enabled, so it is excluded from the adapter's search.

Every Uniswap router on Arc reports `WETH9 = UnsupportedProtocol`, which reverts
on all calls. No `*ETH*` router entry point is usable, which is why all routing
runs through the `0x3600` ERC20 interface.

### AchSwap V2 / V3 forks

| Contract | Address |
|---|---|
| AchSwapV2Factory | `0xb0C2B0acb9c13079dDd871eDaF43Aabf6e88C530` |
| AchSwapV2Router02 | `0x52FE40c00530db2e43d01652f903870571A14AFD` |
| AchSwapV3Factory | `0xaE54BF4C8078BaAAf7e17f8e01659Ea470a989FC` |
| AchSwapV3Router | `0xEA0129203FBB99ebEea3f78B2d05b924f17FB556` |
| AchSwapV3QuoterV2 | `0x659Da32F3F10566bDB6B55Ad84c182f1D00Ba058` |
| NonfungiblePositionManager | `0x96366824D9240209cD236F5396054255ad1f5AA2` |

Both forks use `WETH/WETH9 = 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f`, the same
UnsupportedProtocol contract Uniswap uses on Arc. Core and router logic are the
canonical Uniswap implementations and were not modified.

The forks ship the legacy deadline-bearing V3 `SwapRouter`, not `SwapRouter02`;
`AchV3NativeTokenAdapter` is registered with the `legacy` model accordingly.
Neither fork has liquidity yet, so both correctly quote zero.

The V3 factory constructor enables `500/3000/10000/100000` (10% uses tick
spacing 2000). The live Arc factory was deployed before `100000` was in the
constructor; enable it with `achswap-dex/scripts/enable-v3-fee-tier.js`. `100`
was enabled after the original deploy so the fork matches Uniswap's Arc tiers.

`NonfungiblePositionManager` was deployed with a zero token descriptor. Every
function works except `tokenURI`. Re-run the V3 deployment with
`DEPLOY_POSITION_DESCRIPTOR=true` to include it (about 6.5M extra gas).

### Fork init code hashes (critical)

Renaming the Uniswap contracts changes the pair/pool creation bytecode, so the
CREATE2 constants the periphery libraries embed had to be regenerated. The stock
Uniswap values were wrong for this build and were replaced:

| Library | Constant |
|---|---|
| `AchSwapV2Library.pairFor` | `0x52bc3a9ede21654ca0b4595b6a2a4d0a825464a29dd5ec4a065bed4d6a82a5b0` |
| `PoolAddress.POOL_INIT_CODE_HASH` | `0x86a79abdb3735ffdb1ded2e8eb23e704e9d72d535c11d5462cafaa7cb269cc85` |

The V2 hash changed a second time when the LP token symbol was corrected from
UNI-V2 to ACH-V2. The symbol is part of the pair creation code, so the previous
factory (`0x7306Ce4B...`, now retired) mints pairs derived from
`0xb91ebce8...41a8` and the current one from the value above. That is the reason
V2 was redeployed rather than patched in place.

`achswap-dex/scripts/init-code-hash.js` recomputes them from the artifacts and
`achswap-dex/scripts/verify-create2.js` proves the deployed factories agree.
Run both after any change to fork sources or compiler settings; a stale constant
sends every router lookup to an address with no code.

### One-transaction native USDC execution

Arc's gas currency and the `0x3600` ERC20 are one balance at different decimals,
so no wrapping is involved. A user spends native USDC in a single transaction:

```text
AchExecutionRouter.swapWithSourceMaskAndMaxFee{value: amountIn}(
  tokenIn = address(0), tokenOut, amountIn, amountOutMin, recipient,
  referrer, routeData, sourceMask, maxFeeBps, deadline)
```

The router forwards raw native value to the selected Arc-native adapter, which
divides by `1e12` to get 6-decimal units and approves the unmodified Uniswap or
AchSwap router. No approve, no wrapper, no second transaction. The reverse
direction returns raw native value and needs no unwrap; ERC20 input still needs
an approve, so only the native-in direction is single-transaction.

`amountIn` must be a whole 6-decimal unit (a multiple of `1e12` wei). The
Arc-native adapters reject anything finer rather than silently truncating.

The same path serves V2, V3 and V4 because native funding is decided by the
adapter's own `protocolId`/`nativeConfig`, not by mutable registry metadata.

### Verified on mainnet

- Quoting across all five sources; native input and `0x3600` input return
  identical amounts at 0.01 / 0.1 / 1.0 USDC.
- CREATE2 derivation matches the deployed factories for V2 and all four V3 tiers.
- Live one-transaction native-USDC swap: `0.01` USDC in, 5278.43 401K out.
  Transaction `0x7b463ed477cf86c994d3943f40ed8dff80e2a5ed237661b129baa12f55bb7ac8`,
  block `18507383`.
- Live token-to-native swap: 2000 401K in, `0.003384307` native USDC out.
  Transaction `0x948bb6ae56292c39429dc73dbd8316e43bbd8c9b623c5ed00276204f4620e88b`,
  block `18507557`.
- Protocol fee accrues to `AchVault` in both directions.
- `npm run smoke:arcmain` passes; 37 contract tests pass.

### Known mainnet conditions

- Uniswap V2 is the only source with liquidity. Uniswap V3 has no pools for any
  token in the observed universe, and no probed V4 pool key is initialized.
- Every sampled Arc token taxes transfers: `401K` and `KTEST` about 5%, `pUSDC`
  (`0x30B5...`) about 3%, `pUSDC` (`0x6CB8...`) about 23%; `PRNT` reverts on
  transfer. `achswap-agg/scripts/detect-token-tax.js` measures the real gap
  between quote and delivery. Callers must fold that shortfall into
  `amountOutMin`, which is enforced against the recipient's actual balance
  increase.
- `AchSwapGasless` is not deployed. Its direct V2/V3 paths need a real
  WETH-style wrapper, which does not exist on Arc mainnet, and the deploy script
  refuses `arc-native` combined with direct gasless. Single-transaction native
  input does not depend on it.
- Ownership of every contract is still the deployer EOA. Move it to a reviewed
  multisig before treating this as production.
- The Alchemy endpoint in use is free-tier and caps `eth_getLogs` at a 10-block
  range, so event-scan discovery (V3 `PoolCreated`, V4 `Initialize`) is not
  possible from it. Pool discovery uses direct `getPool` / derived pool ids
  instead.

### Gas

Arc's base fee sits on a fixed 20 gwei floor with near-empty blocks, so legacy
transactions priced at the floor pay no priority tip; `ARC_GAS_PRICE_GWEI`
controls this. Deployment cost 0.9155 USDC of the 2.0 USDC budget: aggregator
15.58M gas, AchSwap V2 7.82M, AchSwap V3 15.47M, plus source registration and
live tests.

### Operator commands (mainnet)

Run from `achswap-agg`:

```text
npm run deploy:arcmain
npm run smoke:arcmain
npm run add-source:arcmain      # with ENV_FILE=.env.achswap-v2 or .env.achswap-v3
npm run benchmark:arcmain
npm run manage-fee:arcmain
npx hardhat run scripts/verify-quotes.js --network arcMainnet
npx hardhat run scripts/detect-token-tax.js --network arcMainnet
npx hardhat run scripts/probe-v4-pools.js --network arcMainnet
npx hardhat run scripts/native-swap-smoke.js --network arcMainnet     # add LIVE=true to broadcast
npx hardhat run scripts/native-out-smoke.js --network arcMainnet      # add LIVE=true to broadcast
```

`ENV_FILE` layers an extra dotenv file over `achswap-agg/.env`, which is how a
second V2/V3 router is registered without disturbing the primary Uniswap
configuration.

Run from `achswap-dex`:

```text
npm run compile
npm run init-hash
npm run deploy:v2:arcmain
npm run deploy:v3:arcmain
npx hardhat run scripts/verify-create2.js --network arcMainnet
```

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
- Contract tests: 50 passing.
- Gasless runtime size: 24,396 bytes; below the 24,576-byte EIP-170 limit.
- JavaScript syntax checks: passed for every script.
- Hardhat deployment dry run: passed.
- Arc deployment structural/code-hash smoke: passed.
- Live V2/V3 quotes: passed.
- The bounded fallback grid this deployment was configured with is superseded by
  the allocator described above, which is both finer grained and far cheaper: the
  grid existed to keep a two-source quote inside Arc's 30M RPC gas ceiling, and a
  24-source quote now costs 4.6M. `setSearchParams` remains the lever if a future
  market needs the search widened or narrowed.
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

## Plans & tasks

### [PLAN-003] UnitFlow V3 redeployment migration (new factory/router/quoter)

- **Status:** completed
- **Assigned / requested:** Retire old UnitFlow adapter (slot 10) for the new UnitFlow deployment; wire the new adapter into achswapv3 frontend + docs.
- **Plan:**
  1. Gated `achswap-agg/scripts/migrate-unitflow-v3-factory.js` (DEPLOY then ACTIVATE) + `.env.unitflow-v3-new.example` + `migrate-unitflow:arcmain` shortcut. (done, offline-verified)
  2. Pre-deploy small swap, then DEPLOY + ACTIVATE on arcMainnet. (done by agent via public RPC; Alchemy key quota-exhausted)
  3. Move slot 10 to `retiredAggregatorSources`, add new slot 11/mask 2048 in `achswapv3/shared/deployment-config.js` + update `tests/aggregator-route-details.test.mjs` + README table. (done, 10/10 tests pass)
  4. Update `achswap-docs` adapter tables + masks (all-active 1933→2957, V3-only 1920→2944). (done)
  5. Update `MAINNET_CONTRACTS.md` UnitFlow section + adapter row. (done)
- **Touches (expected):** `achswap-agg/scripts/migrate-unitflow-v3-factory.js`, `achswap-agg/.env.unitflow-v3-new.example`, `achswap-agg/package.json`, `achswap-agg/deployments/arcMainnet-aggregator-v3.json` + new `arcMainnet-unitflow_v3-factory-migration.json`, `achswap-docs/docs/technical/contract-addresses.md`, `achswapv3/shared/deployment-config.js`, `MAINNET_CONTRACTS.md`
- **Done means:** New `AchV3LegacyQuoterNativeTokenAdapter` registered (new slot, new liquidity domain from new factory), slot 10 deactivated, frontend + docs point at the new adapter, old slot decodes history only.
- **Progress:** Done. Small swap 0.005 USDC → 358.95 401K (tx `0x7c2871cfae52bb45dd3135ebd968d5bb4e395133afd997f8653e9d2f7bd4cc45`, block 21331513). New adapter `0xa780116bF3De4F4894A3b925bA0DC39201DEf391` (deploy tx `0xcba7f1c1174e1ca48a2a6cb765a906f7723419af98d1bedcb366b70520ffb3ea`, block 21331568), registered slot 11/mask 2048 (tx `0x96e7fadf233117142a40499b83a53b685e7bec7d5a293a549a4ad0c0a5ea5234`), slot 10 deactivated (tx `0x8ca696c024efd4c64abfd9c69cd65e5e848d431ce9c5f23fe21a5b57a010b675`). New liquidity domain `0x8915df6322d3ffec91fe1a05d152dfbf0b9989750638cca098de8b131961c131`. Frontend tests 10/10 pass. Post-migration proof: UnitFlow-only swap 0.01 USDC → 0.008683 EURC via mask 2048 (tx `0x6e0337d8389192d54c7c6009abf5ece7dce146f0f9d869be5324a8e2536668e4`, block 21332563).
- **Still todo:**
- **Open questions:**
- **Blocked on:**
- **How it was implemented:** New two-phase script copies tiers/splits/intermediates/maxHops from the live slot-10 adapter but takes router/factory/quoter from env, computes a fresh liquidity domain from the new factory (distinct pools ⇒ distinct domain), registers under the same `UNITFLOW_V3` sourceId, then deactivates slot 10 — mirroring `upgrade-v3-quote-gas.js`. Manifest `extraSources` updated in place; `retiredSources` appended. Frontend moved slot 10 to `retiredAggregatorSources` (history decoding only) and added slot 11. Verified: `hardhat compile`, `node --check`, frontend route-details suite 10/10, live swap + on-chain registration assertions inside the script.
- **Completed on:** 2026-09-17

### [PLAN-001] V2 factory fee script (arcMainnet)

- **Status:** in_progress
- **Assigned / requested:** Change V2 `feeTo` + `feeToSetter` to `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11` via script, live broadcast. Token descriptor question: answer only, do not implement.
- **Plan:**
  1. Create confirmation-gated `achswap-dex/scripts/set-v2-fees.js` (status / set-fee-to / set-fee-to-setter / both).
  2. Syntax-check script, add npm shortcut.
  3. User runs live broadcast themselves with PRIVATE_KEY + FEE_CONFIRM.
- **Touches (expected):** `achswap-dex/scripts/set-v2-fees.js`, `achswap-dex/package.json`
- **Done means:** Script exists, `node --check` passes, dry `status` reads factory on arcMainnet.
- **Progress:** Script `achswap-dex/scripts/set-v2-fees.js` created + `set-v2-fees:arcmain` shortcut added. `node --check` passes. Committed as `9f31003` and pushed to `origin/codex/aggregator-v3` (CONTEXT.md itself left uncommitted per repo rules). Live broadcast NOT run by agent.
- **Still todo:** User runs dry `status` then live `both` on arcMainnet with PRIVATE_KEY + FEE_CONFIRM. Record tx hashes here after.
- **Open questions:**
- **Blocked on:**
- **How it was implemented:**
- **Completed on:**

### [PLAN-002] Verify all mainnet CAs on official explorer (explorer.arc.io)

- **Status:** blocked
- **Assigned / requested:** Verify all AchSwap V2/V3 + aggregator mainnet CAs on the official Blockscout (`explorer.arc.io`, not arcscan).
- **Plan:**
  1. Enumerate all mainnet CAs with explorer links (done, see chat + `MAINNET_CONTRACTS.md`).
  2. Check on-chain verification status per address (done via cloudflared session + `cf-access-token` header).
  3. Submit verifications for anything unverified (exact solc/optimizer/evmVersion/constructor args from deployment records).
- **Touches (expected):** `achswap-agg/scripts/verify-mainnet.js`, `MAINNET_CONTRACTS.md` (both committed as `ca47ce6`, pushed to `origin/codex/aggregator-v3`; CONTEXT.md itself uncommitted per repo rules)
- **Done means:** Every mainnet CA shows verified on `explorer.arc.io` (12 full + 6 partial accepted or upgraded).
- **Progress:** 18/18 show source+ABI on the explorer as of 2026-09-11: **12 FULL match** (V2Factory, V2Router02, FeeController, Vault, QuoteEngine, ExecRouter, all 6 adapters) and **6 PARTIAL** (V3Factory, V3Router, V3QuoterV2, V3PositionManager, V3TickLens, V3Migrator — exactly the solc-0.7.6 / `bytecodeHash:none` set). 2026-09-12: standalone `AchArcNativeUsdcAdapter` `0x097d6546db9fba2F908A88eE30FC870eb55fde90` (`arcMainnet-arc-native-adapter.json`, block 18781997) found unverified, proven byte-exact locally (`aecb9c35` build-info), submitted via `verify-mainnet.js` (added as `NativeUsdcAdapter` entry) → **FULL match**. Tally now 13 full + 6 partial across 19 mainnet CAs.
- **Still todo:** Upgrade the six V3 partials to full — blocked on explorer-side 0.7.6 handling (see below). Nothing further actionable via API.
- **Open questions:**
- **Blocked on:** Explorer ops (Circle). Evidence the six partials are NOT our data: (1) local creation bytecode + ABI-encoded ctor args from the submitted Standard JSON inputs are byte-identical to the on-chain creation inputs for all six (`Temp/opencode/dex-creation-check.js` — 6× FULL-CREATION-MATCH); (2) a correct verifier must therefore grade full; (3) flipping the input's metadata to default did not change the verdict, so the worker does not reproduce legacy-solc metadata (or lacks the exact 0.7.6 build) — same API limitation class as the known `verifysourcecode` "Missing codeformat field" breakage on these instances.
- **How it was implemented:** `achswap-agg/scripts/verify-mainnet.js` (MODE=status/submit, SUBMIT_CONFIRM gate, ONLY_CONTRACT + POLL_TRIES env, polls `/smart-contracts/` for true full/partial flags). Submissions use Standard JSON Input verbatim from Hardhat build-info files via `POST .../verification/via/standard-input` with the JSON as a `files[0]` part (a bare `files` part is ignored with "JSON files not found"; the `standard-json-input` route name does not exist on this instance). Access via machine `cloudflared` session (`cloudflared access token -app=https://explorer.arc.io` → `cf-access-token` header); the earlier pasted JWT was rejected in 5 transports. Key discovery: deployment-time compiles covered exactly the dirty-file import closure (UniV4Adapter went FULL from a 3-file input while the 45-file full input errored without verdict), so the script submits per-contract transitive closures. Ctor args proven on-chain for all 6 adapters before submitting (`Temp/opencode/ctor-check.js`, 6× match).
- **Completed on:**

## Work still intentionally pending

- Frontend ABI/address/signature integration was not performed in this contract phase.
- RWA contracts were not modified in this contract phase.
- Additional external routers and custom wrapper addresses have not yet been supplied. Inspect them first, then add each source with the correct model, native asset, and liquidity domain.
- V4 needs real reviewed pool keys and liquidity.
- Current testnet admin and fee recipient are the deployer address. A production launch should move ownership and fee receipt to reviewed multisig/timelock accounts.
- This is hardened and tested code, not a substitute for an independent external audit before mainnet value is at risk.
