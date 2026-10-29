# Security Review: AchRouteExecutorV2 adapter 7 (Aero CL 2026-10 factory)

Date: 2026-10-30. Scope: the deployment of `AchV3PoolAdapterV2` as adapter 7 of AchRouteExecutorV2
(`0xF69036De0e32566CfF7C79c29229D441cdE3e48E`) with one more factory than adapter 3, the factory it adds
(`0x7f83235643181e440433400a027618cd50879751`, Aerodrome/Dromos `CLFactory`) and its pools.
Script: `scripts/deploy-aero-cl-adapter.js`.

## Why

On 2026-10-21 Aerodrome deployed a newer concentrated-liquidity factory on Arc and moved its main pools there at
lower fees (cirBTC/USDC, WETH/USDC, WETH/cirBTC, USDC/EURC, USDC/GBPA; about $1.4M on the USDC side, 24k swaps in 48
hours on 2026-10-29). AchSwap's router could not use them: adapter 3's factory list is fixed at construction and the
executor never repoints an adapter id. The admin benchmark fell from 94-95% to 52% win-or-tie against KyberSwap; every
losing route used those pools. With the factory, the same router wins or ties 90% (median +0.03 bp).

## What changes on chain

| | |
|---|---|
| Contract | `AchV3PoolAdapterV2`, unchanged source (`src/v2/AchV3PoolAdapterV2.sol`, the code adapter 3 runs) |
| Constructor | executor `0xF690…e48E`; factories = adapter 3's twelve (read from the chain and checked equal to `CL_FACTORIES`, same order, key modes and callback selectors) + `0x7f83…9751`, key mode 2 (tick spacing), callback `0xfa461e33` |
| Executor | `scheduleAdapter(7, adapter)` by the owner; `activateAdapter(7)` by anyone after the two-day `CONFIG_DELAY` |
| Nothing else | adapter 3 stays as it is (it can be disabled later once routes use 7); fee, owner, gasless executor, approvals unchanged; users approve nothing new (the executor holds no allowance for adapters) |

## Findings

No issue found that blocks the deployment.

1. **Adapter code.** Unchanged and already reviewed (release 2026-10-20). The deployed runtime bytecode is required to
   equal the build with immutables masked and to be byte-identical to adapter 3's, the only immutable being the same
   executor. The new adapter differs from adapter 3 only in storage (the factory list). The fallback pays only the pool
   being swapped, only once, only while that swap runs, only exactly the input and only when the pool consumed all of it
   and paid out; the executor pays only an active adapter inside its own step, at most the step's input, and measures
   every output.

2. **The factory can name only its own pools.** `_getPool` is written only by `createPool`, which deploys an EIP-1167
   clone of an immutable `poolImplementation` (`0x1642634C8CB1C9f1B84c9a1a08534F8c3F4E89f8`) and initialises it with this
   factory. There is no setter for `_getPool` and no upgrade path: the factory is not behind a proxy (EIP-1967
   implementation, admin and beacon slots empty), source verified on arc.etherscan.io (exact match, `CLFactory`, solc
   0.7.6). The script checks every listed pool: a clone of that implementation, naming this factory, returned by
   `getPool(token0, token1, tickSpacing)`, and resolved by the deployed adapter's `poolFor`.

3. **It is Aerodrome's.** Same `owner()` (`0x4225…4cE0`), `voter()` and `factoryRegistry()` as the Aero CL factory
   adapter 3 already trusts (`0xb89d…1d03`), and the same deployer (`0xCaF2…6A0E`). Explorer name: "Dromos: CL Factory".

4. **Swap hooks (new in this factory, informational).** Each swap asks the factory for the pool's swap hook
   (`getPoolSwapHook`: a per-pool hook, else `defaultSwapHook`), whose `beforeSwap` sets that swap's fee from the swap's
   parameters, caller included, and whose `afterSwap` may adjust gauge fees. The fee manager (`0x4225…4cE0`) can change
   hooks at any time. Measured 2026-10-29: all seven pools use the default hook `0xC0ed…e434`, and `beforeSwapFee` is the
   same for adapter 3, a fresh address, Multicall3 (how the router reads `fee()`), KyberSwap's router and the owner.
   Consequences, all bounded:
   - a hook cannot move funds: it is called by the pool, holds no allowance, and the executor pays only the pool, inside
     the step, exactly the input;
   - a higher fee (or a per-caller discount for others) lowers our output: every quote is executed by the router as
     eth_call before it is shown, a plan below its model is not quoted, and the executor enforces the user's minimum;
   - a hook that reverts makes the pool unroutable (the plan fails its simulation): no loss;
   - re-entry: the pool is locked during the swap, the executor is non-reentrant, and the adapter's callback accepts
     only the pool being swapped.
   This is the same trust as the fee modules of the Aero CL, Archery and Topaz factories adapter 3 already routes.

5. **Dynamic fees.** Fees move (WETH/USDC 0.026% on 2026-10-29, 0.041% on 2026-10-30). The router treats the source as
   dynamic-fee (`dynamicFee: true`), as it does Aero CL `0xb89d`.

## Verification

- Hardhat: `test/route-v2-adapters.test.js`, `test/route-executor-v2.test.js`: 37 passing.
- Dry run on Arc mainnet: preflight passes (adapter 3 = `CL_FACTORIES`, factory checks, 7 pools).
- Fork rehearsal (Arc mainnet fork): deploy (1,326,260 gas), bytecode identical to adapter 3, `poolFor` resolves all 7
  pools, schedule, two days later anyone activates, slot 7 active.
- Execution on mainnet state: the router quoted 18 trades (cirBTC, WETH, EURC against USDC, $1k-$100k, both ways)
  through the new pools with adapter 3's code and this factory configured, injected at a spare address as adapter 7 in
  eth_call: every plan executed exactly as quoted ("verified exact"), 40-92% of each trade through the new pools.
- Live deployment (2026-10-30): `0x8e8F69dd49FcA98fc11EA9fE0c49618a6c04eB34`, tx `0x7160…7442` (block 28525086, 1,326,260
  gas); runtime equals the build and is byte-identical to adapter 3's (code hash `0x1d54…4ed6`); `factories()` answers
  the thirteen; `poolFor` resolves all seven new pools. Scheduled as adapter 7, tx `0x78f3…33d9` (block 28525091), valid
  from 2026-10-31 19:21:47 UTC.
- Before activation, the deployed adapter itself (its real code and storage, registered as adapter 7 only inside the
  eth_call) executed the same 18 trades exactly as the router quoted them, 25-100% of each through the new pools.

## Residual risk

The fee manager of a third-party factory can raise fees or change hooks; Aerodrome's existing factory had the same power.
Nothing here gives any contract more access to user funds than adapter 3 has.
