# Integrating with AchSwap swaps

Two ways in: the quote API (recommended), or AchRouteExecutor directly with a plan you already
have. Addresses: [`MAINNET_CONTRACTS.md`](MAINNET_CONTRACTS.md). Contract details:
`achswap-agg/docs/aggregator.md`.

## Quote API

`POST /api/quote` compares AchSwap's router with KyberSwap and LI.FI and returns the best net
output. Calls from other origins need an API key (`Authorization: Bearer <key>` or
`x-quote-token: <key>`).

```json
{ "chainId": 5042, "tokenIn": "0x…", "tokenOut": "0x…", "amountIn": "1000000",
  "slippageBps": 50, "sources": ["achswap", "kyber", "lifi"], "wallet": "0x…" }
```

- Amounts are in the token's base units; USDC is `0x3600…0000` (6 decimals).
- `wallet` is required when `lifi` is included (its calldata is per address).
- Exact output: `"tradeType": "EXACT_OUT"`, `"amountOut"` instead of `"amountIn"`, and
  `"sources": ["achswap"]`. The response's `amountInQuoted` is the smallest input that reaches the
  output; `amountIn` is what the transaction spends (that input plus the slippage allowance), and
  `amountOut` is guaranteed on chain.

`POST /api/quote/build` with `{ quoteId, wallet, recipient?, slippageBps }` returns `to`, `data`,
`value`, the address to approve (if any), `minAmountOut`, `deadline` and, for AchSwap routes, a
simulation of that exact transaction from the wallet. Quote ids expire after about 10 seconds.

## Calling AchRouteExecutor directly

```solidity
execute(
  (address tokenIn, address tokenOut, address recipient, uint256 amountIn,
   uint256 minNetAmountOut, uint256 deadline, uint64 feeConfigVersion) request,
  (address recipient, uint16 bps) partner,   // (address(0), 0) for none; at most 100 bps
  bytes route                                 // abi.encode(uint8(1), Branch[])
) payable returns (uint256 netAmountOut)
```

- Approve the executor for `amountIn` of `tokenIn`, or send native USDC as `msg.value` with
  `tokenIn = address(0)`.
- Read `feeConfig()` and pass its `version`; a fee change invalidates older plans instead of
  charging a different fee.
- `minNetAmountOut` is checked on what `recipient` actually receives after all fees.
- Step payloads per adapter id are in `achswap-agg/docs/aggregator.md#adapters`. Use each pool at
  most once per plan when its fee can change within a transaction (Slipstream fee modules, Lunya
  plugins, V4 dynamic fees).
- Tokens that tax or rebase on transfer revert on input and are not supported.

## Gasless

Sign one Permit2 `PermitWitnessTransferFrom` with the swap as witness (types in
`achswap-agg/docs/sponsored-executor-v3.md`) and submit it to the relay. Supported inputs: USDC,
EURC, cirBTC. Targets: KyberSwap, LI.FI and AchRouteExecutor.
