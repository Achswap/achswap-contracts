# Mixed-DEX routing validation — 2026-09-10

Status: implemented locally; no deployment, publication, push, or live transaction in this work.

## Recovery checkpoints

Before changing routing, the existing frontend was committed as `f6151ee` in
`C:/Users/Asif/achswapv3` and existing contract/deployment records as `ed89100` in
`C:/Users/Asif/achswap-contracts`. These checkpoints retain Synthra integration and
the existing inline, draggable/zoomable route map. LI.FI remains a separate source.

## Behavior and search limits

- Exact-input aggregator quotes compare complete same-adapter paths and parallel
  source splits against mixed-DEX routes through the configured USDC hub. A valid
  direct quote no longer prevents mixed-route search.
- Each mixed leg runs source allocation at the amount that leg actually receives.
  Leg two is sized from leg one's output after its protocol fee. Final recipient
  output determines the winner. Equal outputs prefer lower measured gas when both
  candidates provide it, otherwise fewer execution steps.
- There is no 1,000-whole-token or RPC-latency cutoff for split search. Up to four
  independent sources can participate, including sources that only fill part of an
  order. Coarse allocation uses 10% steps; leading candidates are refined to 1%
  for two sources and 5% for three/four sources.
- This is a bounded search over configured sources, adapter-provided paths, and
  USDC as the mixed-route hub. It does not enumerate every token/pool graph or
  guarantee the global mathematical optimum. Exact-output reverse search retains
  its existing core-router execution format; mixed-leg exact-output is not added.
- A 12-second route-family budget preserves completed family results and cancels
  outstanding searches. Fee, block, and registry reads have separate two-second
  bounds. A quote missing that budget can be absent; unfinished routes are not
  represented as priced candidates.

## Security checks

- Offchain candidates use the live active adapter registry and require the adapter
  address to match the manifest. Source quotes and onchain fallback quotes in the
  exact-input comparison use the same block. The base fee is captured per search;
  holder discounts are not assumed.
- Split candidates cannot repeat a liquidity domain. Sequential legs cannot reuse
  the same decoded pool: independently quoting that pool twice would ignore the
  first leg's price movement. V4 overlap checks are deliberately conservative.
  Native USDC and ERC20 USDC cannot become a redundant intermediate hub.
- Known taxed endpoints stay on the fee-on-transfer route. The core rejects an
  unsupported taxed intermediate atomically; a regression test checks user input,
  recipient output, existing intermediate balances, and allowance rollback.
- Existing core checks remain responsible for active adapters, source masks,
  duplicate adapters/domains, positive per-leg minimums, deadline, and fee ceiling.
  Multi-hop execution remains atomic and guarded against reentrancy. Approvals
  are exact and cleared. The final recipient balance delta is still checked.
- Exact-output finalization explicitly retains a single-core-call route and fails
  closed if a fresh route for the buffered input cannot be obtained.

These are source review and regression-test results, not an independent audit or
a guarantee for arbitrary malicious tokens, hooks, future registry changes, or
future liquidity conditions. Transaction gas estimation and slippage checks still
apply at execution.

## Gas

The local periphery change reuses the immutable core router's returned recipient
balance delta for intermediate legs. The core already measures that delta after
output transfer tax, so the wrapper no longer makes two duplicate `balanceOf`
calls. Final-recipient checks and allowance cleanup remain intact.

In the matched local V4-to-two-source fixture, warmed execution fell from 410,076
to 408,000 gas: 2,076 gas saved for one intermediate leg, about 0.51% of the full
swap. Full-suite readings can vary slightly with deployment addresses/calldata.
The PoolManager and second-leg pools in this fixture are mocks; this is a measured
wrapper saving, not a mainnet gas-price forecast. Routing search runs offchain.
Choosing extra legs still costs extra execution gas and a protocol fee per leg;
output ranking does not subtract a speculative gas value in the output token.

The frontend can use the already deployed multi-hop router. The measured wrapper
saving requires a future periphery deployment; it is not active on mainnet. No
core router or adapter deployment is required by the frontend routing changes.

## Validation evidence

- Frontend: **244 tests passing**, TypeScript check passing, and production build
  passing (existing dependency annotation and large-bundle warnings). Additional
  production-entry tests price a 0.01 EURC fixture through V4 then 30% AchSwap V2 /
  70% Uniswap; prove a stronger direct route still wins; cover missing/inactive
  sources, duplicate domains, pool overlap, cancellation/timeouts, exact-output
  finalization, and equal four-way splits when no source fills the full order.
- Contracts: **109 tests passing, 3 pending** in the full local Hardhat suite,
  including the real fee controller, vault,
  quote engine, execution router, multi-hop wrapper and V4 adapter with mock pool
  liquidity. Mixed execution checks fees, actual output, allowances, dust,
  duplicate splits, and full rollback on failed final slippage. Existing native,
  fee-ceiling, input validation and reentrancy regressions remain included.
- Three Arc fork tests remain skipped: the local VM cannot execute Arc's special
  canonical-USDC predeploy. Mock liquidity tests do not replace those fork checks.
- Read-only Arc block **20,111,856**: all six manifest adapters active, exact address
  matches, nonzero distinct domains; base fee **30 bps**. Synthra source 5 quoted
  **10,000 EURC base units -> 10,474 USDC base units gross**, with route calldata.
- A separate live call through the actual frontend entry returned a valid route in
  **9,163 ms**, selecting source 1 (Uniswap V3), 100%, with **59,126 USDC base units
  net** for 10,000 EURC base units. This was a quote, not an executed trade, and was
  a separate block snapshot from the Synthra check.
- KTH's actual Arc contract address was not supplied. The KTH-labelled tokens in
  tests are explicitly local/mock fixtures. No claim is made that the exact live
  EURC -> USDC -> KTH route has been simulated or executed.

Commands: `npm test`, `npm run check`, `npm run build` in the frontend;
`npx hardhat test --network hardhat` in `achswap-agg`.
