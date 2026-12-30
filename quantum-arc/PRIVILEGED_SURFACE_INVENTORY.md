# Arc Mainnet Privileged Surface Inventory (`0x0dbd…BCf0`)

> **Status:** Read-only on-chain inventory for **Gate `G6` (`AchPQSafeGuard`)** planning. **Zero modifications have been made to `0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0`.** Separate explicit governance sign-off and live disposable-Safe drills are required before ever installing a guard on the Treasury Safe.

---

## 1. Treasury Safe Live Introspection (Arc Mainnet, Chain ID `5042`)

Read via `eth_call` / `eth_getStorageAt` against `https://rpc.mainnet.arc.io`:

| Field | Observed On-Chain Value |
|---|---|
| **Safe Address** | `0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0` |
| **Safe `VERSION()`** | **`1.4.1`** |
| **Threshold / Owners** | **2-of-3** (`0xad27…59B19`, `0x5390…56FDf`, `0x3fd0…52E80`) |
| **Enabled Modules (`getModulesPaginated`)** | **`[]` (0 modules enabled)** |
| **Guard Storage Slot (`0x4a20…3864`)** | `0x0000000000000000000000000000000000000000` (none installed) |
| **Fallback Handler Slot (`0x6c9a…18d5`)** | `0xfd0732dc9e303f09fcef3a7388ad10a83459ec99` (Safe v1.4.1 `CompatibilityFallbackHandler`) |

### Critical Safe v1.4.1 Architectural Constraints & Hard Pre-Install Requirements

#### 1. Module Bypass Surface (`execTransactionFromModule`)
Safe **v1.4.1** does **not** implement `setModuleGuard` (introduced in Safe v1.5.0). Any enabled Safe module executes via `execTransactionFromModule`, which bypasses `Guard.checkTransaction`.
- Because `0x0dbd…BCf0` currently has **zero enabled modules**, `AchPQSafeGuard` **unconditionally blocks `enableModule(address)` (`0x610b5925`)** AND **unconditionally blocks `Operation.DelegateCall`** (`MultiSend` / arbitrary delegatecall) even with PQ signatures.

#### 2. `CompatibilityFallbackHandler` (`0xfd07…ec99`) EIP-1271 Pure-ECDSA Bypass (`SOL-04`)
The Treasury Safe currently has Safe v1.4.1's default `CompatibilityFallbackHandler` (`0xfd0732dc9e303f09fcef3a7388ad10a83459ec99`) installed at `FALLBACK_HANDLER_SLOT` (`0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5`, `keccak256("fallback_manager.handler.address")`).
- `CompatibilityFallbackHandler.isValidSignature(bytes32,bytes)` validates EIP-1271 signatures strictly via Safe ECDSA owner threshold (`checkSignatures`), **completely bypassing `Guard.checkTransaction`**.
- If left installed alongside active ERC-20 allowances, compromised ECDSA owners could sign EIP-1271 Permit2 witness transfers, Limit Order Protocol (`AchLimitOrderProtocol`) orders, or any other EIP-1271-honoring spender approvals and drain approved Treasury assets without a single PQ signature.
- `AchPQSafeGuard` exposes an on-chain view helper `isSafeFallbackHandlerCleared()` reading `FALLBACK_HANDLER_SLOT` via `ISafeV141(safe).getStorageAt(...)` so governance and pre-flight scripts can verify the slot is zeroed on-chain.

#### 3. Mandatory Pre-Install Gate Checklist (ALL Required Before `setGuard`)
Prior to installing `AchPQSafeGuard` on `0x0dbd…BCf0`, governance MUST verify and execute **all** of the following:
1. **Zero Safe Modules:** Re-verify `getModulesPaginated(SENTINEL, 10)` returns `[]` (0 enabled modules).
2. **Clear or Replace Fallback Handler:** Execute `setFallbackHandler(address(0))` (or replace with a dedicated PQ-enforcing fallback handler) and verify `guard.isSafeFallbackHandlerCleared() == true` (for cleared mode) before enabling the guard.
3. **Zero Active ERC-20 Allowances to EIP-1271 Spenders:** Audit all ERC-20 token holdings of `0x0dbd…BCf0` and verify (or revoke to `0`) every active allowance to **Permit2**, **Limit Order Protocol (`AchLimitOrderProtocol`)**, routers, or any other EIP-1271-aware spender contract.

---

## 2. Governed Arc Mainnet Protocol Contracts (`shared/deployment-config.js`)

| Contract | Arc Address | Owner / Privileged Role | Alternate / Non-Safe Admin Paths |
|---|---|---|---|
| **`AchRouteExecutorV3`** | `0xC78789b1c32DF7Dc2d92CE5795777AC5F3E0c1Cb` | Safe `0x0dbd…BCf0` (`Ownable2Step`) | None (protocol fees, adapter registry, rescue all Safe-owned) |
| **`AchSponsoredExecutorV5`** | `0xc71698D0992749315BE73D23F23F1876A3997643` | Safe `0x0dbd…BCf0` (`Ownable2Step`) | Relayer keys (`RELAYER_PRIVATE_KEYS`) can submit signed user orders only; cannot change fee/router/whitelist |
| **`AchLimitOrderProtocol`** | `0x00000000889E547Cee4774354dF428D4eD9C2aeB` | Safe `0x0dbd…BCf0` (`Ownable2Step` pause only) | Permissionless order settlement; Safe cannot seize user funds |
| **`AchFeeTaker`** | *(deployed on Arc per `docs/limit-orders.md`)* | Safe `0x0dbd…BCf0` (`Ownable2Step`) | Immutable max fee cap; Safe sets fee bps/recipient within cap |
| **`AchLimitFiller`** | *(deployed on Arc per `docs/limit-orders.md`)* | Safe `0x0dbd…BCf0` (`Ownable2Step`) | Immutable 2-target swap allowlist; stateless; zero user approvals |

### Honest Residual Risk Disclosure
- **Non-Safe operational keys (relayer, keeper, agent relayer):** Protected by on-chain contract invariants (user signatures / Permit2 / immutable allowlists / DelegationManager caveats), **not** by `AchPQSafeGuard`.
- **Safe Recovery Trade-Off:** `AchPQSafeGuard` includes a 7-day emergency disable path (`queueEmergencyDisable` → delay → `executeEmergencyDisable` → `setGuard(address(0))`) protected by an **independently secured `recoveryCanceler`** AND 2-of-3 PQ quorum cancellation. If an attacker compromises *both* 2-of-3 Safe ECDSA owners *and* `recoveryCanceler`, and cold PQ holders fail to cancel within 7 days, the guard can be removed. Conversely, if *both* 2-of-3 PQ keys and Safe ECDSA access are permanently lost, recovery is impossible.
