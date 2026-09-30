# Archive: retired contracts

Contracts AchSwap no longer uses, kept for reference. They remain deployed on Arc mainnet and
source-verified on arc.etherscan.io; none holds user funds, and the swap contracts among them are
paused once the application runs on the 2026-10 release. Nothing here is compiled or tested by
default (Hardhat's sources are `../src`); the files keep their original layout, with copies of the
shared interfaces they import, so they can be rebuilt on their own if needed.

| Path | What it was | Status |
| --- | --- | --- |
| `src/AchQuoteEngine.sol`, `AchExecutionRouter.sol`, `AchFeeController.sol`, `AchVault.sol` | Aggregator v3: on-chain quoting, execution, fee settings and the fee vault | Replaced by AchRouteExecutor (fees paid straight to the Safe) |
| `src/AchV2*Adapter.sol`, `AchV3*Adapter.sol`, `AchV4Adapter.sol` | Aggregator v3 router adapters | Retired with aggregator v3 |
| `src/AchExactOutputQuoter.sol` | Aggregator v3 exact-output quoting | Exact output is answered by the router |
| `src/periphery/AchMultiHopRouter.sol` | Chained aggregator v3 swaps | Multi-hop routes run inside AchRouteExecutor |
| `src/AchSponsoredExecutor.sol` | Gasless executors v1 and v2 | Replaced by AchSponsoredExecutorV3 |
| `src/AchSwapGasless.sol` | Earlier gasless design | Never deployed on mainnet |
| `src/execution/AchV2/V3/V4ExecutionAdapter.sol` | Router-based adapters of the first AchRouteExecutor | Replaced by the direct-pool adapters |
| `src/execution/AchAerodromeExecutionAdapter.sol` | Classic Aerodrome stable/volatile pools | Never deployed |
| `test/`, `scripts/` | Their tests, deployment, smoke and benchmark scripts | Historical |
| `docs/` | Earlier contract lists, context, integration guide and reviews | Historical |

Addresses and roles: `../../MAINNET_CONTRACTS.md` (Retired section).
