#!/usr/bin/env node
/**
 * Phase 0 (Gate G0) — Read-Only Empirical Verification Probe
 * Arc Mainnet PQ Signature Verify Precompile (SLH-DSA-SHA2-128s / NIST FIPS 205)
 *
 * Precompile Address: 0x1800000000000000000000000000000000000004
 * Verified Interface: verifySlhDsaSha2128s(bytes publicKey, bytes message, bytes signature) view returns (bool)
 * Verified Selector:  0xbf4db8ba
 * Network:            Arc Mainnet (chainId 5042) — read-only JSON-RPC only (zero funds spent, zero txs sent)
 *
 * Cross-checks TWO independent FIPS 205 implementations:
 *   1. @noble/post-quantum@0.8.0 (pure JS/TS — used by Arc PQ Signer & AchSwap tooling)
 *   2. Node.js OpenSSL 3.5+ built-in SLH-DSA-SHA2-128s (independent C implementation)
 *
 * All on-chain checks below are read-only eth_call / eth_estimateGas verifications,
 * NOT on-chain transaction attestations.
 */

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath } from "node:url";
import { slh_dsa_sha2_128s } from "@noble/post-quantum/slh-dsa.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const NOBLE_VERSION = JSON.parse(
  fs.readFileSync(path.resolve(__dirname, "..", "node_modules", "@noble", "post-quantum", "package.json"), "utf8"),
).version;

const RPC_URL = process.env.ARC_RPC_URL || "https://rpc.mainnet.arc.io";
const PQ_PRECOMPILE = "0x1800000000000000000000000000000000000004";
const ABSENT_SLOT_05 = "0x1800000000000000000000000000000000000005";
const ABSENT_SLOT_99 = "0x1800000000000000000000000000000000000099";

// keccak256("verifySlhDsaSha2128s(bytes,bytes,bytes)")[0..4] = 0xbf4db8ba
const SELECTOR_VERIFY_SLH_DSA = Uint8Array.from([0xbf, 0x4d, 0xb8, 0xba]);
// keccak256("verify(bytes,bytes,bytes)")[0..4] = 0xde8f50a1 (known invalid selector)
const SELECTOR_WRONG = Uint8Array.from([0xde, 0x8f, 0x50, 0xa1]);

// Fixed deterministic 48-byte seeds (3 * N where N = 16 for SLH-DSA-SHA2-128s) for reproducible Phase 0 vectors.
const DETERMINISTIC_SEED = Uint8Array.from({ length: 48 }, (_, i) => (i * 17 + 0x2a) & 0xff);
const ALT_SEED = Uint8Array.from({ length: 48 }, (_, i) => (i * 31 + 0x99) & 0xff);

const RPC_PACE_MS = Number(process.env.ARC_RPC_PACE_MS || 280);
let rpcId = 1;
let lastRpcAt = 0;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function rpc(method, params = []) {
  for (let attempt = 0; attempt < 4; attempt++) {
    const now = Date.now();
    const wait = Math.max(0, lastRpcAt + RPC_PACE_MS - now);
    if (wait > 0) await sleep(wait);
    lastRpcAt = Date.now();

    const res = await fetch(RPC_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: rpcId++, method, params }),
    });
    if (res.status === 429) {
      await sleep(1000 * (attempt + 1));
      continue;
    }
    if (!res.ok) throw new Error(`RPC HTTP ${res.status} on ${method}`);
    const json = await res.json();
    if (json.error && json.error.code === -32005) {
      await sleep(1000 * (attempt + 1));
      continue;
    }
    return json;
  }
  throw new Error(`RPC rate-limited after retries on ${method}`);
}

function toHex(bytes) {
  return "0x" + Buffer.from(bytes).toString("hex");
}

function sha256Hex(bytes) {
  return "0x" + crypto.createHash("sha256").update(bytes).digest("hex");
}

function concatBytes(...parts) {
  const total = parts.reduce((acc, p) => acc + p.length, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const p of parts) {
    out.set(p, offset);
    offset += p.length;
  }
  return out;
}

function uint256Word(n) {
  const w = new Uint8Array(32);
  let v = BigInt(n);
  for (let i = 31; i >= 0; i--) {
    w[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return w;
}

function padRight32(bytes) {
  const rem = bytes.length % 32;
  if (rem === 0) return bytes;
  return concatBytes(bytes, new Uint8Array(32 - rem));
}

function encodeThreeBytesArgs(selector, a, b, c) {
  const pa = padRight32(a);
  const pb = padRight32(b);
  const pc = padRight32(c);
  const offA = 96;
  const offB = offA + 32 + pa.length;
  const offC = offB + 32 + pb.length;
  return concatBytes(
    selector,
    uint256Word(offA),
    uint256Word(offB),
    uint256Word(offC),
    uint256Word(a.length),
    pa,
    uint256Word(b.length),
    pb,
    uint256Word(c.length),
    pc,
  );
}

function encodeVerifyCall(publicKey, message, signature) {
  return encodeThreeBytesArgs(SELECTOR_VERIFY_SLH_DSA, publicKey, message, signature);
}

function flipBit(bytes, byteIndex, bitMask = 0x01) {
  const copy = new Uint8Array(bytes);
  copy[byteIndex] ^= bitMask;
  return copy;
}

function countCalldataBytes(bytes) {
  let zero = 0;
  let nonZero = 0;
  for (const b of bytes) {
    if (b === 0) zero++;
    else nonZero++;
  }
  return {
    total: bytes.length,
    zero,
    nonZero,
    eip2028StandardGas: zero * 4 + nonZero * 16,
    eip7623FloorGas: 21000 + (zero + nonZero * 4) * 10,
  };
}

function parseBoolReturn(hex) {
  if (!hex || hex === "0x") return { byteLen: 0, boolVal: null };
  const raw = Buffer.from(hex.slice(2), "hex");
  let boolVal = null;
  if (raw.length === 32) {
    const leadingAllZero = raw.subarray(0, 31).every((b) => b === 0);
    if (leadingAllZero && raw[31] === 1) boolVal = true;
    else if (leadingAllZero && raw[31] === 0) boolVal = false;
  }
  return { byteLen: raw.length, boolVal };
}

async function ethCallAt(to, dataBytes, blockHex) {
  const r = await rpc("eth_call", [{ to, data: toHex(dataBytes) }, blockHex]);
  if (r.error) {
    return { ok: false, reverted: true, code: r.error.code, message: r.error.message, data: r.error.data || null };
  }
  const parsed = parseBoolReturn(r.result);
  return { ok: true, reverted: false, rawHex: r.result, ...parsed };
}

async function main() {
  const report = {
    timestampUtc: new Date().toISOString(),
    rpcHost: new URL(RPC_URL).host,
    nodeVersion: process.version,
    opensslVersion: process.versions.openssl,
    precompile: PQ_PRECOMPILE,
    verifiedSignature: "verifySlhDsaSha2128s(bytes,bytes,bytes)",
    verifiedSelector: toHex(SELECTOR_VERIFY_SLH_DSA),
    verificationMode: "read-only eth_call / eth_estimateGas (NOT on-chain transaction attestations)",
    network: {},
    crossImpl: {},
    testVector: {},
    matrix: [],
    gas: {},
    benchmarks: {},
    allPassed: false,
  };

  console.log("=== Phase 0 (Gate G0): Arc Mainnet PQ Precompile Verification (Read-Only) ===");

  // 1. Network verification
  const chainIdRes = await rpc("eth_chainId");
  const chainId = Number(BigInt(chainIdRes.result));
  const blockRes = await rpc("eth_blockNumber");
  const blockHex = blockRes.result;
  const blockNumber = Number(BigInt(blockHex));
  const gasPriceRes = await rpc("eth_gasPrice");
  const gasPriceWei = BigInt(gasPriceRes.result);
  const codePq = (await rpc("eth_getCode", [PQ_PRECOMPILE, blockHex])).result;
  const codeAbsent05 = (await rpc("eth_getCode", [ABSENT_SLOT_05, blockHex])).result;
  const codeAbsent99 = (await rpc("eth_getCode", [ABSENT_SLOT_99, blockHex])).result;

  report.network = {
    chainId,
    blockNumber,
    blockHex,
    gasPriceWei: gasPriceWei.toString(),
    gasPriceGwei: Number(gasPriceWei) / 1e9,
    precompileCode: codePq,
    absentSlot05Code: codeAbsent05,
    absentSlot99Code: codeAbsent99,
  };

  console.log(`Chain ID:     ${chainId} (expected 5042)`);
  console.log(`Pinned Block: #${blockNumber} (${blockHex})`);
  console.log(`Gas Price:    ${report.network.gasPriceGwei} gwei (${gasPriceWei} wei)`);
  console.log(`eth_getCode:  0x1800..0004=${codePq}, 0x1800..0005=${codeAbsent05}, 0x1800..0099=${codeAbsent99}`);

  if (chainId !== 5042) {
    throw new Error(`Refusing to continue: expected Arc Mainnet chainId 5042, got ${chainId}`);
  }

  // 2. Deterministic keypairs + independent OpenSSL 3.5+ keypair
  const { publicKey: pk, secretKey: sk } = slh_dsa_sha2_128s.keygen(DETERMINISTIC_SEED);
  const { publicKey: altPk } = slh_dsa_sha2_128s.keygen(ALT_SEED);

  const msg32 = crypto.createHash("sha256").update("achswap-quantum-arc-phase0-canonical-v1").digest();
  const msg0 = new Uint8Array(0);
  const msg51 = new TextEncoder().encode("AchSwap Research — Arc Mainnet FIPS 205 Phase 0 OK!");
  const msg256 = crypto.createHash("sha256").update("seed-256").digest();
  const msg256Full = concatBytes(...Array.from({ length: 8 }, (_, i) =>
    crypto.createHash("sha256").update(`chunk-${i}`).digest()
  ));
  const msg1024 = concatBytes(...Array.from({ length: 32 }, (_, i) =>
    crypto.createHash("sha256").update(`chunk1k-${i}`).digest()
  ));

  const sigDet32 = slh_dsa_sha2_128s.sign(msg32, sk, { extraEntropy: false });
  const sigHedged32 = slh_dsa_sha2_128s.sign(msg32, sk);
  const sigInternal32 = slh_dsa_sha2_128s.internal.sign(msg32, sk, { extraEntropy: false });
  const sigCtxNonEmpty32 = slh_dsa_sha2_128s.sign(msg32, sk, {
    extraEntropy: false,
    context: new Uint8Array([0x01]),
  });
  const sigMsg0 = slh_dsa_sha2_128s.sign(msg0, sk, { extraEntropy: false });
  const sigMsg51 = slh_dsa_sha2_128s.sign(msg51, sk, { extraEntropy: false });
  const sigMsg256 = slh_dsa_sha2_128s.sign(msg256Full, sk, { extraEntropy: false });
  const sigMsg1024 = slh_dsa_sha2_128s.sign(msg1024, sk, { extraEntropy: false });
  const msg32PreFramed = concatBytes(Uint8Array.from([0x00, 0x00]), msg32);

  // Independent OpenSSL 3.5+ keypair & signature
  const osslKp = crypto.generateKeyPairSync("slh-dsa-sha2-128s");
  const osslSpki = osslKp.publicKey.export({ type: "spki", format: "der" });
  const spkiPrefix = osslSpki.subarray(0, osslSpki.length - 32);
  const osslPkRaw = new Uint8Array(osslSpki.subarray(osslSpki.length - 32));
  const osslSig32 = new Uint8Array(crypto.sign(null, Buffer.from(msg32), osslKp.privateKey));

  const noblePubSpki = crypto.createPublicKey({
    key: Buffer.concat([spkiPrefix, Buffer.from(pk)]),
    format: "der",
    type: "spki",
  });

  const nobleVerifiesOssl = slh_dsa_sha2_128s.verify(osslSig32, msg32, osslPkRaw);
  const osslVerifiesNoblePure = crypto.verify(null, Buffer.from(msg32), noblePubSpki, Buffer.from(sigDet32));
  const osslVerifiesNobleInternal = crypto.verify(null, Buffer.from(msg32), noblePubSpki, Buffer.from(sigInternal32));

  report.crossImpl = {
    noblePkLen: pk.length,
    nobleSkLen: sk.length,
    nobleSigLen: sigDet32.length,
    osslPkLen: osslPkRaw.length,
    osslSigLen: osslSig32.length,
    nobleVerifiesOssl,
    osslVerifiesNoblePure,
    osslVerifiesNobleInternal,
  };

  report.testVector = {
    seed48Hex: toHex(DETERMINISTIC_SEED),
    publicKey32Hex: toHex(pk),
    messageLabel: 'sha256("achswap-quantum-arc-phase0-canonical-v1")',
    message32Hex: toHex(msg32),
    signatureLen: sigDet32.length,
    signatureSha256Hex: sha256Hex(sigDet32),
    signatureFirst16Hex: toHex(sigDet32.subarray(0, 16)),
    signatureLast16Hex: toHex(sigDet32.subarray(sigDet32.length - 16)),
    calldataLen: encodeVerifyCall(pk, msg32, sigDet32).length,
    calldataSha256Hex: sha256Hex(encodeVerifyCall(pk, msg32, sigDet32)),
  };

  console.log(`\n--- Cross-Implementation Checks (@noble/post-quantum@${NOBLE_VERSION} <-> OpenSSL ${process.versions.openssl}) ---`);
  console.log(`@noble verifies OpenSSL 3.5+ sig:       ${nobleVerifiesOssl}`);
  console.log(`OpenSSL 3.5+ verifies @noble Pure sig:  ${osslVerifiesNoblePure}`);
  console.log(`OpenSSL 3.5+ verifies @noble Internal:  ${osslVerifiesNobleInternal} (expected false)`);

  // 3. Full 24-case verification matrix pinned to blockHex
  const cases = [
    // Positive cases (expected bool=true)
    { id: "POS-01", desc: "Deterministic @noble Pure sig (32B msg)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, sigDet32), expect: { kind: "bool", value: true } },
    { id: "POS-02", desc: "Hedged @noble Pure sig (32B msg)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, sigHedged32), expect: { kind: "bool", value: true } },
    { id: "POS-03", desc: "Independent OpenSSL 3.5+ sig (32B msg)", to: PQ_PRECOMPILE, data: encodeVerifyCall(osslPkRaw, msg32, osslSig32), expect: { kind: "bool", value: true } },
    { id: "POS-04", desc: "Empty message (0B msg)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg0, sigMsg0), expect: { kind: "bool", value: true } },
    { id: "POS-05", desc: "Arbitrary UTF-8 message (51B msg)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg51, sigMsg51), expect: { kind: "bool", value: true } },
    { id: "POS-06", desc: "Large message (256B msg)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg256Full, sigMsg256), expect: { kind: "bool", value: true } },
    { id: "POS-07", desc: "1 KiB message (1024B msg)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg1024, sigMsg1024), expect: { kind: "bool", value: true } },

    // Cryptographic negative cases (valid lengths -> expected bool=false, no revert)
    { id: "NEG-01", desc: "1-bit flip in sig byte 0", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, flipBit(sigDet32, 0)), expect: { kind: "bool", value: false } },
    { id: "NEG-02", desc: "1-bit flip in sig middle byte 4000", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, flipBit(sigDet32, 4000)), expect: { kind: "bool", value: false } },
    { id: "NEG-03", desc: "1-bit flip in sig last byte 7855", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, flipBit(sigDet32, 7855)), expect: { kind: "bool", value: false } },
    { id: "NEG-04", desc: "1-bit flip in message byte 0", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, flipBit(msg32, 0), sigDet32), expect: { kind: "bool", value: false } },
    { id: "NEG-05", desc: "Wrong 32B public key (alt keypair)", to: PQ_PRECOMPILE, data: encodeVerifyCall(altPk, msg32, sigDet32), expect: { kind: "bool", value: false } },
    { id: "NEG-06", desc: "Internal FIPS 205 sig (no 0x00||0x00 framing)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, sigInternal32), expect: { kind: "bool", value: false } },
    { id: "NEG-07", desc: "Pre-framed 0x00||0x00||msg with Pure sig", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32PreFramed, sigDet32), expect: { kind: "bool", value: false } },
    { id: "NEG-08", desc: "Non-empty FIPS 205 context (ctx=0x01)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, sigCtxNonEmpty32), expect: { kind: "bool", value: false } },

    // Malformed / boundary / selector / absent-slot cases (expected revert)
    { id: "MAL-01", desc: "Empty calldata (0B)", to: PQ_PRECOMPILE, data: new Uint8Array(0), expect: { kind: "revert", contains: "Input too short" } },
    { id: "MAL-01B", desc: "3-byte calldata (< selector)", to: PQ_PRECOMPILE, data: Uint8Array.from([0xbf, 0x4d, 0xb8]), expect: { kind: "revert", contains: "Input too short" } },
    { id: "MAL-02", desc: "Wrong selector (verify(bytes,bytes,bytes))", to: PQ_PRECOMPILE, data: encodeThreeBytesArgs(SELECTOR_WRONG, pk, msg32, sigDet32), expect: { kind: "revert", contains: "Invalid selector" } },
    { id: "MAL-03", desc: "Valid selector with missing ABI body", to: PQ_PRECOMPILE, data: SELECTOR_VERIFY_SLH_DSA, expect: { kind: "revert", contains: "Execution reverted" } },
    { id: "MAL-04", desc: "Truncated publicKey (31B)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk.subarray(0, 31), msg32, sigDet32), expect: { kind: "revert", contains: "Invalid verifying key length" } },
    { id: "MAL-05", desc: "Oversized publicKey (33B)", to: PQ_PRECOMPILE, data: encodeVerifyCall(concatBytes(pk, Uint8Array.from([0x00])), msg32, sigDet32), expect: { kind: "revert", contains: "Invalid verifying key length" } },
    { id: "MAL-06", desc: "Truncated signature (7855B)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, sigDet32.subarray(0, 7855)), expect: { kind: "revert", contains: "Invalid signature length" } },
    { id: "MAL-07", desc: "Oversized signature (7857B)", to: PQ_PRECOMPILE, data: encodeVerifyCall(pk, msg32, concatBytes(sigDet32, Uint8Array.from([0x00]))), expect: { kind: "revert", contains: "Invalid signature length" } },
    { id: "ABS-01", desc: "Absent precompile slot 0x1800..0005", to: ABSENT_SLOT_05, data: encodeVerifyCall(pk, msg32, sigDet32), expect: { kind: "revert", contains: "OpcodeNotFound" } },
    { id: "ABS-02", desc: "Absent precompile slot 0x1800..0099", to: ABSENT_SLOT_99, data: encodeVerifyCall(pk, msg32, sigDet32), expect: { kind: "revert", contains: "OpcodeNotFound" } },
  ];

  console.log(`\n--- Live 24-Case Matrix at Block #${blockNumber} ---`);
  let passCount = 0;
  for (const c of cases) {
    const res = await ethCallAt(c.to, c.data, blockHex);
    let passed = false;
    if (c.expect.kind === "bool") {
      passed = res.ok && res.byteLen === 32 && res.boolVal === c.expect.value;
    } else if (c.expect.kind === "revert") {
      passed = res.reverted && String(res.message || "").includes(c.expect.contains);
    }
    if (passed) passCount++;
    const observed = res.ok
      ? `OK len=${res.byteLen} bool=${res.boolVal}`
      : `REVERT(${res.code}): ${res.message}`;
    console.log(`  [${passed ? "PASS" : "FAIL"}] ${c.id} ${c.desc.padEnd(46)} -> ${observed}`);
    report.matrix.push({
      id: c.id,
      desc: c.desc,
      inputBytes: c.data.length,
      passed,
      observed,
    });
  }
  console.log(`Matrix Summary: ${passCount}/${cases.length} passed`);

  // 4. Exact Gas & Calldata Cost Measurements (eth_estimateGas)
  console.log("\n--- Live Gas & Calldata Measurements (eth_estimateGas) ---");
  const gasSamples = [
    { name: "valid_0B_msg", data: encodeVerifyCall(pk, msg0, sigMsg0) },
    { name: "valid_32B_msg", data: encodeVerifyCall(pk, msg32, sigDet32) },
    { name: "valid_256B_msg", data: encodeVerifyCall(pk, msg256Full, sigMsg256) },
    { name: "valid_1024B_msg", data: encodeVerifyCall(pk, msg1024, sigMsg1024) },
    { name: "invalid_sig_32B_msg", data: encodeVerifyCall(pk, msg32, flipBit(sigDet32, 0)) },
  ];

  const FLOOR_GWEI_WEI = 20_000_000_000n; // Arc documented 20 gwei min base fee
  for (const s of gasSamples) {
    const cd = countCalldataBytes(s.data);
    const estRes = await rpc("eth_estimateGas", [{ to: PQ_PRECOMPILE, data: toHex(s.data) }]);
    if (estRes.error) {
      console.log(`  ${s.name.padEnd(22)} ERR: ${estRes.error.message}`);
      report.gas[s.name] = { error: estRes.error.message, calldata: cd };
    } else {
      const estGas = Number(BigInt(estRes.result));
      const intrinsicStd = 21000 + cd.eip2028StandardGas;
      const impliedExecGas = estGas - intrinsicStd;
      const eip7623Active = estGas >= cd.eip7623FloorGas && estGas === cd.eip7623FloorGas;
      const usdcLive = Number(BigInt(estGas) * gasPriceWei) / 1e18;
      const usdcFloor20 = Number(BigInt(estGas) * FLOOR_GWEI_WEI) / 1e18;
      report.gas[s.name] = {
        estimatedGas: estGas,
        calldata: cd,
        intrinsicEip2028Gas: intrinsicStd,
        impliedPrecompileExecGasIfAboveFloor: impliedExecGas,
        hitsEip7623FloorExactly: eip7623Active,
        costUsdcAtLiveGasPrice: Number(usdcLive.toFixed(6)),
        costUsdcAt20GweiFloor: Number(usdcFloor20.toFixed(6)),
      };
      console.log(
        `  ${s.name.padEnd(22)} estGas=${estGas.toLocaleString().padStart(9)} | bytes=${cd.total} (0=${cd.zero}, nz=${cd.nonZero}) | stdIntrinsic=${intrinsicStd.toLocaleString()} | eip7623Floor=${cd.eip7623FloorGas.toLocaleString()} | impliedExec=${impliedExecGas.toLocaleString()} | ~$${usdcLive.toFixed(5)} USDC (@${report.network.gasPriceGwei} gwei)`
      );
    }
  }

  // 5. Local JS & OpenSSL Signing / Verification Benchmarks (optional --skip-bench for fast CI re-checks)
  if (!process.argv.includes("--skip-bench")) {
    console.log("\n--- Local Signing & Verification Benchmarks (5 iterations each) ---");
    const bench = (fn, iters = 5) => {
      const times = [];
      for (let i = 0; i < iters; i++) {
        const t0 = performance.now();
        fn();
        times.push(performance.now() - t0);
      }
      times.sort((a, b) => a - b);
      const avg = times.reduce((a, b) => a + b, 0) / times.length;
      return {
        minMs: Number(times[0].toFixed(1)),
        medianMs: Number(times[Math.floor(times.length / 2)].toFixed(1)),
        avgMs: Number(avg.toFixed(1)),
        maxMs: Number(times[times.length - 1].toFixed(1)),
      };
    };

    report.benchmarks = {
      noble_keygen: bench(() => slh_dsa_sha2_128s.keygen()),
      noble_sign_det_32B: bench(() => slh_dsa_sha2_128s.sign(msg32, sk, { extraEntropy: false })),
      noble_sign_hedged_32B: bench(() => slh_dsa_sha2_128s.sign(msg32, sk)),
      noble_verify_32B: bench(() => slh_dsa_sha2_128s.verify(sigDet32, msg32, pk)),
      openssl_keygen: bench(() => crypto.generateKeyPairSync("slh-dsa-sha2-128s")),
      openssl_sign_32B: bench(() => crypto.sign(null, Buffer.from(msg32), osslKp.privateKey)),
      openssl_verify_32B: bench(() => crypto.verify(null, Buffer.from(msg32), osslKp.publicKey, Buffer.from(osslSig32))),
    };
    for (const [k, v] of Object.entries(report.benchmarks)) {
      console.log(`  ${k.padEnd(24)} min=${v.minMs}ms  median=${v.medianMs}ms  avg=${v.avgMs}ms  max=${v.maxMs}ms`);
    }
  } else {
    console.log("\n--- Local Benchmarks skipped (--skip-bench) ---");
  }

  report.allPassed =
    chainId === 5042 &&
    nobleVerifiesOssl === true &&
    osslVerifiesNoblePure === true &&
    osslVerifiesNobleInternal === false &&
    passCount === cases.length &&
    Boolean(report.gas.valid_32B_msg?.estimatedGas);

  console.log(`\nOVERALL PHASE 0 (G0) RESULT: ${report.allPassed ? "VERIFIED (ALL PASSED)" : "FAILED"}`);
  console.log("\nJSON_SUMMARY_START");
  console.log(JSON.stringify(report, null, 2));
  console.log("JSON_SUMMARY_END");

  process.exit(report.allPassed ? 0 : 1);
}

main().catch((err) => {
  console.error("FATAL:", err);
  process.exit(1);
});
