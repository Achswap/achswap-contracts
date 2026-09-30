# AchSwap route executor security review

> Superseded by [SECURITY-REVIEW-2026-10.md](SECURITY-REVIEW-2026-10.md) for the current release. This review covers the first route executor (`0xcD1b…5Af8`, retired) and its router-based adapters.

Date: 2026-09-21. Chain: Arc mainnet, 5042.

## Assessment

No critical or high-severity issue, permissionless fund-drain path, repeated aggregator fee, or user-minimum-output bypass was confirmed in the reviewed executor and execution adapters. This is a bounded internal review, not a guarantee of safety or an independent external audit.

The review identifies **one medium operational governance finding and two low-severity findings**. The strongest next action is to move both administrative roles to the authorized multisig before wider production rollout. V4 hooks and adversarial Arc-native accounting need stronger integration/property tests before expanding supported routes. No production contract, frontend, configuration, ownership or deployment was changed during this review; no live transaction was signed or broadcast.

## Scope and evidence

Reviewed:

- `src/AchRouteExecutor.sol` and `src/interfaces/IShared.sol`.
- `src/execution/ExecutionAdapterBase.sol`, V2, V3, V4 and native-alias execution adapters.
- Classic Aerodrome adapter as **undeployed code only**.
- Deployment script/journal, relevant mocks, three focused test suites and prior live simulation evidence.

Excluded: frontend/backend application audit, routing optimizer correctness, sponsored/gasless executors, legacy vault/router audit, underlying DEX pool implementations, Safe implementation/owner-device security, and arbitrary third-party token/hook correctness. Inspecting a configured dependency does not constitute an audit of that dependency.

Three independent sub-agents reviewed accounting, protocol adapters/callbacks, and administration/deployment. The primary reviewer reconciled their findings, checked source/build correspondence and live deployment evidence, and added local reproductions.

Evidence files in this directory:

- `snapshot.json`: pinned on-chain configuration, runtime/creation artifact hashes, reviewed source SHA-256 hashes.
- `snapshot.js`: repeatable read-only snapshot collection; public RPC only, no signer or environment credentials.
- `review.test.js`: three local-only review tests, including a confirmed fee-accounting reproduction and 64 generated sequential routes.

Pinned block: **22013516**, hash `0x8abbd58a7b5b7a98ba50bd71029e010b5c9b24441fb2105241bfb0e514fe0c7f`.

All nine deployed runtime hashes match the deployment journal. Their local creation artifact hashes also match the journal. Reviewed deployed top-level source files, `ExecutionAdapterBase.sol` and `IShared.sol` match the corresponding compiler build inputs.

| Contract/source | Address | Registry ID |
| --- | --- | --- |
| Executor | `0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8` | — |
| Uniswap V2 | `0x6E09bA0f592B5b5FCf68345543fC14493D248006` | 1 |
| Uniswap V4 | `0xC3d0C39A45db9f5Cae45015d290533Ddbbf9E4d5` | 3 |
| AchSwap V2 | `0x50aE6e6D358167b252186d400f0449f6823A7144` | 4 |
| Uniswap V3 | `0x87B23C9160F919ef5AcCB156740bB2d33Cb44F35` | 8 |
| AchSwap V3 | `0x536598BA24D45597c36E0D93D37E3220258fe1BB` | 9 |
| Synthra V3 | `0x377e0233C3279812C29eDCef086664cc210269B5` | 10 |
| Unitflow V3 | `0xf808A11DFa2D9488f815Fe1Da64e274aba053B6D` | 12 |
| Native alias | `0x4c736E45d92b49Bc998D5407B63F4cd818809460` | 13 |

All listed IDs are active and point to the expected addresses. The executor is initialized and unpaused. Protocol fee is 25 BPS, fee version 1, and recipient is `0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0`. The recipient reports Safe version 1.4.1, threshold 2 and three owners. Native alias is `0x3600000000000000000000000000000000000000`, scale `10^12`.

No fee or recipient change is pending, and no adapter change is pending for the eight inspected IDs. A complete historical hook/adapter-scheduling event inventory was not obtained: the public RPC rejected/rate-limited those queries. **Do not infer that no hooks are allowlisted or that no other IDs have pending schedules.**

## Findings

| ID | Severity | Finding | Remediation type |
| --- | --- | --- | --- |
| M-01 | Medium, operational | Both administrative roles remain on one deployer EOA | Ownership configuration |
| L-01 | Low, governance | V4 hook additions take effect immediately | Future adapter change or enforced governance process |
| L-02 | Low, accounting | Taxed output tokens can reduce fee receipts below event amounts | Explicit token/fee policy; optional future executor change |
| I-01 | Informational | Accidental direct deposits are intentionally unrecoverable | Documentation; optional future design |
| I-02 | Informational | Registration relies on reviewed immutable dependencies | Deployment/registration policy |

### M-01: Both administrative roles remain on one deployer EOA

References: `src/AchRouteExecutor.sol:83`, `scripts/deploy-route-executor.js:109`, and the pinned snapshot.

Both the executor and V4 adapter are owned by `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`. The address has no contract code at the pinned block; both pending owners are zero. The fee Safe does not control either administrative role.

**Prerequisite and impact:** compromise of this single key permits immediate global pause, permanent adapter disablement and V4 hook allowlist expansion. It permits scheduling fee increases, recipient changes and new adapters subject to their existing delays and acceptance rules. Key loss removes the ability to respond to incidents or administer those roles. This is a material governance/concentration risk, **not a demonstrated immediate arbitrary fund theft**. Existing swap authorization, fee caps, slippage and timelocks still apply.

**Recommendation:** transfer both roles through their existing two-step ownership process to an explicitly authorized multisig, complete acceptance from the multisig, and verify the owners and zero pending owners on chain. Review all outstanding scheduled actions before acceptance: changing ownership does not cancel them. Set up operational monitoring of pause, adapter, fee, recipient and hook events. No redeployment is required for the ownership change. This review does not itself perform or authorize that change.

### L-01: V4 hook additions take effect immediately

References: `src/execution/AchV4ExecutionAdapter.sol:37`, `:56`, `:84`; compare `src/AchRouteExecutor.sol:110`.

`setHookAllowed(hook, true)` immediately trusts a nonzero contract address. In contrast, adding a new execution adapter requires two days. An approved hook address may itself be a proxy or rely on mutable external configuration; an address allowlist alone does not freeze its behavior.

**Prerequisite and impact:** the V4 owner must enable the hook, or an already trusted mutable hook must change. Only routes explicitly carrying that hook's PoolKey are affected; a hookless PoolKey is not redirected. Hooks can change route economics and availability. This does not independently defeat final net slippage, payer authorization, or callback authentication. It is a weaker governance boundary, not a proven public exploit.

**Recommendation:** delay enabling new hooks, retain immediate revocation, and separately review hook implementations, upgrade authority, fee/delta behavior and dependencies. A new V4 adapter can introduce this policy behind a new delayed registry ID without changing the executor. Until then, use a documented review/wait process under multisig control and do not expand hook support without real-manager integration testing. An operational wait is not an on-chain timelock.

### L-02: Taxed output tokens can reduce fee receipts below event amounts

References: `src/AchRouteExecutor.sol:271`, `:275`, `:278`, `:323`; inaccurate blanket statement at `:17`.

The executor verifies its own ERC20 debit in `_pay`, but does not measure credits to the protocol or partner fee recipients. An output token charging a recipient-side transfer tax can therefore pass the sender-debit checks. `Executed` reports the nominal fees; recipients receive less. The user's actual ERC20 receipt is separately checked against `minNetAmountOut`, so this is not a minimum-output bypass.

Confirmed reproduction using the existing output-tax mock:

| Quantity | Units |
| --- | ---: |
| Gross output | 1,000,000 |
| Output transfer tax | 1% |
| Reported protocol fee at 25 BPS | 2,500 |
| Actual Safe receipt | 2,475 |
| Reported partner fee at 15 BPS | 1,500 |
| Actual partner receipt | 1,485 |
| Actual user receipt | 986,040 |

The transaction succeeds with minimum 980,000. A minimum of 990,000 reverts and restores the input. The same reproduction asserts that `netOut` correctly records 986,040.

**Recommendation:** make supported-token policy explicit. For v1, exclude taxed/rebasing tokens from supported new-executor routing and describe fee event values as nominal amounts debited. Do not assume server filtering makes the contract reject direct callers. If exact fee-recipient credit is a contract requirement, a future executor needs recipient-credit checks under a clearly defined supported-token model. Arbitrary token behavior cannot be reliably classified through ERC20 interfaces alone. Do not claim that all taxed/rebasing tokens necessarily revert.

### I-01: Accidental direct deposits are intentionally unrecoverable

References: `src/AchRouteExecutor.sol:285`, `src/execution/ExecutionAdapterBase.sol:32`, `src/execution/AchNativeAliasAdapter.sol:39`.

The executor protects preexisting balances; the adapters preserve prefunded donations. None exposes a rescue function. Directly sending tokens/native funds to these contracts can lock them permanently. This is not evidence that normal atomic executions leave user funds behind, and protected donations cannot be used by a new caller to satisfy their route.

**Recommendation:** document execute-only funding. Do not introduce unrestricted sweep/arbitrary-call powers as an incidental fix. A future recovery mechanism would need explicit administrative, asset and non-active-execution constraints and a fresh review.

### I-02: Registration relies on reviewed immutable dependencies

References: `src/AchRouteExecutor.sol:133`, `src/execution/AchV2ExecutionAdapter.sol:13`, `src/execution/AchV3ExecutionAdapter.sol:15`.

Registry admission checks that an adapter has code and reports this executor. It does not prove the adapter is non-upgradeable. Adapter constructors validate code presence/model values, not that a router actually routes through the supplied factory. The deployment script checks router/factory provenance, but future admission must preserve that check. A proxy adapter could change implementation after its initial admission delay.

**Recommendation:** require source/bytecode/dependency review for every adapter ID; reject upgradeable adapters unless their upgrade authority and delay are explicitly part of the trust model. Pin and verify router/factory/manager relationships, router ABI model, native semantics and proxy status. V3 callback validation is delegated to the configured external router and pool implementation. No incorrect deployed router/factory relationship was demonstrated in this review.

## Security properties checked

### Funding, fees, splits and slippage

- Only `msg.sender` funds ERC20 execution; a copied route cannot use another account's approval. Native value must equal the declared native input.
- Root receipt must equal the requested ERC20 amount. Branch budgets must exactly sum to input. Every branch must finish in the requested output.
- Each hop uses measured output balances, not an adapter's return value. Adapters enforce exact input consumption; partial V3/V4 fills revert.
- Both fees are computed once against aggregate final gross output, each independently floored. The immutable caps are 100 BPS per fee. Zero skips the corresponding payment.
- Fee/partner payments happen before the measured user transfer, so a fee rebate to the user does not satisfy the separate user minimum.
- ERC20 minimum uses actual recipient balance growth. Native output uses the successful call amount, permitting recipients to forward funds immediately.
- A failed leg, fee payment, minimum check or reserve check reverts the entire transaction. There is no accepted partial split execution.
- Snapshots prevent successful routes from spending preexisting route-token/native reserves. Arc native and its USDC ERC20 alias share the raw native reserve rather than double-counting independent balances.
- Sub-unit native input is rounded before a step and residual native is refunded. The request/event input remains the nominal funded amount; routers should model rounding explicitly.

### Calls, callbacks, approvals and reentrancy

- No user-selected external target/selector and no delegatecall path exist in the executor. Only active registry IDs execute.
- V2/V3/Aerodrome approvals are exact and cleared after router execution. Old adapter input balances remain protected by consumption equality.
- Adapters require the immutable executor as caller and output recipient. The native-alias adapter is protected by this caller boundary and the executor's outer reentrancy guard despite having no separate guard.
- Executor swap entry and substantive configuration methods are guarded. Tests cover adapter-originated execution reentry; arbitrary malicious-token/cross-function scenarios are not exhaustively covered.
- V4 authenticates the immutable manager and callback payload hash and deletes the active context before external swap/settlement interactions. Changed, missing and replayed callbacks fail in tests.
- V4 requires negative exact input delta and positive output delta; unlock must finish settled. The real manager's behavior remains an external trust dependency.

### Administration and calldata

- Fee increases and new adapters are delayed two days; fee reductions are immediate and cancel pending fee increases.
- Fee recipient changes require delayed acceptance by the new recipient. Fee changes increment a version and invalidate stale requests before pulling funds.
- Bootstrap registration closes permanently at first activation. IDs cannot be repointed or re-enabled after disablement. Ownership acceptance is two-step; renunciation is disabled.
- Versioned route encoding must be canonical, with bounded route/payload sizes, branches and total steps. V2/Aerodrome internal paths are bounded and reject cycles; V3 is one pool per step.
- Per-hop minimums of zero are acceptable under atomic aggregate final-net slippage. They do not provide per-leg price guarantees or MEV protection. A deliberately loose minimum exposes the user's allowed slippage, and the executor does not prove that the submitted route is best-priced.
- Permit2, relayed payer signatures and gasless authorization are not part of this executor's reviewed funding model.

## Tests and limitations

Fresh focused command:

```powershell
npx hardhat test test/route-executor.test.js test/route-executor-admin.test.js test/execution-adapters.test.js --network hardhat
```

Result: **29 passing**. Independent reviewers also reran the adapter/admin subsets; these are overlapping evidence, not additional unique tests.

Additional local review command:

```powershell
npx hardhat test --no-compile reports/security-review/review.test.js --network hardhat
```

Result: **3 passing**, covering the taxed-output reproduction, 64 sequential generated multi-branch routes with repeated tokens/varied rates/protected donations, and native root rounding with protected old dust. Total: **32 focused tests passing**. The new tests explicitly require local Hardhat and do not transact on Arc.

The 64 generated cases use deterministic randomness and mock adapters. They are not a stateful invariant-fuzzing campaign or proof over real pool economics. The native-rounding test does not emulate Arc's ERC20/native shared-balance precompile.

Earlier release evidence reports ten successful pinned-block live `eth_call`/gas simulations. Those were inspected as historical supporting evidence, not rerun or relabeled as live trades during this review. They include split/mixed routes and native conversion but do not cover every adversarial state. No static-analysis suite, formal verification or external auditor certification is claimed.

### Important coverage gaps

1. **Real V4 hooks are not exercised by the existing hook tests.** Both manager mocks ignore hook execution; one test uses a MockERC20 address as a nominal hook. Add real PoolManager tests with correctly encoded hook permission addresses, before/after-swap hooks, return deltas, dynamic fees, nested operations, malicious token interactions, revocation and price-limit boundaries. Existing callback tests are useful but not substitutes.
2. **Arc native alias invariants need dedicated coverage.** Test both directions, repeated branches, native and alias appearing as intermediate/final assets, preexisting dust, conversion cycles, fees and refund failures against actual shared-balance semantics. Generic local ERC20 mocks cannot establish these properties.
3. **Adversarial token behavior is under-tested.** Add approval/transfer callbacks, sender surcharges, rebases, selective taxes, no-return/false-return ERC20s, blacklist behavior and malicious balance reporting. Define supported behavior instead of attempting to promise compatibility with arbitrary tokens.
4. **Administrative boundaries need more tests.** Cover exactly `validAt-1` and `validAt`, cancel/reschedule sequences, ownership transfer with pending actions, recipient/adapter registration races, and proxy-adapter policy.
5. **Real protocol state boundaries remain important.** Exercise all deployed router models, low liquidity, V3 tick traversal and partial-fill boundaries, repeated/shared pools, long routes and worst-case execution gas. Aerodrome remains mock-tested undeployed classic stable/volatile support; this does not validate a live Arc integration or Slipstream support.

## Recommended order of work

1. Complete the administrative inventory with a reliable log source, then transfer both roles to the authorized Safe and verify acceptance. No production contract redeployment is needed for this.
2. Keep new hook integrations out of the supported production route set until hook review, integration tests and a governance policy are complete.
3. Decide and document nominal-versus-exact fee receipts and supported-token policy. The confirmed taxed-output discrepancy does not require an emergency shutdown of standard-token routes.
4. Add the real-hook, native-alias and stateful/adversarial tests above. Re-review any code changes; a changed executor requires a new deployment and migration because this executor is not upgradeable.
5. After those checks, perform separately authorized small live swaps for each supported protocol, split/mixed/native route and fee combination, reconciling actual Safe/partner/user receipts.

There is no confirmed critical/high finding here that justifies claiming funds are presently being stolen or demanding an emergency pause. Conversely, the passing tests and explorer verification are insufficient grounds to describe unrestricted production operation as fully audited or risk-free.
