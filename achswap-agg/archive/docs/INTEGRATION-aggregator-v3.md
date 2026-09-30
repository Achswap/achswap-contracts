# AchSwap Integration Guide

Read [`CONTEXT.md`](CONTEXT.md) first. This guide covers the current aggregator-v3 frontend and relayer migration.

## Required migration

The current deployment is ABI-breaking relative to the older aggregator/gasless release.

1. Export fresh ABIs from `achswap-agg/artifacts/src`.
2. Load addresses from `achswap-agg/deployments/arcTestnet-aggregator-v3.json`.
3. Use EIP-712 domain version `2` for `AchSwapGasless`.
4. Add `uint16 maxFeeBps` to every gasless request.
5. Use final-net `amountOutMin`: after protocol fee and output-token transfer tax.
6. Prefer `swapWithSourceMaskAndMaxFee` for wallet-submitted aggregator swaps.

Current Arc Testnet contracts:

| Contract | Address |
|---|---|
| FeeController | `0x83A818d52239F035fE1A0654b76440d74607227d` |
| Vault | `0x77F9f4aa5F3A5DC13e995C6cdB5ee77fedD11A19` |
| QuoteEngine | `0x8446370Edc5605E2B52Bd99A751cdC13440BbCf6` |
| ExecutionRouter | `0xB7C10E6C9995021D5BEbd589d75BBa74f5f89977` |
| Gasless | `0xe08A2c51a29E199923b5aaC975d9E45e9a6DE9F0` |

## Currency conventions

- Public aggregator APIs use `address(0)` for raw native USDC.
- Arc canonical ERC20/native interface is `0x3600000000000000000000000000000000000000`, 6 decimals.
- Raw native value uses 18-decimal units.
- Never use `0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE` as a token. It is an explorer-visible native transfer event emitter.
- Current wrapped primary sources use WUSDC `0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA`.

## Quotes and source selection

Read the adapter registry instead of permanently hardcoding indexes:

```text
adapterCount()
adapters(index)
adapterMetadata(index)
adapterLiquidityDomain(index)
```

Current primary indexes are V2 `0`, V3 `1`, V4 `2`, but later sources append dynamically.

For up to eight reviewed independent sources:

```text
quoteNetWithOptions(tokenIn, tokenOut, amountIn, sourceMask, maxSplits)
```

Recommended serverless optimizer:

1. Quote each active adapter for the requested amount.
2. Sort by output.
3. Keep the best adapter per `liquidityDomain`.
4. Keep at most eight candidates.
5. Search split ratios in the frontend or call the quote engine with the reduced mask.
6. Simulate the final execution transaction.

This avoids a central pricing server and prevents overlapping adapters from being treated as independent liquidity. `scripts/benchmark-routes.js` is the reference implementation.

For fee-on-transfer tokens, quote results do not reveal the tax. Use execution simulation and a conservative final-net minimum.

## Wallet-submitted execution

Preferred method:

```text
swapWithSourceMaskAndMaxFee(
  tokenIn,
  tokenOut,
  amountIn,
  amountOutMin,
  recipient,
  referrer,
  routeData,
  sourceMask,
  maxFeeBps,
  deadline
)
```

Current fee is read from `AchFeeController.feeBps()`. The initial value is `5`; the contract can never exceed `15`.

The older `swap` and `swapWithSourceMask` remain available and implicitly accept any fee up to the immutable 15-bps maximum.

## Gasless signing

Domain:

```text
name: AchSwapGasless
version: 2
chainId: 5042002
verifyingContract: 0xe08A2c51a29E199923b5aaC975d9E45e9a6DE9F0
```

`SignedExecution`:

```text
uint8 kind
address user
address tokenIn
address tokenOut
uint256 amountIn
uint256 amountOutMin
uint16 maxFeeBps
address recipient
address referrer
uint256 deadline
uint256 nonce
uint256 sourceMask
bytes32 dataHash
uint256 permitNonce
uint256 permitDeadline
```

`AggregatorRequest` adds `uint16 maxFeeBps` after `amountOutMin`.

`V4Request` adds `uint16 maxFeeBps` after `nonce`.

Execution kinds:

```text
Aggregator = 0
V2 = 1
V3Single = 2
V3Multi = 3
V4 = 4
```

For aggregator-kind requests:

- `sourceMask` must be nonzero.
- `data`/`routeData` is the encoded aggregator route.
- The execution router charges the fee once.

For direct kinds:

- `sourceMask` must be zero.
- Output is first measured by the gasless contract, then the fee is credited to the vault, then final output is delivered.
- The signed minimum is enforced after fee and output-token tax.

The new gasless contract has a separate Permit2 allowance from every old deployment. A user's token approval to Permit2 may already exist, but Permit2's spender allowance for the new gasless address must also exist or a Permit2 signature must be supplied.

## Native and custom-wrapper router support

When adding a router, identify:

- V2 standard vs fee-on-transfer swap methods;
- V3 legacy vs Router02 calldata;
- factory/quoter relationship;
- custom wrapper address and denomination;
- canonical-native behavior;
- underlying liquidity domain.

Use:

```text
npm run inspect-router:arc
npm run add-source:arc
npm run benchmark:arc
```

Deploy a wrapped adapter for a 1:1 wrapper. Deploy an Arc-native adapter for the verified canonical `0x360...` representation with scale `1e12`. Do not point a generic wrapped adapter at a scaled/exchange-rate wrapper without a dedicated conversion implementation.

## V4

The current V4 adapter is deployed but has no registered pool keys. The current PoolManager is `0xa45Cfe5eAc143De3Df3f028AA3799C2f24420619`.

Only register pools that:

- exist and are initialized on that exact manager;
- have reviewed tokens and liquidity;
- have a zero hook or an explicitly reviewed/allowlisted hook.

Pool registration does not create liquidity.

## RWA

RWA remains a separate subsystem and was not changed during aggregator-v3. Do not merge its standalone adapter ABI with the aggregator `IAdapter` ABI. Use its own deployment record and tests when updating the frontend RWA path.

## Validation before release

```text
cd achswap-agg
npm test
npm run smoke:arc
```

The current suite has 37 passing aggregator/gasless tests. A live 0.01-USDC gasless native-to-ACHS swap passed in transaction:

`0x03a7b1eb3a2913e7c512a222fb6e260c41708f3538fa00d3e1ec867ff166b026`

Do not update frontend production addresses until the new ABIs, EIP-712 v2 payload, quote flow, and Permit2 spender approval have all been tested together.
