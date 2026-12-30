# Phase 0 (Gate `G0`) — Arc Mainnet PQ Precompile Verification Report

> **Verification Scope Notice:** Every on-chain result in this report was obtained via **read-only JSON-RPC** (`eth_call`, `eth_estimateGas`, `eth_getCode`, `eth_chainId`, `eth_blockNumber`, `eth_gasPrice`) against live Arc Mainnet. **Zero transactions were broadcast, zero funds were spent, and no on-chain attestations exist.**

---

## 1. Executive Summary (`G0: VERIFIED`)

Live empirical probing against **Arc Mainnet (Chain ID `5042`)** confirmed that the PQ Signature Verify precompile at `0x1800000000000000000000000000000000000004` is active, implements **Pure NIST FIPS 205 `SLH-DSA-SHA2-128s`** with empty context (`ctx = ""`), and **differs materially from our initial pre-probe assumption**:

| Property | Pre-Probe Assumption | Empirically Verified Truth (Arc Mainnet) |
|---|---|---|
| **Address** | `0x1800000000000000000000000000000000000004` | **Confirmed:** `0x1800000000000000000000000000000000000004` (`eth_getCode` = `0xef`) |
| **Input Encoding** | Raw packed `pk ‖ sig ‖ msg` (no selector) | **ABI-dispatched Solidity function** — raw input reverts `Error("Invalid selector")` |
| **Function Signature** | *(assumed none)* | **`verifySlhDsaSha2128s(bytes publicKey, bytes message, bytes signature) external view returns (bool)`** |
| **Function Selector** | *(assumed none)* | **`0xbf4db8ba`** (`keccak256("verifySlhDsaSha2128s(bytes,bytes,bytes)")[0..4]`) |
| **Argument Order** | *(assumed `pk, sig, msg`)* | **`(publicKey, message, signature)`** (`32 B`, arbitrary `bytes`, `7856 B`) |
| **FIPS 205 Mode** | Unverified (`Pure` vs `Internal`) | **Pure FIPS 205 (`ctx = ""`)** — pass bare message `M`; precompile prepends `0x00 ‖ 0x00 ‖ M` internally |
| **Invalid Signature Result** | Unverified (`false` vs revert) | **Returns 32-byte `bool(false)` (`0x00…00`) without reverting** (when lengths are valid) |
| **Malformed Input Result** | Unverified | **Reverts with explicit `Error(string)`** (`Input too short`, `Invalid selector`, `Invalid verifying key length`, `Invalid signature length`, `Execution reverted`) |
| **Absent Slot (`0x1800…0005`, `…0099`)** | Unverified | `eth_getCode` = `0xef` (EIP-3541 invalid opcode); calls **revert with `OpcodeNotFound`** (never silently succeed) |
| **Direct Call Gas (32 B msg)** | ~355k–545k estimate | **`382,528` gas** (`148,352` intrinsic + `234,176` precompile exec; valid == invalid gas) |
| **Direct Call Cost (Arc USDC)** | ~\$0.007–\$0.011 estimate | **`\$0.00765` USDC** at 20 gwei floor / **`\$0.00956` USDC** at 25 gwei live |

---

## 2. Canonical Solidity Interface (Verified)

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IArcPQSignatureVerify {
    /// @notice Verifies a Pure NIST FIPS 205 SLH-DSA-SHA2-128s signature (empty context).
    /// @dev Precompile address on Arc Mainnet (chainId 5042):
    ///      0x1800000000000000000000000000000000000004
    ///      Selector: 0xbf4db8ba
    ///      Reverts if publicKey.length != 32 ("Invalid verifying key length")
    ///      or signature.length != 7856 ("Invalid signature length").
    ///      Returns false (does not revert) on cryptographic verification failure.
    function verifySlhDsaSha2128s(
        bytes calldata publicKey,
        bytes calldata message,
        bytes calldata signature
    ) external view returns (bool);
}
```

---

## 3. Environment & Verification Runs

- **Script:** `quantum-arc/scripts/probe-pq-precompile.mjs`
- **RPC Host:** `rpc.mainnet.arc.io` (public Arc Mainnet RPC, zero credentials)
- **Runtime:** Node `v26.3.0`, OpenSSL `3.5.6`, `@noble/post-quantum@0.8.0` (upgraded from initial `0.5.4` probe)
- **Network Confirmed:** `eth_chainId` = `5042` (Arc Mainnet)
- **Pinned Runs:**
  1. **Initial Full Matrix + Gas + 5-Iteration Benchmarks (`@noble/post-quantum@0.5.4`):** `2026-12-17T22:22:42Z`, Block **`#36906019`** (`0x2332423`), Gas Price `25 gwei` (`25,000,000,000 wei`). Confirmed all cryptographic/gas/benchmark findings and revealed `<4B` calldata reverts with `Input too short` (more specific than `Invalid selector`).
  2. **Clean Exit-0 Verification Run (`--skip-bench`, `@noble/post-quantum@0.5.4`):** `2026-12-17T22:28:06Z`, Block **`#36906666`** (`0x23326aa`), Gas Price `25 gwei`. **25 / 25 assertions passed (exit code `0`)**.
  3. **Upgraded Full Matrix + Gas + 5-Iteration Benchmarks (`@noble/post-quantum@0.8.0`):** `2026-12-20T13:53:48Z`, Block **`#37363348`** (`0x23a1e94`), Gas Price `25 gwei`. **25 / 25 assertions passed (exit code `0`)** with identical gas costs and ~10× faster pure-JS signing.

---

## 4. Cross-Implementation FIPS 205 Verification

Two completely independent FIPS 205 (`SLH-DSA-SHA2-128s`) implementations were cross-verified locally and against Arc Mainnet's Reth precompile:

| Check | Result |
|---|---|
| `@noble/post-quantum@0.8.0` key & sig sizes | `pk = 32 B`, `sk = 64 B`, `sig = 7,856 B` |
| Node `v26.3.0` / OpenSSL `3.5.6` key & sig sizes | `pk = 32 B` (trailing 32 B of 50 B SPKI), `sig = 7,856 B` |
| `@noble` verifies OpenSSL `3.5.6` signature | **`true`** |
| OpenSSL `3.5.6` verifies `@noble` Pure signature (`ctx = ""`) | **`true`** |
| OpenSSL `3.5.6` verifies `@noble` Internal signature (no `0x00 ‖ 0x00`) | **`false`** (expected) |
| Arc Mainnet precompile verifies `@noble` Pure signature (deterministic & hedged) | **`true`** (`POS-01`, `POS-02`) |
| Arc Mainnet precompile verifies OpenSSL `3.5.6` signature | **`true`** (`POS-03`) |

---

## 5. Complete 25-Case Live Matrix (Block `#36906666`)

All cases executed read-only via `eth_call` pinned to block `#36906666` (`0x23326aa`):

| ID | Category | Test Case | Calldata Bytes | Observed Result | Status |
|---|---|---|---:|---|---|
| `POS-01` | Positive | Deterministic `@noble` Pure sig (32 B msg) | 8,132 | `OK len=32 bool=true` | PASS |
| `POS-02` | Positive | Hedged `@noble` Pure sig (32 B msg) | 8,132 | `OK len=32 bool=true` | PASS |
| `POS-03` | Positive | Independent OpenSSL `3.5.6` sig (32 B msg) | 8,132 | `OK len=32 bool=true` | PASS |
| `POS-04` | Positive | Empty message (0 B msg) | 8,100 | `OK len=32 bool=true` | PASS |
| `POS-05` | Positive | Arbitrary UTF-8 message (51 B msg) | 8,164 | `OK len=32 bool=true` | PASS |
| `POS-06` | Positive | Large message (256 B msg) | 8,356 | `OK len=32 bool=true` | PASS |
| `POS-07` | Positive | 1 KiB message (1,024 B msg) | 9,124 | `OK len=32 bool=true` | PASS |
| `NEG-01` | Negative | 1-bit flip in sig byte `0` | 8,132 | `OK len=32 bool=false` | PASS |
| `NEG-02` | Negative | 1-bit flip in sig middle byte `4000` | 8,132 | `OK len=32 bool=false` | PASS |
| `NEG-03` | Negative | 1-bit flip in sig last byte `7855` | 8,132 | `OK len=32 bool=false` | PASS |
| `NEG-04` | Negative | 1-bit flip in message byte `0` | 8,132 | `OK len=32 bool=false` | PASS |
| `NEG-05` | Negative | Wrong 32 B public key (second keypair) | 8,132 | `OK len=32 bool=false` | PASS |
| `NEG-06` | Framing | Internal FIPS 205 sig (no `0x00 ‖ 0x00`) | 8,132 | `OK len=32 bool=false` | PASS |
| `NEG-07` | Framing | Pre-framed `0x00 ‖ 0x00 ‖ msg` + Pure sig | 8,164 | `OK len=32 bool=false` | PASS |
| `NEG-08` | Framing | Non-empty FIPS 205 context (`ctx = 0x01`) | 8,132 | `OK len=32 bool=false` | PASS |
| `MAL-01` | Malformed | Empty calldata (0 B) | 0 | `REVERT: Input too short` | PASS |
| `MAL-01B` | Malformed | 3-byte calldata (`< 4 B` selector) | 3 | `REVERT: Input too short` | PASS |
| `MAL-02` | Malformed | Wrong selector `verify(bytes,bytes,bytes)` (`0xde8f50a1`) | 8,132 | `REVERT: Invalid selector` | PASS |
| `MAL-03` | Malformed | Valid selector `0xbf4db8ba` with missing ABI body | 4 | `REVERT: Execution reverted` | PASS |
| `MAL-04` | Malformed | Truncated `publicKey` (31 B) | 8,132 | `REVERT: Invalid verifying key length` | PASS |
| `MAL-05` | Malformed | Oversized `publicKey` (33 B) | 8,164 | `REVERT: Invalid verifying key length` | PASS |
| `MAL-06` | Malformed | Truncated `signature` (7,855 B) | 8,132 | `REVERT: Invalid signature length` | PASS |
| `MAL-07` | Malformed | Oversized `signature` (7,857 B) | 8,132 | `REVERT: Invalid signature length` | PASS |
| `ABS-01` | Absent | Unassigned precompile slot `0x1800…0005` | 8,132 | `REVERT: OpcodeNotFound` | PASS |
| `ABS-02` | Absent | Unassigned precompile slot `0x1800…0099` | 8,132 | `REVERT: OpcodeNotFound` | PASS |

**Additional selector negative probes (earlier discovery run):**
`verifySlhDsaSha2128s(bytes,bytes,bytes,bytes)` (`0xc8d653d6`), `verifySlhDsaSha2128sWithContext(bytes,bytes,bytes,bytes)` (`0x47ccf4e8`), `verify(bytes,bytes,bytes)` (`0xde8f50a1`), `verify(bytes,bytes,bytes,bytes)` (`0x067874cf`), and `verify(uint8,bytes,bytes,bytes)` (`0x2f0853a3`) all reverted with `Invalid selector`.

---

## 6. Gas & Calldata Cost Analysis (`eth_estimateGas`)

Measured directly against `0x1800000000000000000000000000000000000004` on Arc Mainnet (blocks `#36906019` and `#36906666`, identical to the single gas unit):

| Sample | Calldata (0B / nzB) | `eth_estimateGas` | EIP-2028 Intrinsic | EIP-7623 Floor | Implied Precompile Exec | Cost @ 20 gwei Floor | Cost @ 25 gwei Live |
|---|---:|---:|---:|---:|---:|---:|---:|
| `valid_0B_msg` | 8,100 (221 / 7,879) | **382,115** | 147,948 | 338,370 | 234,167 | \$0.00764 | \$0.00955 |
| `valid_32B_msg` | 8,132 (230 / 7,902) | **382,528** | 148,352 | 339,380 | 234,176 | **\$0.00765** | **\$0.00956** |
| `valid_256B_msg` | 8,356 (231 / 8,125) | **386,171** | 151,924 | 348,310 | 234,247 | \$0.00772 | \$0.00965 |
| `valid_1024B_msg` | 9,124 (234 / 8,890) | **398,665** | 164,176 | 378,940 | 234,489 | \$0.00797 | \$0.00997 |
| `invalid_sig_32B_msg` | 8,132 (230 / 7,902) | **382,528** | 148,352 | 339,380 | 234,176 | **\$0.00765** | **\$0.00956** |

**Key Gas Findings:**
1. **Base precompile execution gas is ~`234,167` gas** plus ~`10` gas per 32-byte word of message (`+9` at 32 B, `+80` at 256 B, `+322` at 1,024 B).
2. **EIP-7623 calldata floor does NOT bind for messages ≤ 1 KiB:** For a 32-byte digest, total execution gas (`382,528`) exceeds the EIP-7623 floor (`339,380`) by `43,148` gas. (For much larger messages > ~2.5 KiB, EIP-7623 floor grows at `40` gas/nonzero byte vs `16 + 0.3125` gas/byte, so contracts should always verify **32-byte domain-separated digests**, never raw multi-KB blobs.)
3. **Constant gas for valid vs invalid signatures:** Both valid and 1-bit-flipped invalid signatures consume exactly `382,528` gas.
4. **Wrapper Contract Budget Planning:** An outer contract (`AchPQKeyRegistry`, `AchPQSignatureEnforcer`, or `AchPQSafeGuard`) forwarding a 32-byte digest + 7,856-byte signature adds outer ABI overhead + storage/logic gas → plan **`~430k–520k` total gas (`~\$0.009–\$0.013` USDC at 20–25 gwei)** per single-signature transaction, and **`~800k–950k` gas (`~\$0.016–\$0.024` USDC)** for a 2-of-3 Treasury Safe quorum transaction.

---

## 7. Local Signing & Verification Benchmarks (Critical for Gate `G3` & Extension UX)

Measured over 5 iterations on this Windows x64 workstation (AMD Ryzen 5 PRO 3500U, Node `v26.3.0`, OpenSSL `3.5.6`, `@noble/post-quantum@0.8.0`):

| Implementation & Operation | Min (ms) | Median (ms) | Avg (ms) | Max (ms) |
|---|---:|---:|---:|---:|
| `@noble/post-quantum@0.8.0` `keygen` (pure JS) | 154.4 | **159.4** | 162.7 | 178.1 |
| `@noble/post-quantum@0.8.0` `sign` deterministic 32 B (pure JS) | 1,160.5 | **1,375.8** | 1,364.8 | 1,559.5 |
| `@noble/post-quantum@0.8.0` `sign` hedged 32 B (pure JS) | 1,130.5 | **1,164.6** | 1,209.7 | 1,356.7 |
| `@noble/post-quantum@0.8.0` `verify` 32 B (pure JS) | 1.6 | **1.7** | 1.7 | 1.7 |
| OpenSSL `3.5.6` `keygen` (native C) | 65.4 | **65.9** | 68.7 | 74.6 |
| OpenSSL `3.5.6` `sign` 32 B (native C) | 650.7 | **675.0** | 755.0 | 985.3 |
| OpenSSL `3.5.6` `verify` 32 B (native C) | 0.7 | **1.1** | 1.3 | 2.9 |

**Architectural Implications (Applied in Steps 2–5):**
1. **Browser Extension (`Arc PQ Signer`, Step 2):** Upgrading from `@noble/post-quantum@0.5.4` (~13.8 s deterministic / ~13.1 s hedged) to **`@noble/post-quantum@0.8.0`** cut pure-JS `SLH-DSA-SHA2-128s` signing down to **~1.16–1.38 seconds median** (~10× speedup on the same hardware without weakening any cryptographic parameters). Signing still runs inside a dedicated worker/offscreen context so the popup UI stays responsive on slower CPUs.
2. **Backend Agent Co-Signer (Step 4):** On Node 24/26 Linux VPS (OpenSSL 3.5+), native async `node:crypto` (`crypto.sign` with `slh-dsa-sha2-128s` on libuv's worker pool) signs in **~0.68 s** non-blocking.
3. **Verification Everywhere:** Off-chain verification takes only **1.1–1.7 ms**, making client-side pre-flight signature verification essentially free before submitting any Arc transaction.

---

## 8. Deterministic Reproducible Phase 0 Test Vector

Reproduce by running `node quantum-arc/scripts/probe-pq-precompile.mjs` (or with `--skip-bench`):

- **Algorithm:** `SLH-DSA-SHA2-128s` (NIST FIPS 205 Pure, empty context `ctx = ""`, deterministic `extraEntropy: false`)
- **48-byte Seed:** `0x2a3b4c5d6e7f90a1b2c3d4e5f60718293a4b5c6d7e8fa0b1c2d3e4f5061728394a5b6c7d8e9fb0c1d2e3f40516273849`
- **32-byte Public Key:** `0x4a5b6c7d8e9fb0c1d2e3f40516273849487662caad7ccded4aa8b0dded3dee1d`
- **32-byte Message (`sha256("achswap-quantum-arc-phase0-canonical-v1")`):** `0x1ae721a32cce96b811ab3ce6e00994866d228c2de6a9a7bc4b178e042c208c6c`
- **7,856-byte Signature SHA-256:** `0x787b1f76a032428443c8fc79b6252fc8ab21e395f7685db14b00ba89f359291c`
  - First 16 bytes: `0x4acc3c8f500b2c7585192fb184c3c0a9`
  - Last 16 bytes: `0x6586e9a2af91e66b6f1bd7c98cec60a6`
- **8,132-byte ABI Calldata (`0xbf4db8ba` + `(pk, msg, sig)`) SHA-256:** `0x5ef83bd7837f2417690d375a0c34abfd4f7479b32abfa9325f1baf57a411a1da`
- **Observed Return on Arc Mainnet (`#36906019` & `#36906666`):** `0x0000000000000000000000000000000000000000000000000000000000000001` (`bool(true)`)
