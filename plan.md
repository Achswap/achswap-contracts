# AchSwap Contracts — Base Mainnet (`8453`) & Upgrade Plan

> **Branch:** `feat/base` (branched from `aero-cl-adapter-7` @ `d93b3e0`, containing `AchRouteExecutorV2` + Adapters 2–8 incl. Infinity CL)  
> **Companion full-stack plan:** `../achswapv3/docs/base-plan.md` (same branch `feat/base`)  
> **Date:** 2026-12-08  
> **Audit status:** Planning only — **no code changed, no contract deployed**. Every new/modified contract below requires a Foundry Base mainnet-fork fuzz/invariant test suite and dedicated security review prior to mainnet deployment.

---

## 1. Pending Arc Mainnet (`5042`) Security & Hygiene Actions

1. **`L-1` — Revoke deprecated v1 `AchRouteExecutor` (`0x1B844738455b8060D12839331b35893526E9d314`) on `AchSponsoredExecutorV3` (`0x5D5B486D032Da0B9d02651375CEe1107D40bef0b`):**
   - No new deploy. Execute `removeTarget(v1)` and `removeApprovalTarget(v1)` from owner; verify both `isExecutionTarget(v1)` and `isApprovalTarget(v1)` return `false`.
2. **`M-01` — Ownership transfer to Safe multisig** (`SECURITY-REVIEW-2026-10.md`):
   - Transfer `AchRouteExecutorV2` and `AchV4HookAdapterV2` ownership from single EOA (`0x5820...DC11`) to the 2-of-3 Safe via `Ownable2Step` (`transferOwnership` → `acceptOwnership`).
3. **EIP-1153 note:** Already implemented in `AchRouteExecutorV2` (`ReentrancyGuardTransient` + transient payment slots `PAY_ADAPTER`, `PAY_TOKEN`, `PAY_LEFT`). Base (`8453`) also natively supports EIP-1153 (Cancun/Ecotone).
4. **Protocol fee:** Stays a single global `feeConfig.protocolFeeBps` (`0 bps` regular/API, `MAX_PROTOCOL_FEE_BPS = 100`, `12 bps` gasless via partner slot). Per-pair fee tiering (`P2-5`) stays **out of scope**.

---

## 2. Why `AchRouteExecutorV2` Cannot Deploy Unchanged on Base

| Behavior | Arc Mainnet (`5042`) | Base Mainnet (`8453`) | Required Change |
|---|---|---|---|
| Native currency ↔ ERC-20 | Native USDC (`0x0`, 18 dec) and `0x3600...` (6 dec) are **one balance** (`nativeScale = 1e12`) | Native **ETH** (`0x0`, 18 dec) and **WETH9** (`0x4200000000000000000000000000000000000006`, 18 dec) are **separate balances** | Wrap `msg.value` via `WETH9.deposit{value}()` on native input; unwrap via `WETH9.withdraw(nominalNet)` on native output |
| V4 native pools (`currency0 == address(0)`) | `AchV4HookAdapterV2` pays ERC-20 `0x3600` to itself and calls `settle{value}` directly | Must unwrap `WETH9` → ETH before `poolManager.settle{value}()`, and re-wrap ETH output → `WETH9` (or track native ETH in executor) | `AchV4HookAdapterBase` (with `receive() external payable {}` restricted to WETH/PoolManager) |
| Infinity CL native pools | `AchInfinityCLAdapterV2` rejects `currency == address(0)` | Add optional `WETH9` unwrap/wrap inside `lockAcquired` callback | `AchInfinityCLAdapterBase` |
| Safe `feeRecipient` & `owner` | `0x0dbd...BCf0` (Arc Safe) | Must be a **verified Safe deployed on Base** controlled by the team | Deploy/verify Base Safe **before** any Base deployment |

### Optional Lower-Gas Upgrades (`AchRouteExecutorV3` vs `AchRouteExecutorV2Evm`)
- **Option A (`AchRouteExecutorV2Evm` — fastest, minimal audit diff):** Keep exact `ROUTE_VERSION = 2` layout + swap `nativeAlias` direct balance assumption for `IWETH9` deposit/withdraw.
- **Option B (`AchRouteExecutorV3` — lowest gas on both Base & Arc):**
  - **DAG / node-merge route format (`ROUTE_VERSION = 3`):** Cuts multi-hop split gas **30–60%** and allows sharing `singleUse` pools as merged legs.
  - **Tightly packed adapter calldata:** Replaces 32-byte padded `abi.encode` payloads (`64 B` → `23 B`), saving **~50–65% Base L1 calldata fee**.
  - **Single upfront `safeTransferFrom` flag:** For standard (non-taxed) ERC-20s, saves **`~25k–35k` gas per extra branch** (keeps per-branch pull bit for exotic taxed tokens).
  - **Optional `executeWithPermit2`:** 1-signature ERC-20 swaps without a separate `approve` transaction.
  - **`L-02` fee accounting:** Optionally record actual balance-delta credit on `protocolFee` / `partnerFee` transfers so `Executed` matches exact receipts on taxed output tokens.

---

## 3. Verified Base Mainnet (`8453`) Contract & Factory Addresses *(verified 2026-12-08)*

### Core Singletons
- **WETH9:** `0x4200000000000000000000000000000000000006`
- **USDC:** `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`
- **Permit2:** `0x000000000022D473030F116dDEE9F6B43aC78BA3`
- **Multicall3:** `0xcA11bde05977b3631167028862bE2a173976CA11`
- **Uniswap V4 PoolManager:** `0x498581fF718922c3f8e6A244956aF099B2652b2b` *(Quoter `0x0d5e0f971ed27fbff6c2837bf31316121532048d`, StateView `0xa3c0c9b65bad0b08107aa264b0f3db444b867a71`)*
- **PancakeSwap Infinity:** Vault `0x238a358808379702088667322f80aC48bAd5e6c4`, CLPoolManager `0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b`, BinPoolManager `0xC697d2898e0D09264376196696c51D7aBbbAA4a9`
- **Balancer V2 Vault:** `0xBA12222222228d8Ba445958a75a0704d566BF2C8`
- **Balancer V3 Vault:** `0xbA1333333333a1BA1108E8412f11850A5C319bA9`
- **Curve:** AddressProvider `0x5ffe7FB82894076ECB99A30D6A32e969e6e35E98`, StableSwapNG Factory `0xd2002373543Ce3527023C75e7518C274A51ce712`, TwoCrypto NG `0xc9Fe0C63Af9A39402e8a5514f9c43Af0322b665F`, TriCrypto NG `0xA5961898870943c68037F6848d2D866Ed2016bcB`
- **Fluid DEX T1:** DexFactory `0x91716C4EDA1Fb55e84Bf8b4c7085f84285c19085`, Liquidity `0x52Aa899454998Be5b000Ad077a46Bbe360F4e497`

### Factories by Adapter Family

| Priority | Adapter | Contract | Verified Base Factories (`8453`) | Fork Checks Needed |
|---|---|---|---|---|
| **P0** | **2** | `AchV2PairAdapterV2` *(reuse)* | Uniswap V2 `0x8909dc15e40173ff4699343b6eb8132c65e18ec6`<br>Alien Base V2 `0x3e84d913803b02a4a7f027165e8ca42c14c0fde7`<br>BaseSwap V2 `0xfda619b6d20975be80a10332cd39b9a4b0faa8bb`<br>SushiSwap V2 `0x71524b4f93c58fcbf659783284e38825f0622859`<br>SwapBased V2 `0x04C9f118d21e8B767D2e50C946f0cC9F6C367300`<br>Pancake V2 `0x02a84c1b3BBD7401a5f7fa98a384EBC70bB5749E`<br>Dackie V2 `0x591f122D1df761E616c13d265006fcbf4c6d6551`<br>SharkSwap V2 `0x57592d44eb60011500961ef177bff8d8691d5a8b`<br>Omni V2 `0x7d9d51267f7e9e6b46a48e0a75c0086f46777087` | Exact `multiplier`/`denominator` fee per factory (some are `9975/10000`, Alien Base may be `9984/10000`) |
| **P0** | **3** | `AchV3PoolAdapterV2` *(reuse)* | Aero CL (new) `0x9cb220581b91b0c83223012fe69688b92ad07a76`<br>Aerodrome CL v1 `0x5e7bb104d84c7cb9b682aac2f3d509f5f406809a`<br>Aerodrome CL v2 `0xade65c38cd4849adba595a4323a8c7ddfe89716a`<br>Aerodrome CL v3 `0xf8f2eb4940cfe7d13603dddd87f123820fc061ef`<br>Uniswap V3 `0x33128a8fc17869897dce68ed026d694621f6fdfd`<br>Pancake V3 `0x0bfbcf9fa4f9c56b0f40a671ad40e0805a091865`<br>Sushi V3 `0xc35dadb65012ec5796536bd9864ed8773abc74c4`<br>Alien Base CL `0x0fd83557b2be93617c9c1c1b6fd549401c74558c`<br>BaseSwap V3 `0x38015D05f4fEC8AFe15D7cc0386a126574e8077B`<br>Dackie V3 `0x3D237AC6D2f425D2E890Cc99198818cc1FA48870`<br>Thick `0xe6da85feb3b4e0d6aed95c41a125fba859bb9d24` | Fingerprint exact `keyMode` (`KEY_FEE` vs `KEY_TICK_SPACING`) & callback selector (`uniswapV3SwapCallback` vs `pancakeV3SwapCallback` vs custom) on Base fork |
| **P0** | **4** | `AchV4HookAdapterBase` *(update)* | Uniswap V4 PoolManager `0x498581fF718922c3f8e6A244956aF099B2652b2b` | Native ETH `currency0 == address(0)` wrap/unwrap + hook deny list owned by Safe |
| **P0** | **9** | `AchSolidlyV2Adapter` *(new)* | Aerodrome V2 `0x420dd381b31aef6683db6b902084cb0ffece40da`<br>Aero Basic `0x8e6a9fcd1d638cc760ffba397605fe3355de76d2` | Verify `getPool(a, b, bool stable)` + `pool.getAmountOut(amountIn, tokenIn)` volatile & stable pools |
| **P1** | **8** | `AchInfinityCLAdapterBase` *(update)* | CLPoolManager `0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b` / Vault `0x238a3588...` | Native ETH pool support |
| **P1** | **10** | `AchAlgebraAdapter` *(new)* | QuickSwap V4 `0xc5396866754799b9720125b104ae01d935ab9c7b`<br>Hydrex Integral `0x36077d39cdc65e1e3fb65810430e5b2c4d5fa29e`<br>Treble V4 `0xac900f12fb25d514e3ccfe8572b153a9991ca4e7` | `poolByPair(token0, token1)` + `algebraSwapCallback` |
| **P1** | **11** | `AchCurveAdapter` *(new)* | StableSwapNG `0xd2002373...`, TwoCrypto `0xc9Fe0C63...`, TriCrypto `0xA5961898...` | Factory pool validation (`find_pool_for_coins` / `get_coin_indices`) + exact approval reset to 0 |
| **P1** | **12** | `AchBalancerAdapter` *(new)* | Vault V2 `0xBA122222...`, Vault V3 `0xbA133333...` | Pool registration verification + V3 `unlock` callback guard |
| **P1** | **13** | `AchFluidDexAdapter` *(new)* | DexFactory `0x91716C4E...` | Pool factory verification + transient `dexCallback` guard |
| **P1** | **14** | `AchSolidlyV3Adapter` *(check)* | Solidly V3 `0x70fe4a44ea505cfa3a57b95cf2862d4fd5f0f687` | Check if ABI fits Adapter 3 directly |
| **P2** | **15–18, 6** | Maverick V2, LB/DLMM, Sky LitePSM, Virtuals Bonding, Signed RFQ | Maverick `0x0a7e848a...`, SectorOne `0x217da3e5...`, Sky LitePSM `0x1601843c...`, Virtuals BondingProxy `0xF66DeA7b...` (`factory 0x158d7cca...`, `router 0x8292b43a...`) | Add post-launch behind 48h `CONFIG_DELAY` |

---

## 4. KyberSwap & External Aggregator Routers on Base (Reference for Gasless Allowlist if Phase 4 ships)

- **KyberSwap `KSAggregationRouterV3`:** `0x6868d319c8c9a78f7d39dc3602c5c917315132d7`
- **KyberSwap `MetaAggregationRouterV2`:** `0x6131B5fae19EA4f9D964eAc0408E4408b66337b5`
- **LI.FI `LiFiDiamond`:** `0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE`

---

## 5. Mandatory Verification Before Any Base Mainnet Deploy

1. **No Arc contracts modified in place** unless explicitly reviewed (Arc deployment manifests remain intact).
2. **Foundry Base mainnet-fork test suite** (`forge test --fork-url $BASE_RPC_URL`):
   - Real swap parity on **every** factory in every adapter (both directions, `ETH → ERC20`, `ERC20 → ETH`, `ERC20 → ERC20`).
   - Negative security tests: unregistered factory, forged callback sender, callback replay, partial fill, reentrancy, expired deadline, stale `feeConfigVersion`, `partner.bps > 100`, refused recipient (`address(0)`, executor, adapter), zero leftover balance between swaps, timelock bypass attempt.
   - Gas benchmark comparing `AchRouteExecutorV2Evm` / `V3` vs direct pool & KyberSwap on 1-leg, 2-hop, and 4-branch Base routes (both L2 execution gas and compressed calldata size).
3. **Bytecode & Etherscan/BaseScan verification** (reusing `scripts/check-aggregator-bytecode.js` pattern) + Safe ownership transfer verified before `activate()`.
4. **Separate dedicated security audit** before holding production user approvals.
