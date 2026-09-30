# AchSwap Aggregator — Security Review (October 2026)

Release: aggregator 2026-10 on Arc mainnet (chain 5042). Date: 2026-10-01.

## Summary

No critical or high-severity issue was found in the contracts of this release: no path for a third
party to move a user's funds, to make a swap pay the user less than their signed minimum, to charge
the protocol fee more than once, or to execute through an unregistered contract. The review
records one medium operational finding (administration on a single key, kept by the owner's
decision for this release), two low findings and three informational notes.

This is an internal review of the listed source files and their deployment. It is not a guarantee
of safety and not an external audit. No contract was changed as a result of it; no live swap was
signed or sent (execution evidence comes from `eth_call` simulations and local tests).

## Scope

| Contract | Address | Source |
| --- | --- | --- |
| AchRouteExecutor | `0x1B844738455b8060D12839331b35893526E9d314` | `src/AchRouteExecutor.sol` |
| AchNativeAliasAdapter (id 1) | `0x42fc88372cf10aec294Cc5B18B4E8dfE992E9621` | `src/execution/AchNativeAliasAdapter.sol` |
| AchV2PairExecutionAdapter (id 2) | `0x5Bb3251A2d803751d179f717e2df1739a3e01fD1` | `src/execution/AchV2PairExecutionAdapter.sol` |
| AchV3PoolExecutionAdapter (id 3) | `0xb9b9Ab2daee19b4DD2aB3194ae578605A5F4bffD` | `src/execution/AchV3PoolExecutionAdapter.sol` |
| AchV4HookExecutionAdapter (id 4) | `0x74A60d5aAA7515b199Ce4aAd4E6D2eB7f25F0E16` | `src/execution/AchV4HookExecutionAdapter.sol` |
| AchLunyaPoolExecutionAdapter (id 5) | `0x4383d30E2EFb44aDB8Af8f05754963df93388c88` | `src/execution/AchLunyaPoolExecutionAdapter.sol` |

Plus `src/execution/ExecutionAdapterBase.sol` and `src/interfaces/IShared.sol`. The executor, the
adapter base and the native alias adapter are byte-for-byte the sources covered by the
2026-09-21 review (`SECURITY-REVIEW.md`); the four direct-pool adapters are new to this review.

Out of scope: the off-chain router and application, the gasless executor (reviewed separately),
the DEX pools and factories the adapters call, token contracts, V4 hooks, and the Safe.

## Deployment checks

- All six contracts deployed from the release script with a preflight (Safe threshold and owners,
  native alias behaviour, every factory and the PoolManager present, Lunya factory resolving known
  pools, gas-price cap) and a full rehearsal on a local Arc fork first.
- Runtime bytecode equals this checkout's compiled artifacts with immutable ranges masked, for all
  six, after a clean rebuild of the reduced source tree (`scripts/check-aggregator-bytecode.js`).
- Constructor-fixed values read back as intended: executor address in every adapter; V2 fees
  (997/1000 for all five factories); each concentrated-pool factory's key mode and callback
  selector; the V4 PoolManager and owner; the Lunya factory and callback selector; the native
  alias and scale (10¹²).
- Executor state: fee 25 bps to `0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0` (Safe, 2-of-3), fee
  configuration version 1, adapters 1–5 active, initialized (timelock-free registration closed),
  not paused. No fee, recipient or adapter change is pending.
- Source verification on arc.etherscan.io: exact match with constructor arguments for all six.

## Findings

| ID | Severity | Finding |
| --- | --- | --- |
| M-01 | Medium, operational | Administration is held by one externally owned key |
| L-01 | Low, policy | Any V4 hook executes unless denied |
| L-02 | Low, accounting | Taxed output tokens reduce fee receipts below the nominal amounts |
| I-01 | Informational | Tokens sent directly to the contracts cannot be recovered |
| I-02 | Informational | Adapters trust their configured factories' pool lookups |
| I-03 | Informational | Pool fee modules and plugins can reprice within a transaction |

### M-01 — Administration is held by one externally owned key

The executor and the V4 adapter are owned by `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`. With that
key an attacker could pause the executor, disable adapters, deny V4 hooks, and schedule an adapter,
a fee increase (capped at 1%) or a new fee recipient, each subject to the two-day delay (and the
recipient's own acceptance). The key cannot move user funds: the executor only pulls from the
caller of the current transaction and holds nothing between transactions. Losing the key removes
incident response. The owner kept this arrangement for the release.

Recommendation: move both roles to the Safe with the two-step transfer (`transferOwnership`, then
`acceptOwnership` from the Safe), and monitor `AdapterScheduled`, `ProtocolFeeScheduled`,
`FeeRecipientScheduled`, `PauseSet` and `HookDenied` events.

### L-01 — Any V4 hook executes unless denied

Adapter 4 runs a pool with any hook unless the owner has denied it. Which hooks the aggregator
quotes is decided off chain. A hook can change a swap's price or fail it; it cannot make the user
receive less than their signed minimum (the executor measures the output), and it affects only
routes that name that pool key. Denial takes effect immediately.

Recommendation: keep quoting limited to hooks whose behaviour is modelled and verified before each
quote, and use `setHookDenied` for incident response.

### L-02 — Taxed output tokens reduce fee receipts

Unchanged from the previous review. The executor checks its own balance debit when paying fees, not
the recipients' credit, so an output token that taxes transfers delivers less to the Safe and to a
partner than the `Executed` event reports. The user's receipt is measured and bounded by the
minimum, so users are not affected. Routes for taxed tokens are not offered by the aggregator.

### I-01 — Tokens sent directly to the contracts cannot be recovered

There is no sweep or rescue function. Balances present before a swap are protected (the executor
refunds only what the current call left behind), so direct transfers are locked rather than
exploitable. This is intentional: a rescue function would be a new administrative power.

### I-02 — Adapters trust their configured factories' pool lookups

Adapters 2, 3 and 5 trade only on the pool their configured factory returns for the pair and key,
and those factories are fixed at construction (each was fingerprinted on live pools). A factory
that returned a hostile pool could deliver too little output; the executor's final minimum would
revert the swap. Adding a factory requires a new adapter behind the two-day delay.

### I-03 — Pool fee modules and plugins can reprice within a transaction

Some Slipstream fee modules, Lunya plugins and V4 dynamic-fee pools change their fee after a swap,
including within the same transaction. Execution stays bounded by the user's minimum; plans that
reuse such a pool in two branches can deliver less than modelled and revert. Plans should use
each such pool once (the aggregator's router does).

## Properties checked

**Funding and accounting.** Only `msg.sender` funds a swap and only by `amountIn`; native input must
equal `msg.value`. The executor's balance must rise by exactly `amountIn` (taxed inputs revert).
Branch inputs must sum to `amountIn`, each branch must end in `tokenOut`, and each step's output is
the executor's measured balance change. Pre-existing balances are never spent or paid out; native
USDC and `0x3600` share one reserve. The user's minimum is checked on the recipient's measured
increase after fees.

**Fees.** One protocol fee and one optional partner fee, each on the final gross output, each capped
at 100 bps, paid before the user. `feeConfigVersion` must match, so a fee change cannot apply to an
older plan.

**Calls and callbacks.** No arbitrary call target or delegatecall; only active registry ids execute,
ids cannot be repointed or reused. Adapters accept calls only from the executor and send output only
to it. Concentrated-pool adapters (3, 5) accept exactly one callback, from the pool being swapped,
with the factory's selector, during that swap, only for the full input after a positive output, then
pay exactly the input; state lives in transient storage and is cleared. The V4 adapter authenticates
the PoolManager and a hash of the exact callback payload, clears it before external interactions,
requires exact input consumption and positive output, and the manager enforces full settlement.

**Administration.** New adapters and fee increases wait two days; fee recipient changes wait two days
and need the recipient's acceptance; bootstrap registration closed at activation; ownership is
two-step and cannot be renounced; pause and adapter disablement are immediate.

## Evidence

- `npx hardhat test`: 93 passing, covering executor accounting, fees, splits, reverts, reentrancy,
  timelocks and administration; every adapter in both directions and pool types; every callback
  attack (wrong sender, pool calling outside its swap, wrong or another fork's selector, replay,
  partial fill, sign flip, missing callback); taxed tokens; and split routes across adapters.
- Before deployment, the adapters were created inside `eth_call` against live pools: every swap paid
  exactly the pool's own quote.
- After deployment, routes through the deployed executor were executed as `eth_call` at their quote
  block across V2 pairs, V3 and Slipstream pools, V4 pools, Lunya and native USDC in and out; each
  reproduced its quoted output exactly.

## Recommendations, in order

1. Move executor and V4 adapter ownership to the Safe (M-01).
2. Pause the previous route executor, execution router and old gasless executors, and remove them
   from the gasless executor's allowlists, once the application uses this release.
3. Keep hook quoting limited to verified hook behaviour (L-01).
4. Re-review before any new adapter is scheduled; this executor is not upgradeable, so code changes
   mean a new adapter id or a new release.
