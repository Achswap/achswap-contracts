# AchSwap route executor v1

## Deployment and configuration

Arc mainnet, chain **5042**. Executor: **0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8**.

- Protocol fee: **25 BPS**, configured by the executor, not the swap caller.
- Protocol recipient: **0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0**, verified on chain as Safe 1.4.1, threshold 2, three owners.
- Partner fee: caller-supplied `(address recipient, uint16 bps)`, independently capped at 100 BPS.
- Current administrator: **0x5820cdcEE868F395eB26fA9b00123f4b7530DC11**, the existing deployer. The fee Safe is not automatically made administrator. Ownership supports two-step transfer to a multisig; renunciation is disabled.
- Immutable Arc native alias: `0x3600000000000000000000000000000000000000`, scale `10^12`.

The public deployment journal is `deployments/arcMainnet-route-executor-v1.json`. It includes all creation and configuration transactions, constructor arguments, creation artifact hashes and deployed runtime hashes. This is a new deployment; existing routers, quote engines and vaults retain their original addresses.

| Adapter ID | Source | Execution contract |
| --- | --- | --- |
| 1 | Uniswap V2 | 0x6E09bA0f592B5b5FCf68345543fC14493D248006 |
| 3 | Uniswap V4 | 0xC3d0C39A45db9f5Cae45015d290533Ddbbf9E4d5 |
| 4 | AchSwap V2 | 0x50aE6e6D358167b252186d400f0449f6823A7144 |
| 8 | Uniswap V3, Router02 | 0x87B23C9160F919ef5AcCB156740bB2d33Cb44F35 |
| 9 | AchSwap V3, legacy router | 0x536598BA24D45597c36E0D93D37E3220258fe1BB |
| 10 | Synthra V3, Router02 | 0x377e0233C3279812C29eDCef086664cc210269B5 |
| 12 | Unitflow V3, legacy router | 0xf808A11DFa2D9488f815Fe1Da64e274aba053B6D |
| 13 | Arc native/USDC interface conversion | 0x4c736E45d92b49Bc998D5407B63F4cd818809460 |

## Execution boundary

```solidity
execute(
    SwapRequest request,
    PartnerFeeConfig partner,
    bytes route
) external payable returns (uint256 netAmountOut);

struct SwapRequest {
    address tokenIn;
    address tokenOut;
    address recipient;
    uint256 amountIn;
    uint256 minNetAmountOut;
    uint256 deadline;
    uint64 feeConfigVersion;
}
struct PartnerFeeConfig { address recipient; uint16 bps; }
struct Step { uint16 adapterId; address tokenOut; bytes data; }
struct Branch { uint256 amountIn; Step[] steps; }
// route = abi.encode(uint8(1), Branch[])
```

Each branch gets an exact input budget. Budgets must sum to the requested input; assign division remainders to the final branch. A step spends the preceding step's measured output. All branches must end in the requested output token. The executor aggregates final outputs, charges fees once, checks the user's net minimum, and refunds this call's residual assets. Failure in any step reverts the entire transaction.

Limits are eight branches, eight steps per branch, 32 total steps, 24,576 route bytes and 2,048 bytes per step. Canonical ABI encoding is required. Branches can use the same adapter repeatedly, and can mix protocols. Independent branches support split-plus-multi-hop. Arbitrary internal split/merge graphs are deliberately not encoded in v1; a future optimizer must produce independent branches or introduce an explicitly versioned execution model.

The executor never invokes a quote or performs pool discovery. It never delegates execution to an adapter and exposes no arbitrary target/selector call interface. Adapter addresses are immutable per ID. Registry additions bind an adapter to this executor. Routers and factories are immutable in each execution adapter.

## Adapter payloads

| Adapter | Typed payload | Constraints |
| --- | --- | --- |
| V2 | `abi.encode(address[] path)` | 2–5 tokens, no cycles, every pair exists in configured factory; standard exact-input router call |
| V3 | `abi.encode(uint24 fee)` | Exactly one pool per step; fixed factory; router model 1 or 2 fixed at deployment |
| V4 | `abi.encode(PoolKey, bool zeroForOne, uint160 priceLimit, bytes hookData)` | Fixed manager; currencies must match endpoints; positive valid tick spacing; runtime hook allowlist |
| Aerodrome classic | `abi.encode(Route[] routes)` | Stable/volatile flag and fixed factory per edge, continuity, bounded hops; no Slipstream assumption |
| Native alias | `0x` | Only native zero-address ↔ configured canonical USDC |

V4's payload is four ABI arguments, not one dynamic tuple wrapping those arguments. Keys do not need on-chain registration in this adapter. Nonzero hooks require explicit allowlisting; revoking a hook immediately prevents its execution. The callback is authenticated by manager address and a one-use context hash. Exact input must be consumed and the manager must complete unlock with settled currency deltas.

V2/V3/Aerodrome use prefunded ERC20 input and exact temporary router approval, cleared after execution. Input balance checks reject partial fills. V3 uses one pool per step to avoid intermediate balances stranded in a router. Adapters always send output to the executor. Their return values do not determine executor accounting; measured balance changes do.

The classic Aerodrome adapter is implemented and unit-tested, but is not deployed or enabled. Integration approval and verified Arc router/factory addresses are still required. Adding it needs a new adapter ID and delayed registration, not an executor modification. Slipstream is concentrated liquidity and must be evaluated separately against the actual router ABI.

## Fees and accounting

For total measured final output `G`:

```
protocol = floor(G * protocolFeeBps / 10000)
partner  = floor(G * partner.bps / 10000)
net      = G - protocol - partner
```

The two fees are independently calculated against the same gross output. Neither compounds on the other. With protocol 25 BPS and partner 15 BPS, gross 10,000 units produces protocol 25, partner 15, user 9,960. Both caps are enforced on chain. Zero disables that fee completely. Tiny amounts may round a nonzero fee to zero; no minimum fee exists.

Final-output charging keeps the route's entire input available for liquidity optimization. One final accounting boundary prevents multiplying fees over hops, sources or split branches. Charging input instead would also work but would require every route allocation to use a post-fee input and would complicate small-input split rounding and native conversion.

Protocol fees transfer directly to the Safe; there is no vault call or credit ledger. No adapter charges either aggregator fee. Protocol pool fees still apply normally. A partner recipient is validated only when its BPS is nonzero. Zero address, executor and registered adapters are forbidden as nonzero-fee recipients. A partner may equal the user or Safe; those fee transfers never satisfy the user's separate net-output minimum.

Root ERC20 receipt must equal the requested input. Adapter prefunding and consumption must be exact. Final ERC20 slippage uses the recipient's actual balance increase. Arbitrary rebasing/taxed tokens are not guaranteed compatible; fee-on-transfer quotes retain the legacy execution path. Existing balances are snapshotted and cannot fund a successful new swap. Only positive residuals attributable to the current transaction are refunded. Old donations are protected, not swept by callers; v1 intentionally has no unrestricted rescue function.

Native value must equal the input exactly. Arc native and canonical ERC20 USDC are two decimal representations of one balance, not independent assets. The executor protects the raw native reserve once. Native input to each step is rounded down to whole canonical units; residual sub-unit native dust is refunded. Explicit adapter 13 steps perform conversion. See [Arc's native-USDC accounting documentation](https://www.arc.io/blog/usdc-for-every-action-how-arc-simplifies-building-onchain).

## Administration and emergency behavior

- Fee reductions, including zero, are immediate owner actions and cancel pending increases.
- Fee increases require a two-day delay and cannot exceed 100 BPS.
- Every fee/recipient change increments `feeConfigVersion`; an old quote then reverts before funds are pulled.
- Recipient changes require scheduling and acceptance by the new recipient after two days.
- Pause and adapter disable are immediate owner actions. Reactivation is owner-controlled.
- Bootstrap registrations close permanently on first activation. Later additions require two days. Disabled IDs cannot be repointed or re-enabled; use a new ID.
- Ownership transfer requires acceptance by the new owner. Renunciation is disabled on the executor and V4 adapter.
- Partner cap, route bounds, native semantics, adapter routers/factories and V4 manager are immutable.

Adapter whitelisting remains a trust boundary: a malicious approved adapter can misroute newly supplied funds subject to final slippage and reserve checks. Review source and immutable dependencies before scheduling. Allowlisted V4 hooks can affect swap economics; dynamic/return-delta hooks require explicit compatibility testing. Public execution offers no MEV protection beyond deadline and net slippage. Private transaction delivery can be added by the routing service without loosening contract validation.

## AchSwap V3 application integration

Sibling `achswapv3` imports the verified address/source mapping from `shared/deployment-config.js`. A shared typed codec translates eligible legacy-discovered routes to new execution plans. The server reprices selected V2/V3 paths using `quoteOnPath`; for V4 it rejects any change of pool key/direction/price limit. All pricing reads use the selected block. Additional repricing is bounded to eight quote calls and 1.5 seconds; failure returns the original executable legacy quote.

For mixed routes, downstream quantities are repriced from gross upstream output, then the protocol fee is applied once. Legacy split-then-merge legs that cannot be represented as independent branches are kept on the original executor. Legacy multi-hop composition rejects new-plan subquotes so it cannot combine new net amounts with legacy per-leg fees.

The client validates the executor, input, output, amount, source preferences, route limits and fee arithmetic. It checks the live fee version, approves only the configured executor, and estimates the exact transaction before submitting it. Canonical USDC inputs can instead be funded through the native interface by prepending adapter 13 to each branch and scaling input budgets by 10^12, preserving the quoted output and avoiding an approval transaction. If the added conversion steps exceed route limits, funding retains the original ERC20 path. A new-plan failure does not fall back to a differently priced legacy transaction. Gasless execution is not used for these plans. The application's partner tuple is currently zero; external integrations can supply the bounded partner tuple directly.

This is a staged execution migration. Existing feature settings control server search. Native server quoting, exact-output execution, gasless signatures, unsupported taxed tokens and arbitrary split/merge conversion are not newly enabled. Direct protocol routes and unsupported legacy routes retain their previous execution/fee behavior. Changing the new executor's fee does not change old contracts.

## Remaining routing work

The new executor removes contract coupling between discovery and execution; it does not itself make the old search faster. The transitional bridge adds bounded repricing. The full routing redesign still needs a persistent pool graph, block-consistent state cache and optimizer that evaluates gas-adjusted paths locally. Reusing pool state is preferable to enumerating adapters × input amounts × intermediate paths × split ratios through RPC.

Discover V2 `PairCreated`, V3 `PoolCreated` and V4 `Initialize` events from configured factories/managers. Persist chain, manager/factory, block/hash/log index, tokens, fee, spacing and hooks with rollback support. A V4 pool ID is a hash of a complete PoolKey; token pair alone cannot determine unknown fees, spacing or hooks. Use Initialize events as discovery, current state as liquidity validation, and a runtime hook policy as execution eligibility. The executor does not need a pool list.

Optimize candidate simple paths with bounded hops, then allocate input by marginal output across independent liquidity. Price shared pools sequentially in a simulated state or reject overlapping candidates; separate adapters can address the same pool. Include gas, pool fees, output aggregator fees and native conversion rounding. Batch reads with multicall, reuse immutable metadata, and validate only finalists with protocol quoters and full execution simulation.

Do not delete the old vault or redirect its historical balances. Its outstanding claims and old-router references remain valid. Retire old deployment paths only after their callers, signed orders, allowances and liabilities have an explicit migration plan.

## Verification and operation

Release checks: **149 contract tests passed**, three optional fork tests pending; **430 application tests passed**; production application build passed. TypeScript checking reports three pre-existing `DexScreenerPair` property errors in the unrelated `client/src/lib/dex-chart-points.ts`. Ten live simulations passed, including all seven registered DEX sources, split execution with both fees, and mixed V2/V3 hops with native conversion in both directions. `reports/route-executor-release-validation.json` summarizes this evidence. Application code is integrated locally; no hosting deployment was performed.

Local tests cover final-fee accounting, zero/capped fees, deterministic allocation fuzz cases, split failure rollback, exact input consumption, hostile callbacks, callback replay, V4 unsettled exits, hook revocation, native recipients, approvals, seeded balances and delayed administration. The live report `reports/route-executor-live-validation.json` records pinned-block `eth_call` results and gas estimates. These are simulated swaps, not broadcast trades.

`scripts/deploy-route-executor.js` defaults to read-only preflight. Broadcast and activation require their separate script flags. Resume verifies recorded creation bytecode and runtime code hashes; never discard the journal to recover from an uncertain transaction. The script verifies Safe, Arc's alias accounting, source activity and router/factory provenance before deployment.

Before wider rollout, add stateful invariant fuzzing over long random route sequences, malicious-token balance behaviors, shared-pool path simulations, real native V4 liquidity, dynamic-hook cases, indexer reorg recovery and quote/load benchmarks. An independent external audit remains distinct from these implementation reviews and tests.

```mermaid
flowchart LR
    Events[Factory and PoolManager events] --> Graph[Future pool graph and state cache]
    Graph --> Optimizer[Future gas-aware route optimizer]
    Legacy[Current server route search] --> Bridge[Bounded typed route translation]
    Bridge --> Plan[Versioned exact-input execution plan]
    Optimizer --> Plan
    Plan --> Wallet[Wallet validation and simulation]
    Wallet --> Executor[AchRouteExecutor]
    Executor --> Adapters[V2 / V3 / V4 / native adapters]
    Adapters --> Pools[Configured protocol routers and manager]
    Pools --> Executor
    Executor --> Safe[Safe: protocol fee once]
    Executor --> Partner[Optional partner fee once]
    Executor --> User[User: aggregate net output]
```
