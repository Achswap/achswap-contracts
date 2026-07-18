# AchSwap Repository Context / AI Handoff

Updated: 2026-07-18. Despite the `.local.md` name, this file is currently tracked by Git and is the entry point for future work across the entire `achswap-contracts` repository. Never copy secrets from `.env` into this file.

## Repository at a Glance

The repository contains three related but independently deployable systems:

1. `achswap-agg/` — the production-oriented V2/V3/V4 quote aggregator, execution router, accounting vault, and Permit2/EIP-712 gasless entry point.
2. `v4/` — a customized Uniswap V4 core fork plus AchSwap's direct V4 router and sample hook. This is also the PoolManager used by the aggregator's V4 adapter.
3. `Rwa+ADPOTOR/` — a separate native-USDC-backed synthetic RWA prototype: oracle, vault, per-pair synth tokens, and an older standalone V2/V3 swap adapter. It is not wired into the aggregator.

Root documentation:

- `INTEGRATION.md` is the authoritative frontend migration note after the June 2026 security hardening.
- `security.md` is the cross-system pre-audit review and resolution log. Read its resolution status and anti-hallucination notes before changing security-sensitive code.
- `v4/AUDIT.md` and `v4/ACHSWAP.md` describe V4-specific fixes, risks, deployment, and router scope.

Current root commit when this context was refreshed: `54ceb4c` (`Fix M-02 fully, pin pragmas, add RWA test harness`). The root Git status already showed `v4` as modified; treat that directory's existing state as user work. `v4` is recorded as a gitlink, but the root has no `.gitmodules` mapping, so ordinary submodule commands fail.

## Network and Current Deployments

ARC Testnet:

- Chain ID: `5042002`
- RPC: `https://rpc.testnet.arc.network`
- Arc canonical USDC ERC20 interface: `0x3600000000000000000000000000000000000000` (6 decimals). It exposes the same underlying balance as 18-decimal native USDC; exact conversion is `1e12`.
- Existing custom WUSDC: `0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA` (18 decimals). This is one optional router wrapper, not a chain-wide canonical wrapper.
- Permit2: `0x000000000022D473030F116dDEE9F6B43aC78BA3`

Chain-specific sources of truth: [Arc stablecoin-native model](https://docs.arc.io/arc/concepts/stablecoin-native-model), [Arc USDC system events](https://docs.arc.io/arc/references/usdc-system-events), and [EIP-7708](https://eips.ethereum.org/EIPS/eip-7708). Recheck these before porting the native adapters to another chain.

Current aggregator deployment from `achswap-agg/deployments/arcTestnet.json` (2026-07-18):

| Contract | Address |
| --- | --- |
| `AchVault` | `0xF70021f72A45D0E0BD0dBDF4ce611439BF33DaCa` |
| Wrapped `AchV2Adapter` (index 0) | `0x1cA8aA96364dF3922227D470b798e5d1286817E9` |
| Wrapped `AchV3Adapter` (index 1) | `0xc7888F419dd41d46D992d2E4e4AE290c59B4339b` |
| `AchV4Adapter` (index 2) | `0x1dB9e4259564eDCE3a3128cEC71f1cBdc3775fF4` |
| Arc-native `AchV2NativeTokenAdapter` (index 3) | `0xb600da321f46a0747009b6270DfE04bdB411b754` |
| Arc-native `AchV3NativeTokenAdapter` (index 4) | `0x2662ac2FA2021bdFBcbF33c55b600f8E1E6f2e49` |
| `AchQuoteEngine` | `0x116DaeA2811cA5a0fBFD473d554db5b411C2Ebea` |
| `AchExecutionRouter` | `0x72951F6Fd254D58803261D031F94efE55965e950` |
| `AchSwapGasless` | `0x2DF5bB891211B3Eb039416b9e41eb9f1020b5dbB` |

These addresses contain the July 2026 adapter-owned native/tax changes. The deployment record is schema version 2 / release `2026-07-native-tax-v2`; `npm run smoke:arc` validates bytecode, registry indexes, executor bindings, native modes, and gasless immutables.

External DEX dependencies:

| Dependency | Address |
| --- | --- |
| V2 router | `0xB92428D440c335546b69138F7fAF689F5ba8D436` |
| V2 factory | `0x7cC023C7184810B84657D55c1943eBfF8603B72B` |
| V3 router | `0x8ceD4213F72dEB449a9e2D9855bDF4b9e2e913B6` |
| V3 factory | `0x65fa500712D451b521bA114a4D3962565969F06a` |
| V3 quoter | `0xcC3d26f4811B6861cD8fD2BC547629D6701c6F5F` |
| V4 PoolManager | `0xa45Cfe5eAc143De3Df3f028AA3799C2f24420619` |
| Direct V4 router | `0x80E9cB575Ceb00081af61cCe40f09B8063f187f9` |

The current V2/V3 curated intermediates are EURC `0x89B50855Aa3bE2F677cD6303Cec089B5F319D72a` and ACHS `0x45Bb5425f293bdd209c894364C462421FF5FfA48`; each adapter automatically considers its own configured native asset (WUSDC for indexes 0/1, canonical Arc USDC for indexes 3/4). The deployment records three registered V4 keys: native/ACHS fee 3000, and ACHS/EURC at fees 100 and 3000, all tick spacing 60 and zero hook. The new PoolManager does not yet have initialized/funded pools, so these registrations do not currently produce usable V4 quotes.

## Aggregator Architecture (`achswap-agg`)

The call flow is frontend/relayer -> `AchQuoteEngine` for an `eth_call` quote -> `AchExecutionRouter` for execution -> one or more adapters -> DEX. The public convention is always `address(0) = raw native USDC`. The execution router forwards native value to each selected adapter; the adapter alone decides whether its DEX requires a custom wrapper, Arc's canonical dual interface, or direct V4 native settlement. This is what permits different sources to use different WUSDC contracts.

The router measures actual input/output balance deltas, takes the fixed 10 bps protocol fee, pays the recipient, and credits `AchVault` only for the amount the vault really received. For taxed output tokens, `netOut` and the slippage check use the recipient's post-transfer balance increase, not a nominal pre-tax value. Gasless flows enter through `AchSwapGasless`, verify an EIP-712 signature and nonce, pull funds through Permit2 (or Arc's canonical USDC interface), then call the aggregator or a direct DEX path.

“Any router” means any source matching the adapter's verified V2/V3/V4 ABI. Never add arbitrary user-supplied calldata to gain generic compatibility; a router with a different ABI or native marker needs a small dedicated adapter that validates tokens, amount, recipient, and route fields.

First-party contracts:

- `AchQuoteEngine.sol`: owns the adapter registry, metadata, active flags, configurable two-/three-way split ratios, source masks, and route encoding. `TOTAL_FEE_BPS = 10`. Quotes can use up to three distinct adapters. `quoteFeeOnTransferWithOptions` intersects the user's source mask with `feeOnTransferAdapterMask()`. Its router address is set once; ownership is two-step.
- `AchExecutionRouter.sol`: non-reentrant and pausable executor. Supports single and batch swaps, validates source masks against every encoded segment, forwards raw native per segment, measures every output, refunds native remainder, rejects zero minimums, and requires an explicit Unix `deadline`. Its constructor is now `(quoteEngine, vault)`; there is no global WUSDC.
- `AchVault.sol`: accounting-only fee vault. Only the set-once router can call `credit`; users call `claimFees`. Native fees use address zero. Ownership is two-step.
- `AchV2Adapter.sol`: wrapped-native V2 mode. Each deployment has its own immutable custom wrapper, wraps/unwraps inside `execute`, and uses the V2 supporting-fee-on-transfer entry point. Generic quote conversion assumes a 1:1 wrapper in the same integer denomination as raw native. Direct through four-pool-hop paths over curated intermediates; default/max `maxHops` is 4. Protocol ID 1.
- `AchV3Adapter.sol`: wrapped-native V3 mode. Each deployment has its own 1:1/same-denomination wrapper; supports best configured fee tier, fee-split direct routes, and two-hop routes. Generic transfer-tax inputs and non-1:1 wrapper quotes are not supported. Protocol ID 2.
- `AchV2NativeTokenAdapter.sol` / `AchV3NativeTokenAdapter.sol`: no-wrapper mode for a verified protocol-level dual native/ERC20 interface. Arc deployments use canonical `0x3600...` and `nativeScale = 1e12`, reject native dust that cannot be represented exactly in 6 decimals, and never call a wrapper.
- `AchV4Adapter.sol`: quotes registered `PoolKey`s via revert simulation and executes against `IPoolManager`; native currency is `address(0)` and requires no wrapper. Constructor is `(poolManager)`. Protocol ID 3. Only owner-registered keys are considered.
- All production adapters have a set-once `executor`; deployment scripts bind it to `AchExecutionRouter`. Adapter ownership is two-step. Direct calls from any other address revert.
- `AchSwapGasless.sol`: OpenZeppelin `Ownable`, `ReentrancyGuard`, `Pausable`, and `EIP712`. Unified `ExecutionKind` is `Aggregator=0`, `V2=1`, `V3Single=2`, `V3Multi=3`, `V4=4`. Signed requests bind route data by hash and consume `usedNonces[user][nonce]`. Legacy unsigned `execute`/`executeSplit` paths were removed. V4 paths refund measured native/ERC20 partial-fill remainders and enforce actual recipient output. Direct V2/V3 native paths still depend on its configured WUSDC, so gasless deployment defaults off for the `arc-native` profile.
- `interfaces/IShared.sol`: shared token, DEX, V4, callback, and adapter interfaces. `IAdapter.quote` is intended for simulation/`eth_call`, not a state-changing transaction.
- `libraries/SafeTransferLib.sol`: checked ERC20/native helpers. Mocks under `src/mocks` support tests only.

Adapter indexes and masks in the current deployment are wrapped V2 index 0/mask 1, wrapped V3 index 1/mask 2, V4 index 2/mask 4, Arc-native V2 index 3/mask 8, and Arc-native V3 index 4/mask 16. Do not blindly split an ERC20-only route across wrapped and Arc-native adapters that point to the same DEX because they can quote overlapping pools as if they were independent liquidity. The frontend selects them based on the pair's native representation. Do not assume indexes for later dynamically added sources; read the registry/deployment.

Primary frontend calls:

```solidity
quoteNetWithOptions(tokenIn, tokenOut, amountIn, adapterMask, maxSplits)
    returns (grossOut, netOut, routeData)

quoteFeeOnTransferWithOptions(tokenIn, tokenOut, amountIn, adapterMask, maxSplits)
    returns (grossOut, netOut, routeData)

swapWithSourceMask(
    tokenIn, tokenOut, amountIn, amountOutMin, recipient, referrer,
    routeData, sourceMask, deadline
) payable returns (netOut)

executeSigned(SignedExecution request, PermitData permit, bytes requestSignature)
    payable returns (amountOut)
```

Important ABI details: `swap`, `swapWithSourceMask`, and `batchSwap` all take a trailing deadline; ethers transaction overrides remain after it. All swap and signed entry points require nonzero output minimums. Existing EIP-712 field layouts for `executeSigned`, `executeAggregator`, and `executeV4` did not change. `AchExecutionRouter` and `AchV4Adapter` constructor ABIs did change as described above. Refresh frontend/deployment ABIs from `achswap-agg/artifacts/src/...` after compilation.

Admin/deployment flow in `scripts/deploy.js`: choose `NATIVE_PROFILE`; validate external dependency bytecode; deploy vault/adapters/quote engine -> register three sources -> deploy execution router -> bind vault, quote engine, and each adapter executor once -> optionally deploy gasless -> apply route configuration -> register V4 keys -> write `deployments/<network>.json`. New records use `schemaVersion: 2` and `contractsRelease: "2026-07-native-tax-v2"`; mutating scripts reject older records. `configure.js` updates both on-chain configuration and its JSON snapshot. `add-source.js` requires an explicit source `NATIVE_ASSET`, records the on-chain adapter index/mask/config, and refuses stale/mismatched deployments. `sync-v4-pools.js` requires environment-only `GRAPH_AUTH`, reviewed token/hook allowlists, minimum liquidity, a pool cap, and explicit `SYNC_V4_CONFIRM=DEPLOY_VERIFIED_POOLS`. Smoke scripts validate registry addresses, native modes/scales, dependency bytecode, executor bindings, and gasless immutables. Diagnostic scripts are not all npm aliases; invoke them with Hardhat directly.

Deployment profiles:

```powershell
# Router-specific wrappers. V2_NATIVE_ASSET/V3_NATIVE_ASSET fall back to WUSDC;
# each add-source run may set another NATIVE_ASSET.
$env:NATIVE_PROFILE="wrapped"
npm run deploy:arc

# Arc no-wrapper V2/V3 adapters. V4 already uses address(0).
$env:NATIVE_PROFILE="arc-native"
$env:ARC_USDC="0x3600000000000000000000000000000000000000"
$env:NATIVE_SCALE="1000000000000"
npm run deploy:arc
```

In the second profile `DEPLOY_GASLESS` defaults to false. Set it explicitly only if a valid custom WUSDC is also configured for the legacy direct gasless V2/V3 modes. In the wrapped profile, gasless direct paths still share one immutable `WUSDC`; the deploy script rejects gasless when `V2_NATIVE_ASSET` or `V3_NATIVE_ASSET` differs from it. Aggregator execution itself has no such global-wrapper limitation.

Commands from `achswap-agg/`:

```powershell
npm run compile
npm test
npm run deploy:arc
npm run configure:arc
npm run add-source:arc
npm run smoke:arc
npm run sync-v4-pools:arc
```

Hardhat uses Solidity 0.8.24, optimizer 200, via-IR, Cancun. It reads `../v4/.env` first and optional `achswap-agg/.env` as an override. Never print or commit either.

## V4 Core and Direct Router (`v4`)

This directory is a Uniswap V4 core fork. Most files under `src/` and tests are upstream core; custom production surfaces are `src/AchSwapV4Router.sol`, `src/AchSwapV4Hook.sol`, `src/Create2Factory.sol`, and compiler entrypoints under `contracts/`. Hardhat's sources path is `./contracts`, whose entrypoint imports the needed custom/core implementation.

`AchSwapV4Router` wraps the unlock/callback settlement model and supports:

- arbitrary valid `PoolKey` initialization;
- exact-input, single-pool swaps and quote-by-revert;
- native or ERC20 settlement, recipient output, slippage, deadlines, hook data, and native refunds;
- liquidity modification and amount-based adds;
- liquidity removal with minimum outputs;
- per-user position isolation via an address-derived salt;
- ERC20s that return no boolean.

It does not yet provide multi-hop V4, exact-output swaps, Permit2 approvals, or a production hook audit. `AchSwapV4Hook` is a sample event-emitting hook, not a blanket-approved production hook. Pool hook addresses must encode valid V4 permission bits.

V4 scripts deploy the manager/router/hook and initialize, fund, or swap pools. Common pool configuration variables are `POOL_MANAGER`, `ROUTER`, `TOKEN_A`, `TOKEN_B`, `HOOK`, `POOL_FEE`, `TICK_SPACING`, `TICK_LOWER`, and `TICK_UPPER`. Commands from `v4/` are `npm run compile`, `npm test`, `npm run deploy:manager`, `npm run deploy:router`, `npm run deploy:hook`, `npm run pool:init`, `npm run pool:add-liquidity`, and `npm run pool:swap`.

Hardhat uses Solidity 0.8.26, optimizer 44,444,444, via-IR, Cancun, and no metadata bytecode hash. Foundry configuration and the large upstream Solidity test suite also exist, but the npm test alias runs only `test/achswap-v4-router.integration.js`.

## RWA Prototype (`Rwa+ADPOTOR`)

This subsystem is independent from `AchQuoteEngine`. Its deployment record is `deployments/arcTestnet-rwa.json`.

Current Arc Testnet contracts are oracle `0xF7cbaB15393a6fBe98fb262549142162A17B1562`, vault `0x062cf7234D067Ff613Dd874755a359Da95c9A0BD`, and standalone adapter `0x90e7aD49314e5dcF3529502FbDd0C4746c1B8DB3`. The record contains the ten pair IDs and synth addresses. All ten initial prices were submitted in transaction `0x55ae95620f30a543af41d4c60770d9f2752eab369866dd48b252749ec13d8421`.

- `AchRWAOracle.sol`: owner-managed pair registry for Stock/Commodity/Forex, authorized submitters, 60-point circular history, freshness/staleness, pair freeze/pause, configurable minimum update interval, batch submissions, a maximum 100% update deviation, and two-step ownership. The vault is set once.
- `RWAVault.sol`: receives Arc native USDC, charges 30 bps on buy and redeem, tracks global and per-pair reserve/fees, deploys/uses per-pair `RWASynth`s, and enforces oracle freshness, slippage, reserve, pause, and reentrancy checks. All pairs still economically share one global reserve.
- `RWASynth.sol`: minimal 18-decimal ERC20-like synth; only its immutable vault can mint/burn.
- `AchSwapAdapter_v2.sol` (`AchSwapAdapter` contract): older standalone V2/V3 routing adapter. It is not an `IAdapter` implementation and is not plugged into `AchQuoteEngine`.

RWA tests live at `achswap-agg/test-rwa/rwa.test.js` and use `hardhat.rwa.config.js`. The original ignored `rwa-contracts` junction on this workstation is stale and has been preserved to avoid destroying user state. The config now uses the non-destructive ignored junction `achswap-agg/rwa-contracts-current`, which resolves to the actual `Rwa+ADPOTOR` folder. Recreate that link on a clean checkout.

Correct setup from `achswap-agg/`:

```powershell
cmd /c mklink /J rwa-contracts-current "C:\Users\Asif\achswap-contracts\Rwa+ADPOTOR"
npx hardhat --config hardhat.rwa.config.js test
```

Do not treat the RWA contracts as production-ready without resolving the economic/oracle trust decisions in `security.md`, especially reserve solvency/cross-pair risk and submitter governance.

## Security State and Invariants

The June 2026 hardening fixed the major mechanical issues recorded in `security.md`: adapter protocol identity now comes from the adapter, router deadlines are explicit, V4 quote-result spoof checks were strengthened, unsigned gasless routes were removed, SafeTransfer checks code existence/return values, ownership became two-step where applicable, router pointers became set-once, and V4 partial-fill native refunds are forwarded to the end user.

Still treat these as invariants:

- Never execute route data that was not quoted/validated for the same tokens, amount, mask, and user intent.
- Signed gasless routes must bind the route hash and use a fresh nonce/deadline.
- The frontend's nonzero `amountOutMin` must be based on actual recipient net output, not gross or pre-transfer output.
- Address zero means raw native currency at the aggregator boundary and in V4. Arc's `0x3600...` address is the canonical 6-decimal ERC20 interface for the same native USDC balance; it is not a sentinel.
- `0xfffffffffffffffffffffffffffffffffffffffe` is the Arc/EIP-7708 native-transfer event-emitter system address, not a token. Never approve, transfer, query `balanceOf`, or create a `PoolKey` with it. A router-specific calldata marker must be implemented only from that router's verified ABI.
- Every production adapter must have `executor == executionRouter` before activation. Because it is set once, upgrading the execution router requires fresh adapters.
- V4 keys are exact tuples; token ordering, fee, tick spacing, and hook must all match registration/pool initialization.
- `AchVault.credit` creates accounting claims; router trust remains critical.
- Fee-on-transfer behavior is path-specific. V2 opts in; generic V3/V4 do not. Taxes may be dynamic or address-exempt, so `quoteFeeOnTransferWithOptions` is a capability filter rather than a tax-rate oracle. Always simulate and use conservative slippage.
- Output and vault fees must be measured by recipient/vault balance deltas. Never restore nominal-return accounting.
- The subgraph credential previously tracked in `scripts/sync-v4-pools.js` was removed. Rotate/revoke the historical token before using a new `GRAPH_AUTH`; deleting it from the current file does not remove Git history.
- Do not add production contracts under `src/mocks`, reuse sample hooks without reviewing permissions, or expose deployer/private keys.

## Verified Status on 2026-07-18

- Aggregator: `npm run compile` succeeded and `npm test` passed 28/28 tests. New regression coverage includes taxed input/output accounting, actual vault liabilities, different wrapper contracts in one split, Arc 18↔6 native conversion, V4 exact-input quote rejection for partial fills, V4 ERC20/native partial-fill refunds, native output delivery to forwarding contracts in V3/V4 gasless paths, gasless taxed outputs, executor binding, and adapter two-step ownership. `scripts/deploy.js` also completed against the in-memory Hardhat network in both `wrapped` and `arc-native` profiles; the latter correctly omitted gasless and recorded `gasless: null`.
- V4 direct router: `npm test` passed 5 integration tests.
- RWA: compilation and all 15 Hardhat tests pass through `rwa-contracts-current`; live deployment smoke passed, and a read-back confirmed all ten initialized prices were nonzero and fresh after the batch transaction.
- Deployment: V4 foundation, wrapped aggregator/gasless, two Arc-native adapter sources, and RWA contracts were deployed to Arc Testnet and their deployment smoke scripts passed. The V4 foundation has no initialized/funded liquidity yet.

## Working Rules for the Next Task

1. Read this file, then the exact contract and corresponding tests before editing.
2. Read `security.md` before any authorization, accounting, native-token, oracle, signature, callback, or settlement change.
3. Preserve the existing modified `v4` gitlink/worktree state and unrelated user changes.
4. Update ABI consumers and `INTEGRATION.md` for any external signature change.
5. Update deployment JSON only after a real successful deployment; do not invent or reuse older addresses.
6. Compile and run the proportional suite: aggregator, V4 integration, and/or RWA harness. Add a regression test for every bug fix.
7. Keep this handoff synchronized when architecture, addresses, commands, security status, or test counts change.
