# AchSwap aggregator (release 2026-10)

The aggregator is one contract, **AchRouteExecutor**, and five execution adapters. It executes an
exact-input plan across any number of splits and hops, charges one protocol fee on the final
output, pays the user, and enforces the user's minimum on the balance the user actually
received. It discovers nothing and holds nothing between transactions: plans are computed off
chain and every transaction brings its own funds.

Arc mainnet (chain 5042). Record: `deployments/arcMainnet-aggregator.json`.

| Contract | Address |
| --- | --- |
| AchRouteExecutor | `0x1B844738455b8060D12839331b35893526E9d314` |
| Adapter 1 · AchNativeAliasAdapter | `0x42fc88372cf10aec294Cc5B18B4E8dfE992E9621` |
| Adapter 2 · AchV2PairExecutionAdapter | `0x5Bb3251A2d803751d179f717e2df1739a3e01fD1` |
| Adapter 3 · AchV3PoolExecutionAdapter | `0xb9b9Ab2daee19b4DD2aB3194ae578605A5F4bffD` |
| Adapter 4 · AchV4HookExecutionAdapter | `0x74A60d5aAA7515b199Ce4aAd4E6D2eB7f25F0E16` |
| Adapter 5 · AchLunyaPoolExecutionAdapter | `0x4383d30E2EFb44aDB8Af8f05754963df93388c88` |
| Adapter 6 · AchVirtualsBondingAdapter | `0x416660F95772Eb502E1B3E18025477EAF551c106`: scheduled 2026-10-03, activatable from 2026-10-05 05:06:45 UTC |

All six are source-verified on arc.etherscan.io (exact match, constructor arguments included) and
their runtime bytecode equals this checkout's build with immutables masked
(`scripts/check-aggregator-bytecode.js`). The executor and every adapter were registered before
activation, so all five adapters were live from the first block of the release.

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

`route` is `abi.encode(uint8 version = 1, Branch[] branches)`:

```solidity
struct Branch { uint256 amountIn; Step[] steps; }
struct Step   { uint16 adapterId; address tokenOut; bytes data; }
```

Rules the executor enforces before it moves anything:

- The encoding must be canonical (re-encoding the decoded route gives the same bytes), at most
  24,576 bytes, 8 branches, 8 steps per branch, 32 steps in total, 2,048 bytes per step payload.
- Branch inputs sum exactly to `amountIn`; every branch starts at `tokenIn` and ends at
  `tokenOut`; no step outputs its own input; every step names an active adapter.
- `feeConfigVersion` matches the live fee configuration, so a fee change can never apply to a
  plan built before it.

Then, in one transaction: pull the input (the executor's balance must rise by exactly
`amountIn`, so taxed inputs revert), run each branch's steps in order, measure each step's output
as the executor's own balance change (an adapter's return value is ignored), add the branch
outputs, take the protocol fee and the partner fee from the total, pay the recipient, and require
the recipient's measured increase to be at least `minNetAmountOut`. Anything left over from this
call (never older balances) is refunded to the caller. Any failure reverts everything.

## Adapters

Every adapter is callable only by the executor, sends its output only to the executor, consumes
its input exactly, and is fixed at construction (no admin can repoint a factory or selector).
Step payloads:

| Id | Adapter | Step `data` | What it trades |
| ---: | --- | --- | --- |
| 1 | AchNativeAliasAdapter | empty | Native USDC ↔ `0x3600` USDC. On Arc these are one balance at 18 and 6 decimals; the adapter converts by exactly 10¹². |
| 2 | AchV2PairExecutionAdapter | `abi.encode(address factory)` | The factory's own `getPair` for the two tokens. Output uses the factory's fixed fee in the pair's own integer formula, so an understated fee can only revert. |
| 3 | AchV3PoolExecutionAdapter | `abi.encode(address factory, int24 key)` | The factory's own `getPool` for the sorted pair and key: the fee for fee-keyed factories (Uniswap V3 and forks), the tick spacing for Slipstream. |
| 4 | AchV4HookExecutionAdapter | `abi.encode(PoolKey key, bool zeroForOne, uint160 priceLimit, bytes hookData)` | Uniswap V4 pools with or without hooks, through the PoolManager's unlock/settle/take flow. |
| 5 | AchLunyaPoolExecutionAdapter | `abi.encode(address factory, uint8 poolType)` | The Lunya factory's own `getPool(token0, token1, poolType)`. |
| 6 | AchVirtualsBondingAdapter (scheduled) | `abi.encode(address bonding)` | Virtuals launch curves: a launch token against VIRTUAL, through Virtuals' own Bonding `buy`/`sell`, while the curve exists in the configured factory. |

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
  asset VIRTUAL `0x8c4252c87081c88c6ad57d6dd97e1cafebf842b7`. The deploy script checks that they are wired
  to each other this way before deploying.

### Virtuals curves (id 6)

A Virtuals launch token trades against VIRTUAL on its own curve until it graduates to a Uniswap V2
pair (adapter 2 then). The adapter only accepts a step whose payload is the configured Bonding
address and whose tokens are VIRTUAL and a token with a curve in the configured factory. It
approves the FRouter, which pulls the input, for exactly the input, calls Bonding's `buy` or `sell`
with no minimum (the executor enforces the user's minimum on the final output), resets the
approval to zero, requires the whole input consumed, and sends the measured output to the
executor. Launch status, graduation and the taxes (1% each way, plus a decaying anti-sniper tax
right after launch) are Bonding's: a curve that is not trading reverts there. The router quotes
a curve only when it is trading, without anti-sniper tax, and never with a buy that would reach
the graduation threshold.

### Callback safety (ids 3 and 5)

A concentrated pool pays out first and then calls back for the input. The adapter records the
swap in transient storage and accepts exactly one callback: from the pool being swapped, with that
factory's callback selector, while that swap is running, and only when the pool asks for the full
input and has paid a positive output. It then transfers exactly the input. Any other caller,
selector, repeat or partial fill reverts.

### V4 and hooks (id 4)

The swap runs inside `PoolManager.unlock`. The callback is authenticated by the manager's address
and a hash of the exact callback payload, which is cleared before any external interaction. The
swap must consume exactly the input and produce a positive output; the manager itself requires
every balance to be settled before `unlock` returns. Any hook may run unless the owner has denied
it (`setHookDenied`, effective immediately); a hook cannot make a user receive less than their
signed minimum, because the executor measures the final output.

## Native USDC

Arc's gas token and the `0x3600` ERC-20 are the same USDC balance. A swap may pay USDC as
`msg.value` (`tokenIn = address(0)`, 18-decimal units) and start each branch with an alias step
(id 1) to `0x3600`; no approval is needed. The executor treats native and `0x3600` as one reserve
when it protects pre-existing balances, and rounds native inputs down to whole 6-decimal units
per step, refunding any sub-unit remainder.

## Fees

- Protocol fee: `grossOut × protocolFeeBps / 10000`, once per swap, on the final output, paid to
  `feeConfig().protocolFeeRecipient`. Maximum 100 bps (immutable).
- Partner fee (optional, per call): same formula with `partner.bps`, maximum 100 bps, paid to
  `partner.recipient`.
- Both are paid before the user, and the user's minimum is checked on what the user received
  after them, so a fee paid back to the user never satisfies the minimum.

## Administration

| Action | Delay |
| --- | --- |
| Pause | Immediate (`pause()`); `activate()` resumes |
| Disable an adapter id | Immediate, permanent for that id |
| Add an adapter | 2 days (`scheduleAdapter` → `activateAdapter`, the second callable by anyone) |
| Raise the protocol fee | 2 days, capped at 100 bps; lowering is immediate |
| Change the fee recipient | 2 days, and the new recipient must accept |
| Deny a V4 hook | Immediate (adapter 4 owner) |
| Transfer ownership | Two-step; renouncing is disabled |

Ids are never reused or repointed. The owner cannot move user funds: the executor pulls only from
`msg.sender`, only the amount of the call being executed, and holds nothing afterwards.

## Operations

From `achswap-agg` (network `arcMainnet`, key from `PRIVATE_KEY`):

```bash
# Deploy the release (dry run by default; LIVE=YES broadcasts; resumable from the record)
npx hardhat run scripts/deploy-aggregator.js --network arcMainnet
# Source verification (ETHERSCAN_API_KEY)
node scripts/verify-aggregator.js
# Read-only: deployed bytecode and live configuration match this checkout and the record
npx hardhat run scripts/check-aggregator-bytecode.js --network arcMainnet
# Gasless executor wiring (STEP=CONNECT, default) and retirement of the previous stack (STEP=RETIRE)
npx hardhat run scripts/configure-aggregator.js --network arcMainnet
# Adapter 6 (Virtuals): deploy and schedule; two days later ACTIVATE=YES; dry run without LIVE=YES
LIVE=YES npx hardhat run scripts/deploy-virtuals-adapter.js --network arcMainnet
RECORD=deployments/arcMainnet-virtuals-adapter.json node scripts/verify-aggregator.js
# Ownership to the treasury Safe (after anything that still needs the owner key)
LIVE=YES npx hardhat run scripts/transfer-ownership-to-safe.js --network arcMainnet
```

A fork rehearsal of any of these runs on a local Arc fork with `FORK_ARC=1 ARC_RPC_URL=<rpc>` and
no `--network` (the deployment also needs `LIVE=YES` there). On a fork the scripts send as the
owner by impersonation and write no deployment record. The app lists an adapter in its
`shared/deployment-config.js` only after activation; its router routes an adapter only once listed.

## Tests

`npx hardhat test` (live contracts only): executor accounting, fees, splits, reverts, reentrancy,
timelocks and admin (`route-executor*.test.js`), every adapter including callback attacks and taxed
tokens (`direct-pool-adapters.test.js`, `lunya-adapter.test.js`, `virtuals-adapter.test.js`), the gasless
executor and the native USDC helper. `virtuals-fork.test.js` (`FORK_ARC=1`) schedules and activates
adapter 6 on an Arc fork and buys and sells a live launch token through the live executor: the
output equals the curve's own `getAmountsOut`. Before the release, the adapters were also created inside `eth_call` against live pools
(`src/execution/test/Live*Harness.sol`): every swap paid exactly the pool's own quote.

## Previous stack

The aggregator-v3 contracts (quote engine, execution router, fee controller, fee vault and their
adapters), the first route executor with its router-based adapters, the multi-hop router, the
exact-output quoter and the first two gasless executors are retired. Their sources, tests and
scripts are in `archive/`; addresses and status are in `MAINNET_CONTRACTS.md`.
