# AchSwap — Frontend Integration Notes (July 2026 native/tax hardening)

**Question:** *"Can I just redeploy and point my frontend at the new addresses, changing nothing else?"*

**Answer: No — not only the address.** Most of your integration is unchanged, but the security hardening changed a few ABIs. The required edits are small and listed below with before/after code. Budget ~30 minutes.

> TL;DR of what you MUST change in the frontend:
> 1. Re-export the new ABIs and set the new contract addresses.
> 2. Add a `deadline` argument to any **direct** `router.swap` / `swapWithSourceMask` / `batchSwap` call.
> 3. Remove any use of the gasless `execute` / `executeSplit` (legacy) — they were deleted. Use the signed methods instead.
> 4. Never submit a zero `amountOutMin` / `amountOutMinimum`; all entry points now reject it.
> 5. Choose a deployment native profile: `wrapped` for router-specific WUSDC, or `arc-native` for Arc's canonical `0x3600...` dual interface.
>
> What you do NOT need to touch: quoting, EIP-712 signing for gasless, the adapter calls, claiming fees.

---

## 1. What did NOT change (no frontend work needed)

These keep working as-is once addresses/ABIs are updated:

- **Existing quote functions** — `quote`, `quoteWithOptions`, `quoteNet`, and `quoteNetWithOptions` signatures are unchanged. A separate tax-aware source filter was added; see §2e.
- **Gasless signed flows** — `executeSigned`, `executeAggregator`, `executeV4` have the **same function signatures** and the **same EIP-712 typehashes** (`AggregatorRequest`, `V4Request`, `SignedExecution`). **Your signature-generation code does not change.** The contract now forwards the already-signed `deadline` to the router internally; nothing new to sign.
- **Vault** — `claimFees(token)` and `feeBalance(token, account)` unchanged.
- **Adapters** — public `quote()` / `execute()` signatures are unchanged. Native normalization is now adapter-owned, so different V2/V3 sources may use different custom wrappers.
- **Gasless constructor** — same 6 args, so deployment wiring is the same.

---

## 2. What DID change (frontend edits required)

### 2a. Router swap functions gained a trailing `deadline` (BREAKING)

| Function | Old params | New params |
|---|---|---|
| `swap` | `(tokenIn, tokenOut, amountIn, amountOutMin, recipient, referrer, routeData)` | `(…, routeData, **deadline**)` |
| `swapWithSourceMask` | `(…, routeData, sourceMask)` | `(…, routeData, sourceMask, **deadline**)` |
| `batchSwap` | `(SwapParams[] params)` | `(SwapParams[] params, **deadline**)` |

`deadline` is a unix timestamp (seconds). The tx reverts with `"expired"` if `block.timestamp > deadline`.

**Before**
```js
await router.swap(tokenIn, tokenOut, amountIn, minOut, recipient, referrer, routeData, { value });
```
**After**
```js
const deadline = Math.floor(Date.now() / 1000) + 1200; // 20 min
await router.swap(tokenIn, tokenOut, amountIn, minOut, recipient, referrer, routeData, deadline, { value });
```

**Before**
```js
await router.swapWithSourceMask(tokenIn, tokenOut, amountIn, minOut, recipient, referrer, routeData, sourceMask, { value });
```
**After**
```js
const deadline = Math.floor(Date.now() / 1000) + 1200;
await router.swapWithSourceMask(tokenIn, tokenOut, amountIn, minOut, recipient, referrer, routeData, sourceMask, deadline, { value });
```

> Note: the ethers overrides object (`{ value }`) always stays **last**, after `deadline`.

### 2b. Gasless legacy direct paths were removed (BREAKING only if you used them)

Deleted from `AchSwapGasless`:
- `execute(user, tokenIn, totalAmountIn, permitNonce, permitDeadline, permitSig, segment)`
- `executeSplit(user, tokenIn, totalAmountIn, permitNonce, permitDeadline, permitSig, segments[])`
- `setTrustedRelayer(address,bool)`, `setLegacyDirectEnabled(bool)`, `trustedRelayers(address)`, `legacyDirectEnabled()`

These were unsafe (the route wasn't bound to a user signature) and were disabled by default. **If your relayer used them, migrate to the signed methods**, which already cover the same cases and bind the route to the user's signature:
- V2/V3/V4 direct → `executeSigned(SignedExecution, PermitData, signature)` with `kind = V2 | V3Single | V3Multi | V4`.
- Aggregator → `executeAggregator(...)` or `executeSigned(kind = Aggregator)`.

If your relayer already used `executeSigned`/`executeAggregator`/`executeV4`, **no change.**

### 2c. Ownership is now two-step (admin tooling only, not user swaps)

`AchExecutionRouter`, `AchVault`, `AchQuoteEngine`, and the V2/V3/V4 adapters:
- `transferOwnership(newOwner)` now only **proposes**; the new owner must then call `acceptOwnership()`.
- New view: `pendingOwner()`.

`AchVault.setRouter` and `AchQuoteEngine.setRouter` are now **set-once** (revert `"router set"` if called again). The deploy script already calls them exactly once, so normal deploys are unaffected.

Each production adapter also has `setExecutor(executionRouter)`, which is set once by the deployment scripts. An adapter that has not been bound cannot execute swaps.

### 2d. Minimum output is checked on the amount the recipient actually receives

All swap paths now require a nonzero minimum. For transfer-tax output tokens, the router measures the recipient's balance increase after the final taxed transfer and compares that actual amount with `amountOutMin`. The returned `netOut` and `Swapped.netOut` are also the actual recipient increase.

ERC20 protocol fees are credited to `AchVault` only by the vault's measured balance increase. This prevents liabilities from exceeding the taxed tokens the vault actually received.

### 2e. Fee-on-transfer input routing

Use `quoteFeeOnTransferWithOptions(tokenIn, tokenOut, amountIn, adapterMask, maxSplits)` when the input token may tax transfers. It returns `(grossOut, netOut, routeData)` and filters the mask to adapters that explicitly support taxed inputs. The current V2 adapters opt in; generic V3 and V4 adapters do not.

Token taxes can be dynamic, address-dependent, or changed mid-transaction, so there is no safe universal on-chain tax-rate detector. Simulate the complete swap and use conservative slippage. Execution still measures actual balances and rejects a taxed input before an adapter that has not opted in.

### 2f. Breaking deployment constructor changes

These do not change the frontend swap ABI, but deployment and verification tooling must use the new constructors:

```solidity
new AchExecutionRouter(quoteEngine, vault);                 // WUSDC removed
new AchV4Adapter(poolManager);                             // WUSDC removed
new AchV2Adapter(v2Router, v2Factory, customWusdc);        // wrapped profile
new AchV3Adapter(v3Router, v3Factory, v3Quoter, customWusdc);
new AchV2NativeTokenAdapter(v2Router, v2Factory, arcUsdc, 1e12);
new AchV3NativeTokenAdapter(v3Router, v3Factory, v3Quoter, arcUsdc, 1e12);
```

After deploying the execution router, call `setExecutor(router)` once on every adapter. The provided scripts do this automatically.

### 2g. Native profiles and the `0xffff...fffe` address

At the aggregator boundary, `address(0)` always means raw native USDC.

- `NATIVE_PROFILE=wrapped`: each V2/V3 adapter wraps and unwraps through its own configured WUSDC. Initial deployment accepts `V2_NATIVE_ASSET` and `V3_NATIVE_ASSET` (both fall back to `WUSDC`); `add-source.js` requires/accepts `NATIVE_ASSET`, so every router may use a different wrapper. These generic wrapped adapters require 1:1 mint/redeem using the same integer denomination as raw native USDC; a scaled or exchange-rate wrapper needs a dedicated adapter because wrappers have no standard preview API.
- `NATIVE_PROFILE=arc-native`: V2/V3 use Arc's canonical USDC ERC20 interface at `0x3600000000000000000000000000000000000000` and exact `1e12` conversion between native 18-decimal and ERC20 6-decimal units. V4 continues to use `address(0)` directly.

`0xfffffffffffffffffffffffffffffffffffffffe` is Arc's native-transfer system event-emitter address, not a token/currency address. Do not approve it, call `balanceOf` on it, or place it in a V4 `PoolKey`. A router that uses a special calldata marker requires a router-specific adapter based on its verified ABI; it must not be treated as an ERC20.

---

## 3. Migration checklist

- [ ] Recompile and re-export ABIs from `achswap-agg/artifacts/src/*` (router, gasless, quoteEngine, vault, adapters).
- [ ] Update contract addresses (see §4 for the current testnet set; use your fresh mainnet addresses after redeploy).
- [ ] Add `deadline` to every direct `swap` / `swapWithSourceMask` / `batchSwap` call.
- [ ] Remove any `execute` / `executeSplit` / `setTrustedRelayer` / `setLegacyDirectEnabled` usage.
- [ ] If you build/transfer ownership in tooling, update to the two-step flow.
- [ ] Ensure every swap and signed request uses a nonzero minimum based on actual recipient output.
- [ ] For taxed input tokens, call `quoteFeeOnTransferWithOptions`, simulate, and use a conservative minimum.
- [ ] Choose `NATIVE_PROFILE=wrapped` or `NATIVE_PROFILE=arc-native` and bind every adapter executor.
- [ ] No changes to the existing EIP-712 field layouts are required.

---

## 4. Current testnet deployment (arcTestnet, chainId 5042002)

The July 2026 release was deployed and smoke-tested on 2026-07-18. The machine-readable sources of truth are `achswap-agg/deployments/arcTestnet.json`, `achswap-agg/deployments/arcTestnet-rwa.json`, and `v4/deployments/arcTestnet.json`.

| Component | Address / index |
| --- | --- |
| V4 `PoolManager` | `0xa45Cfe5eAc143De3Df3f028AA3799C2f24420619` |
| Direct `AchSwapV4Router` | `0x80E9cB575Ceb00081af61cCe40f09B8063f187f9` |
| `AchVault` | `0xF70021f72A45D0E0BD0dBDF4ce611439BF33DaCa` |
| Wrapped V2 adapter | `0x1cA8aA96364dF3922227D470b798e5d1286817E9` / index `0` |
| Wrapped V3 adapter | `0xc7888F419dd41d46D992d2E4e4AE290c59B4339b` / index `1` |
| V4 adapter | `0x1dB9e4259564eDCE3a3128cEC71f1cBdc3775fF4` / index `2` |
| Arc-native V2 adapter | `0xb600da321f46a0747009b6270DfE04bdB411b754` / index `3` |
| Arc-native V3 adapter | `0x2662ac2FA2021bdFBcbF33c55b600f8E1E6f2e49` / index `4` |
| `AchQuoteEngine` | `0x116DaeA2811cA5a0fBFD473d554db5b411C2Ebea` |
| `AchExecutionRouter` | `0x72951F6Fd254D58803261D031F94efE55965e950` |
| `AchSwapGasless` | `0x2DF5bB891211B3Eb039416b9e41eb9f1020b5dbB` |

The wrapped sources use WUSDC `0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA`. The Arc-native sources use canonical USDC `0x3600000000000000000000000000000000000000` with scale `1e12`. The frontend must derive masks from the recorded indexes; it should not treat wrapped and Arc-native adapters on the same DEX as independent liquidity for an ordinary ERC20-only pair.

Three V4 keys are registered in the aggregator, but the newly deployed manager does not yet have initialized/funded pools. V4 quoting and swaps will remain unavailable until pools are initialized and liquidity is added; contract deployment alone does not create liquidity.

Deploy the wrapped profile with `NATIVE_PROFILE=wrapped`. For the no-wrapper Arc profile use `NATIVE_PROFILE=arc-native`; `DEPLOY_GASLESS` defaults to false in that profile because the legacy direct V2/V3 gasless paths still require a configured WUSDC. Aggregator swaps themselves support the Arc-native adapters.

`AchSwapGasless` still has one immutable WUSDC for its direct V2/V3 methods. If `V2_NATIVE_ASSET` and `V3_NATIVE_ASSET` differ, deploy with `DEPLOY_GASLESS=false` (or use a separately reviewed aggregator-only gasless entry point); the deployment script rejects that mixed-wrapper gasless configuration.

---

## 5. RWA subsystem (separate)

The RWA contracts (`Rwa+ADPOTOR/AchRWAOracle.sol`, `RWAVault.sol`, `RWASynth.sol`, `AchSwapAdapter_v2.sol`) remain separate from `AchQuoteEngine`, but the frontend now points its RWA swap path at the live oracle/vault and the ten synths created by that oracle.

| Component | Address |
| --- | --- |
| `AchRWAOracle` | `0xF7cbaB15393a6fBe98fb262549142162A17B1562` |
| `RWAVault` | `0x062cf7234D067Ff613Dd874755a359Da95c9A0BD` |
| Standalone `AchSwapAdapter` | `0x90e7aD49314e5dcF3529502FbDd0C4746c1B8DB3` |

Pairs `1..10` are AAPL, GOOGL, WTI, GOLD, SILVER, MSFT, TSLA, NATGAS, NVDA, and GBPUSD. Their exact synth addresses and risk parameters are in `achswap-agg/deployments/arcTestnet-rwa.json`. All ten received an initial batch price in transaction `0x55ae95620f30a543af41d4c60770d9f2752eab369866dd48b252749ec13d8421`.

The 15-test Hardhat RWA suite passes through `hardhat.rwa.config.js`, which uses the non-destructive `rwa-contracts-current` junction on this workstation. Their economic/oracle-trust items still need product decisions—especially shared-reserve solvency and submitter governance—so deployment is not equivalent to a completed production audit.
