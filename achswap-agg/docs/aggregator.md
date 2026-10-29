# AchSwap aggregator (AchRouteExecutorV2, 2026-10-20)

The aggregator is one contract, **AchRouteExecutorV2**, and five execution adapters. It executes an
exact-input plan across any number of splits and hops, charges one protocol fee on the final
output, pays the user, and enforces the user's minimum on the balance the user actually
received. It discovers nothing and holds nothing between transactions: plans are computed off
chain and every transaction brings its own funds.

It replaces **AchRouteExecutor** (release 2026-10) with the same sources, fee, limits,
administration and `Executed` event, and executes the same routes for **~22% less gas** with
identical output: 77 production plans run through both on mainnet state, median 861k → 646k gas,
12-35% less on every plan (`reports/gas/route-executor-v2-before-after.md`).

Arc mainnet (chain 5042). Record: `deployments/arcMainnet-route-executor-v2.json`.

| Contract | Address |
| --- | --- |
| AchRouteExecutorV2 | `0xF69036De0e32566CfF7C79c29229D441cdE3e48E` |
| Adapter 2 · AchV2PairAdapterV2 | `0x7cd4a7379A818e7Cd3C1EBf268C61F2b1CB95036` |
| Adapter 3 · AchV3PoolAdapterV2 | `0x0a32f1222B1142fEEBEda1AD3576F062f68b701c` |
| Adapter 4 · AchV4HookAdapterV2 | `0x3401A0c7E6F24fA48E8F531EB2172C08e4D7B89C` |
| Adapter 5 · AchLunyaPoolAdapterV2 | `0xa358fcde6b34Bb3f3a35F4da3f74C9a096D171B9` |
| Adapter 6 · AchVirtualsBondingAdapterV2 | `0x20d8058bC76093582aAc7D0315381AEB5F6Fa3DE` |
| Adapter 7 · AchV3PoolAdapterV2 (+ Aero CL 2026-10 factory) | `0x8e8F69dd49FcA98fc11EA9fE0c49618a6c04eB34` |

Adapter 7 (2026-10-30, `deployments/arcMainnet-aero-cl-adapter.json`, `scripts/deploy-aero-cl-adapter.js`): adapter 3's
code and its twelve factories plus Aerodrome's 2026-10 CL factory `0x7f83…9751`. Adapter 3's factory list is fixed at
construction and ids are never repointed, so a new factory needs a new adapter id. Scheduled at block 28525091,
activatable from 2026-10-31 19:21:47 UTC.

All six are source-verified on arc.etherscan.io (exact match, constructor arguments included). Every adapter was
registered before activation, so all five were live from the first block, with no two-day wait. The deploy script proved before deploying that each adapter is configured exactly
like the live AchRouteExecutor adapter it replaces, and checked each runtime bytecode against this
checkout's build with immutables masked.

Protocol fee: **25 bps (0.25%) of the output**, paid on every swap directly to the treasury Safe
`0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0` (2-of-3). There is no fee vault and nothing to claim.
Owner (administration only; see [Administration](#administration)): `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`.

## Executing a swap

```solidity
function execute(SwapRequest calldata request, PartnerFeeConfig calldata partner, bytes calldata route)
    external payable returns (uint256 netAmountOut);

struct SwapRequest {
    address tokenIn;          // address(0) = native USDC sent as msg.value
    address tokenOut;         // address(0) = native USDC paid out
    address recipient;
    uint256 amountIn;         // pulled from msg.sender (or equal to msg.value for native input)
    uint256 minNetAmountOut;  // after every fee, measured at the recipient
    uint256 deadline;
    uint64  feeConfigVersion; // must equal feeConfig().version
}
struct PartnerFeeConfig { address recipient; uint16 bps; } // optional, at most 100 bps
```

The signature is AchRouteExecutor's. `route` is packed bytes, read straight from calldata:

```
uint8 version (2) | uint8 branches
per branch: uint128 amountIn | uint8 steps
per step:   uint16 adapterId | address tokenOut | uint16 dataLength | data
```

USDC is carried as the `0x3600` ERC20 in every step (never `address(0)`); with native input the
branch amounts are in its 6-decimal units. `shared/route-executor.js` in the app encodes, decodes
and validates this format.

Rules the executor enforces (any violation reverts the whole transaction):

- The route is consumed exactly (no trailing or missing byte), at most 24,576 bytes, 8 branches,
  8 steps per branch, 32 steps in total, 2,048 bytes per step payload.
- Branch inputs sum exactly to `amountIn` (native: `msg.value / 10¹²`); every branch starts at
  `tokenIn` and ends at `tokenOut`; no step outputs its own input or `address(0)`; every step names
  an active adapter.
- `feeConfigVersion` matches the live fee configuration, so a fee change can never apply to a
  plan built before it.

Then, branch by branch: pull the branch's share of an ERC20 input (the executor's balance must rise
by exactly that amount, so taxed inputs revert), run its steps in order, measure each step's output
as the executor's own balance change, add the branch outputs, take the protocol fee and the partner
fee from the total, pay the recipient, and require the recipient's measured increase to be at least
`minNetAmountOut`. For native input, what is below one 6-decimal unit goes back to the caller.

### How a step runs

The input stays in the executor until a pool asks for it. For each step the executor records, in
transient storage, the adapter running it, the step's input token and amount, and calls the adapter.
The adapter has the executor pay through `pay(token, to, amount)`: the pool in its callback (ids 3
and 5), the pair before its swap (id 2), the PoolManager before `settle` (id 4), or itself where a
protocol pulls from its caller (id 6, and id 4 for a pool on the native currency). `pay` accepts only
the adapter running the step, only that step's input token, never more than what is left of the
step, and the executor requires all of it spent when the adapter returns. Output goes to the executor,
which measures it. There is no transfer into the adapter and back out, and no second measurement in
the adapter.

An ERC20 input is pulled per branch, so the executor never holds more of it than the step it pays: a
token that taxes a transfer into its pool out of whatever else the sender holds (ARGUS into its 1%
Uniswap V3 pool: 1,010 debited for 1,000 sent, nothing extra when the sender holds exactly the amount)
cannot take it from the other branches' input, exactly as AchRouteExecutor's adapters never held more.

## Adapters

Every adapter is callable only by the executor, sends its output only to the executor, spends its
input exactly (through `pay`), and is fixed at construction (no admin can repoint a factory or
selector). Step payloads are AchRouteExecutor's:

| Id | Adapter | Step `data` | What it trades |
| ---: | --- | --- | --- |
| 2 | AchV2PairAdapterV2 | `abi.encode(address factory)` | The factory's own `getPair` for the two tokens (token0 the lower address, as every V2 factory sorts them). Output uses the factory's fixed fee in the pair's own integer formula, so an understated fee can only revert. |
| 3 | AchV3PoolAdapterV2 | `abi.encode(address factory, int24 key)` | The factory's own `getPool` for the sorted pair and key: the fee for fee-keyed factories (Uniswap V3 and forks), the tick spacing for Slipstream. |
| 4 | AchV4HookAdapterV2 | `abi.encode(PoolKey key, bool zeroForOne, uint160 priceLimit, bytes hookData)` | Uniswap V4 pools with or without hooks, through the PoolManager's unlock/settle/take flow. |
| 5 | AchLunyaPoolAdapterV2 | `abi.encode(address factory, uint8 poolType)` | The Lunya factory's own `getPool(token0, token1, poolType)`. |
| 6 | AchVirtualsBondingAdapterV2 | `abi.encode(address bonding)` | Virtuals launch curves: a launch token against VIRTUAL, through Virtuals' own Bonding `buy`/`sell`, while the curve exists in the configured factory. |

Configured factories (fees and callback selectors were fingerprinted on live pools before
inclusion; `scripts/direct-adapter-config.js`):

- **V2 pairs (id 2):** Uniswap V2, AchSwap V2 and three V2 forks, all 0.30%.
- **Concentrated pools (id 3):** Uniswap V3, AchSwap V3, Synthra V3 (two factories), UnitFlow V3,
  three V3 forks, and four Slipstream factories including Aero CL. Each factory carries its swap
  callback selector.
- **V4 (id 4):** the Uniswap V4 PoolManager `0x8366a39CC670B4001A1121B8F6A443A643e40951`.
- **Lunya (id 5):** factory `0x711492DF23F320745de6fD7f0ab9564FDBfeA016`, callback `0xd9c40d3a`.
- **Virtuals (id 6):** BondingV5 `0xe026b7f0fac92f611495fc482c6493b9955ecafa`, FRouterV3
  `0xb0cae8fe86ad8b852bf93825bb878ea5c5af1c89`, FFactoryV3 `0x7841c01489be445dc038201f8d5d21b6052a955e`,
  asset VIRTUAL `0x8c4252c87081c88c6ad57d6dd97e1cafebf842b7`.

### Virtuals curves (id 6)

A Virtuals launch token trades against VIRTUAL on its own curve until it graduates to a Uniswap V2
pair (adapter 2 then). The adapter only accepts a step whose payload is the configured Bonding
address and whose tokens are VIRTUAL and a token with a curve in the configured factory. Bonding
pulls from its caller, so the executor pays the input to the adapter, which approves the FRouter for
exactly the input, calls Bonding's `buy` or `sell` with no minimum (the executor enforces the user's
minimum on the final output), resets the approval to zero, requires the whole input consumed, and
sends the measured output to the executor. Launch status, graduation and the taxes are Bonding's.

### Callback safety (ids 3 and 5)

A concentrated pool pays out first and then calls back for the input. The adapter records the
swap in transient storage and accepts exactly one callback: from the pool being swapped, with that
factory's callback selector, while that swap is running, and only when the pool asks for the full
input and has paid a positive output. It clears the pool slot and has the executor pay exactly the
input to the pool. Any other caller, selector, repeat or partial fill reverts.

### V4 and hooks (id 4)

The swap runs inside `PoolManager.unlock`. The callback is authenticated by the manager's address
and a hash of the exact callback payload (transient storage), cleared before any external
interaction. The swap must consume exactly the input and produce a positive output; the manager
itself requires every balance to be settled before `unlock` returns. Any hook may run unless the
owner has denied it (`setHookDenied`, effective immediately); a hook cannot make a user receive less
than their signed minimum, because the executor measures the final output. A pool on the native
currency (`address(0)`) is settled from the same USDC balance: the executor pays the `0x3600` ERC20
to the adapter, which then holds it as native and settles `amount × 10¹²`; native output is taken
straight to the executor.

## Native USDC

Arc's gas token and the `0x3600` ERC-20 are the same USDC balance. A swap may pay USDC as
`msg.value` (`tokenIn = address(0)`, 18-decimal units): it is already the executor's ERC20 balance,
so no conversion step and no approval are needed; the route splits `msg.value / 10¹²` and the
sub-unit remainder goes back to the caller. Native output (`tokenOut = address(0)`) is paid as
`msg.value`-style native transfer of the net amount; `minNetAmountOut`, `netAmountOut` and the
`Executed` amounts are then in native units.

## Fees

- Protocol fee: `grossOut × protocolFeeBps / 10000`, once per swap, on the final output, paid to
  `feeConfig().protocolFeeRecipient`. Maximum 100 bps (immutable).
- Partner fee (optional, per call): same formula with `partner.bps`, maximum 100 bps, paid to
  `partner.recipient`.
- On native USDC output both are computed in whole 6-decimal units and paid as the `0x3600` ERC20
  (the same balance).
- Both are paid before the user, and the user's minimum is checked on what the user received
  after them, so a fee paid back to the user never satisfies the minimum.

## Administration

| Action | Delay |
| --- | --- |
| Pause | Immediate (`pause()`); `activate()` resumes |
| Disable an adapter id | Immediate, permanent for that id |
| Add an adapter | 2 days (`scheduleAdapter` → `activateAdapter`, the second callable by anyone); before the first activation, immediately (`addInitialAdapter`) |
| Raise the protocol fee | 2 days, capped at 100 bps; lowering is immediate |
| Change the fee recipient | 2 days, and the new recipient must accept |
| Deny a V4 hook | Immediate (adapter 4 owner) |
| Transfer ownership | Two-step; renouncing is disabled |

Ids are never reused or repointed. The owner cannot move user funds: the executor pulls only from
`msg.sender`, only the amount of the call being executed, and holds nothing afterwards.

## Operations

From `achswap-agg` (network `arcMainnet`, key from `PRIVATE_KEY`):

```bash
# Deploy AchRouteExecutorV2 and its adapters (dry run by default; LIVE=YES broadcasts; resumable from the record)
npx hardhat run scripts/deploy-route-executor-v2.js --network arcMainnet
# Source verification (ETHERSCAN_API_KEY)
RECORD=deployments/arcMainnet-route-executor-v2.json node scripts/verify-aggregator.js
# Gasless executor targets (immediate, owner)
EXECUTOR=0x5D5B486D032Da0B9d02651375CEe1107D40bef0b COMMAND=add-target ADDRESS=0xF69036De0e32566CfF7C79c29229D441cdE3e48E CONFIRM=YES npx hardhat run scripts/manage-sponsored-executor.js --network arcMainnet
EXECUTOR=0x5D5B486D032Da0B9d02651375CEe1107D40bef0b COMMAND=add-spender ADDRESS=0xF69036De0e32566CfF7C79c29229D441cdE3e48E CONFIRM=YES npx hardhat run scripts/manage-sponsored-executor.js --network arcMainnet
# Ownership to the treasury Safe (after anything that still needs the owner key)
LIVE=YES npx hardhat run scripts/transfer-ownership-to-safe.js --network arcMainnet
```

The app lists an adapter in its `shared/deployment-config.js`; its router routes an adapter only once
it is listed and active on chain with exactly that implementation.

## Tests

`npx hardhat test` (live contracts only):

- `route-executor-v2.test.js`: the packed route and its malformed forms, `pay` (only the running adapter,
  its token, at most and exactly its amount), native USDC in and out (the sub-unit refund, fees in
  whole units), fees, splits, rollbacks, donated balances left untouched, per-branch pulls against a
  surplus-taxing token, taxed input, reentrancy, timelocks and construction.
- `route-v2-adapters.test.js`: every adapter driven through the executor, including callback attacks,
  unconfigured factories, understated fees, taxed hops, hook denial, partial fills, a V4 pool on the
  native currency, Virtuals buys and sells, and a split multi-hop route across adapters.
- AchRouteExecutor's own suites (`route-executor*.test.js`, `direct-pool-adapters.test.js`,
  `lunya-adapter.test.js`, `virtuals-adapter.test.js`), the gasless executor and the native USDC helper.

Before deploying, the executor and adapters were also deployed inside `eth_simulateV1` on mainnet
state and ran 77 production plans (V2 pairs, V3/Slipstream, V4 with hooks, Lunya, Virtuals; native
USDC on either side) next to AchRouteExecutor in the same simulated block: identical output on all 77.

## Previous executor

**AchRouteExecutor** `0x1B844738455b8060D12839331b35893526E9d314` (record `deployments/arcMainnet-aggregator.json`,
sources `src/AchRouteExecutor.sol` and `src/execution/`) with adapters 1 `AchNativeAliasAdapter`
`0x42fc88372cf10aec294Cc5B18B4E8dfE992E9621`, 2 `0x5Bb3251A2d803751d179f717e2df1739a3e01fD1`, 3
`0xb9b9Ab2daee19b4DD2aB3194ae578605A5F4bffD`, 4 `0x74A60d5aAA7515b199Ce4aAd4E6D2eB7f25F0E16`, 5
`0x4383d30E2EFb44aDB8Af8f05754963df93388c88` and 6 `0x416660F95772Eb502E1B3E18025477EAF551c106` executed every
AchSwap swap from 2026-10-01 to 2026-10-20. Its route was `abi.encode(uint8 1, Branch[])`, checked for
canonical encoding; native USDC went through the alias adapter at the start or end of each branch;
each step transferred the input into the adapter, which re-measured its balances. It stays unpaused
until nothing uses it (then it is paused and removed from the gasless lists, as RETIRE did for the
stack before it).

The aggregator-v3 contracts (quote engine, execution router, fee controller, fee vault and their
adapters), the first route executor with its router-based adapters, the multi-hop router, the
exact-output quoter and the first two gasless executors are retired. Their sources, tests and
scripts are in `archive/`; addresses and status are in `MAINNET_CONTRACTS.md`.
