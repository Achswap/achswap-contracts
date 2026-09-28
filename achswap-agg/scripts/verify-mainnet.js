// Verifies every Arc-mainnet CA on the official explorer (explorer.arc.io,
// Blockscout) via the contract verification API using Solidity Standard JSON
// Input taken verbatim from the local Hardhat build-info files, so compiler
// version, optimizer, EVM target, via-IR and metadata settings exactly match
// the deployed bytecode. No browser automation.
//
//   MODE=status  (default, read-only)  list verified / partially / unverified
//   MODE=submit  submit Standard-JSON verification for anything not fully
//               verified, then poll until each reports fully verified.
//               Requires SUBMIT_CONFIRM=VERIFY_MAINNET.
//
// Public Blockscout verification requires no API key or network argument.
// CF_ACCESS_TOKEN is optional for private explorer installations only.
const fs = require("fs");
const path = require("path");
const { AbiCoder } = require("ethers");

const API = (process.env.EXPLORER_API || "https://explorer.arc.io").replace(/\/+$/, "");
const TOKEN = process.env.CF_ACCESS_TOKEN || "";
const MODE = String(process.env.MODE || "status").trim().toLowerCase();
const ONLY = String(process.env.ONLY_CONTRACT || "").trim().toLowerCase();
const CONFIRMATION = "VERIFY_MAINNET";

if (!["status", "submit"].includes(MODE)) throw new Error("MODE must be status or submit");
if (MODE === "submit" && process.env.SUBMIT_CONFIRM !== CONFIRMATION) {
  throw new Error(`Set SUBMIT_CONFIRM=${CONFIRMATION} after reviewing the submission list`);
}

const AGG = path.join(__dirname, "..");
const DEX = path.join(__dirname, "..", "..", "achswap-dex");
const dexV2 = JSON.parse(fs.readFileSync(path.join(DEX, "deployments/arcMainnet-achswap-v2.json"), "utf8"));
const dexV3 = JSON.parse(fs.readFileSync(path.join(DEX, "deployments/arcMainnet-achswap-v3.json"), "utf8"));
const agg = JSON.parse(fs.readFileSync(path.join(AGG, "deployments/arcMainnet-aggregator-v3.json"), "utf8"));

const NATIVE = "0x3600000000000000000000000000000000000000";
const SCALE = 1000000000000n;
const A = "address";
const U = "uint256";

// label, artifacts dir, build-info file, fully qualified name, address,
// license_type (Blockscout enum), ctor types, ctor values.
const CONTRACTS = [
  ["V2Factory", "dex", "fd4f50691f8e70847700991b28d88435.json",
    "contracts/v2-core/AchSwapV2Factory.sol:AchSwapV2Factory", dexV2.contracts.factory,
    "none", [A], [dexV2.dependencies.feeToSetter]],
  ["V2Router02", "dex", "650370944faab06d792f939fa13a8dfa.json",
    "contracts/v2-periphery/AchSwapV2Router02.sol:AchSwapV2Router02", dexV2.contracts.router02,
    "none", [A, A], [dexV2.contracts.factory, dexV2.dependencies.weth]],
  ["V3Factory", "dex", "8850be087cfaebb3194317c1aa66a124.json",
    "contracts/v3-core/AchSwapV3Factory.sol:AchSwapV3Factory", dexV3.contracts.factory,
    "bsl_1_1", [], []],
  ["V3Router", "dex", "9d99a36a9be6c9c446b2f739ba64d3e0.json",
    "contracts/v3-periphery/AchSwapV3Router.sol:AchSwapV3Router", dexV3.contracts.router,
    "gnu_gpl_v2", [A, A], [dexV3.contracts.factory, dexV3.dependencies.weth]],
  ["V3QuoterV2", "dex", "9d99a36a9be6c9c446b2f739ba64d3e0.json",
    "contracts/v3-periphery/lens/AchSwapV3QuoterV2.sol:AchSwapV3QuoterV2", dexV3.contracts.quoterV2,
    "gnu_gpl_v2", [A, A], [dexV3.contracts.factory, dexV3.dependencies.weth]],
  ["V3PositionManager", "dex", "0c352233a4e55f8605a1d5a3f1bfbefd.json",
    "contracts/v3-periphery/NonfungiblePositionManager.sol:NonfungiblePositionManager",
    dexV3.contracts.positionManager, "gnu_gpl_v2", [A, A, A],
    [dexV3.contracts.factory, dexV3.dependencies.weth, "0x0000000000000000000000000000000000000000"]],
  ["V3TickLens", "dex", "9d99a36a9be6c9c446b2f739ba64d3e0.json",
    "contracts/v3-periphery/lens/TickLens.sol:TickLens", dexV3.contracts.tickLens,
    "gnu_gpl_v2", [], []],
  ["V3Migrator", "dex", "9d99a36a9be6c9c446b2f739ba64d3e0.json",
    "contracts/v3-periphery/V3Migrator.sol:V3Migrator", dexV3.contracts.migrator,
    "gnu_gpl_v2", [A, A, A],
    [dexV3.contracts.factory, dexV3.dependencies.weth, dexV3.contracts.positionManager]],
  ["FeeController", "agg", "d2ad979da27e9fb1f0040f5d41fbcf8c.json",
    "src/AchFeeController.sol:AchFeeController", agg.contracts.feeController,
    "gnu_gpl_v3", [A], [agg.fee.feeRecipient]],
  ["Vault", "agg", "fd7ffe8440959adde7f439c33b0eff30.json",
    "src/AchVault.sol:AchVault", agg.contracts.vault, "gnu_gpl_v3", [], []],
  ["QuoteEngine", "agg", "fd7ffe8440959adde7f439c33b0eff30.json",
    "src/AchQuoteEngine.sol:AchQuoteEngine", agg.contracts.quoteEngine,
    "gnu_gpl_v3", [A], [agg.contracts.feeController]],
  ["ExecRouter", "agg", "fd7ffe8440959adde7f439c33b0eff30.json",
    "src/AchExecutionRouter.sol:AchExecutionRouter", agg.contracts.executionRouter,
    "gnu_gpl_v3", [A, A, A],
    [agg.contracts.quoteEngine, agg.contracts.vault, agg.contracts.feeController]],
  ["UniV2Adapter", "agg", "2b151eec3391f098654ecb49657b7176.json",
    "src/AchV2NativeTokenAdapter.sol:AchV2NativeTokenAdapter", agg.contracts.v2Adapter,
    "gnu_gpl_v3", [A, A, A, U],
    [agg.dependencies.v2Router, agg.dependencies.v2Factory, NATIVE, SCALE]],
  ["UniV3Adapter", "agg", agg.v3QuoteGasUpgrade ? "6f68aaa99ac75a8c7a24b73e78e00ebd.json" : "2b151eec3391f098654ecb49657b7176.json",
    "src/AchV3Router02Adapter.sol:AchV3Router02NativeTokenAdapter", agg.contracts.v3Adapter,
    "gnu_gpl_v3", [A, A, A, A, U],
    [agg.dependencies.v3Router, agg.dependencies.v3Factory, agg.dependencies.v3Quoter, NATIVE, SCALE]],
  ["UniV4Adapter", "agg", "2b151eec3391f098654ecb49657b7176.json",
    "src/AchV4Adapter.sol:AchV4Adapter", agg.contracts.v4Adapter,
    "gnu_gpl_v3", [A], [agg.dependencies.poolManager]],
  ["NativeUsdcAdapter", "agg", "aecb9c356f74ae2ee0c2cdff782fa6bd.json",
    "src/periphery/AchArcNativeUsdcAdapter.sol:AchArcNativeUsdcAdapter",
    "0x097d6546db9fba2F908A88eE30FC870eb55fde90", "gnu_gpl_v3", [A, A, A, A, A],
    ["0x3600000000000000000000000000000000000000", "0x52FE40c00530db2e43d01652f903870571A14AFD",
     "0xEA0129203FBB99ebEea3f78B2d05b924f17FB556", "0x96366824D9240209cD236F5396054255ad1f5AA2",
     "0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA"]],
];
const exactRecord = path.join(AGG, 'deployments/arcMainnet-exact-output-quoter.json');
if (fs.existsSync(exactRecord)) {
  const exact = JSON.parse(fs.readFileSync(exactRecord, 'utf8'));
  const dbgPath = path.join(AGG, 'artifacts/src/AchExactOutputQuoter.sol/AchExactOutputQuoter.dbg.json');
  const dbg = JSON.parse(fs.readFileSync(dbgPath, 'utf8'));
  CONTRACTS.push(['ExactOutputQuoter', 'agg', path.basename(dbg.buildInfo),
    'src/AchExactOutputQuoter.sol:AchExactOutputQuoter', exact.contracts.exactOutputQuoter,
    'gnu_gpl_v3', [A], [exact.dependencies.quoteEngine]]);
}
for (const s of (agg.extraSources || [])) {
  const v2 = s.kind === "v2";
  // Some concrete adapter contracts share a source unit with their wrapped variant.
  const srcFile = {
    AchV3Router02NativeTokenAdapter: "src/AchV3Router02Adapter.sol",
    AchV3LegacyQuoterNativeTokenAdapter: "src/AchV3LegacyQuoterAdapter.sol",
  }[s.adapterContract] || `src/${s.adapterContract}.sol`;
  const buildFile = s.quoteGasUpgrade ? "6f68aaa99ac75a8c7a24b73e78e00ebd.json"
    : s.adapterContract === "AchV3LegacyQuoterNativeTokenAdapter"
      ? "84671548f0713a081475c60ff0884528.json"
      : "2b151eec3391f098654ecb49657b7176.json";
  CONTRACTS.push([s.sourceId, "agg", buildFile,
    `${srcFile}:${s.adapterContract}`, s.adapter, "gnu_gpl_v3",
    v2 ? [A, A, A, U] : [A, A, A, A, U],
    v2 ? [s.router, s.factory, s.nativeAsset, BigInt(s.nativeScale)]
       : [s.router, s.factory, s.quoter, s.nativeAsset, BigInt(s.nativeScale)]]);
}

const routeDeployment = JSON.parse(fs.readFileSync(path.join(AGG,
  "deployments/arcMainnet-route-executor-v1.json"), "utf8"));
for (const [key, deployed] of Object.entries(routeDeployment.contracts)) {
  const source = deployed.contractName === "AchRouteExecutor"
    ? "src/AchRouteExecutor.sol" : `src/execution/${deployed.contractName}.sol`;
  const artifactPath = path.join(AGG, "artifacts", source, `${deployed.contractName}.json`);
  const artifact = JSON.parse(fs.readFileSync(artifactPath, "utf8"));
  const debug = JSON.parse(fs.readFileSync(artifactPath.replace(/\.json$/, ".dbg.json"), "utf8"));
  const ctor = artifact.abi.find((item) => item.type === "constructor");
  CONTRACTS.push([`Route_${key}`, "agg", path.basename(debug.buildInfo),
    `${source}:${deployed.contractName}`, deployed.address, "gnu_gpl_v3",
    (ctor?.inputs || []).map((item) => item.type), deployed.args]);
}

function api(pathname, init = {}) {
  return fetch(`${API}${pathname}`, {
    ...init,
    signal: AbortSignal.timeout(30000),
    headers: { ...(TOKEN ? { "cf-access-token": TOKEN } : {}), ...(init.headers || {}) },
  });
}

async function addressStatus(address) {
  // /smart-contracts/ reports the true full/partial flags; /addresses/ does not.
  const res = await api(`/api/v2/smart-contracts/${address}`);
  if (res.status === 404) return { isContract: true, verified: false, partial: false };
  if (!res.ok) throw new Error(`status ${res.status} for ${address}`);
  const j = await res.json();
  return { isContract: true, verified: !!j.is_verified, partial: !!j.is_partially_verified,
    name: j.name || "", compiler: j.compiler_version || "" };
}

// Transitive import closure of entryFile within a Standard JSON input.
// Relative imports resolve against the importer path; `@...` imports are
// literal source-unit names (no remappings in these builds). Throws on any
// unresolvable import so a submission never silently omits a file.
function closureSources(input, entryFile) {
  const seen = new Set();
  const stack = [entryFile];
  while (stack.length) {
    const cur = stack.pop();
    if (seen.has(cur)) continue;
    const content = input.sources[cur]?.content;
    if (content === undefined) throw new Error(`unresolvable import: ${cur}`);
    seen.add(cur);
    for (const m of content.matchAll(/^\s*import\s+(?:[^'"]*?from\s+)?["']([^"']+)["']\s*;/gm)) {
      const imp = m[1];
      if (imp.startsWith("@") || imp.startsWith("hardhat/")) { stack.push(imp); continue; }
      const parts = cur.includes("/") ? cur.slice(0, cur.lastIndexOf("/")).split("/") : [];
      for (const seg of imp.split("/")) {
        if (seg === "." || seg === "") continue;
        else if (seg === "..") parts.pop();
        else parts.push(seg);
      }
      stack.push(parts.join("/"));
    }
  }
  return [...seen].sort();
}

async function submitStandardJson(entry) {
  const [label, proj, buildFile, fqn, address, license, types, values] = entry;
  const bi = JSON.parse(fs.readFileSync(
    path.join(proj === "dex" ? DEX : AGG, "artifacts/build-info", buildFile), "utf8"));
  // Submit only the target's transitive import closure: several deployment-time
  // compiles covered exactly the dirty-file closure (proven by UniV4Adapter
  // verifying FULL from 3 files), while the full project inputs make the
  // worker error out without a verdict.
  const entryFile = fqn.split(":")[0];
  const keep = closureSources(bi.input, entryFile);
  const input = { ...bi.input,
    sources: Object.fromEntries(keep.map((k) => [k, bi.input.sources[k]])) };
  console.log(`  ${label}: submitting ${keep.length}/${Object.keys(bi.input.sources).length} sources`);
  const form = new FormData();
  const solcLong = bi.solcLongVersion.startsWith("v") ? bi.solcLongVersion : `v${bi.solcLongVersion}`;
  form.append("compiler_version", solcLong);
  form.append("license_type", license);
  form.append("contract_name", fqn);
  // NOTE: despite the route name, this Blockscout version takes the Standard
  // JSON as an uploaded file in the `files` map (see VerificationController
  // verification_via_standard_input / validate_params_standard_json_input).
  // prepare_files_array only accepts a MAP, so the part must be indexed
  // (`files[0]`); a bare `files` part arrives as a struct/list and is ignored
  // with "JSON files not found".
  form.append("files[0]", new Blob([JSON.stringify(input)], { type: "application/json" }), "input.json");
  if (types.length > 0) {
    form.append("constructor_args", AbiCoder.defaultAbiCoder().encode(types, values).slice(2));
  }
  form.append("autodetect_constructor_args", "false");
  const res = await api(`/api/v2/smart-contracts/${address}/verification/via/standard-input`, {
    method: "POST", body: form,
  });
  const text = await res.text();
  let body;
  try { body = JSON.parse(text); } catch { body = { raw: text.slice(0, 300) }; }
  return { http: res.status, body };
}

async function waitVerified(address, label, tries = Number(process.env.POLL_TRIES || "20")) {
  for (let i = 0; i < tries; i++) {
    const st = await addressStatus(address);
    if (st.verified && !st.partial) return "verified";
    if (st.verified && st.partial) return "partial";
    await new Promise((r) => setTimeout(r, 10000));
  }
  return "timeout";
}

async function main() {
  const targets = ONLY ? CONTRACTS.filter((c) => c[0].toLowerCase() === ONLY) : CONTRACTS;
  if (ONLY && targets.length === 0) throw new Error(`Unknown contract: ${ONLY}`);
  const rows = [];
  for (const entry of targets) {
    const [label, , , , address] = entry;
    try {
      const st = await addressStatus(address);
      rows.push({ label, address, ...st, action: st.verified && !st.partial ? "skip" : "submit" });
    } catch (e) {
      rows.push({ label, address, error: e.message, action: "submit" });
    }
  }
  console.table(rows.map((r) => ({
    contract: r.label, verified: r.verified, partial: r.partial, action: r.action, error: r.error || "",
  })));

  const pending = rows.filter((r) => r.action === "submit");
  if (MODE === "status") {
    console.log(`${pending.length} of ${rows.length} need submission. Re-run with MODE=submit.`);
    return;
  }
  let failed = 0;
  for (const row of pending) {
    const entry = CONTRACTS.find((c) => c[0] === row.label);
    console.log(`Submitting ${row.label} ${row.address} ...`);
    try {
      const { http, body } = await submitStandardJson(entry);
      console.log(`  POST ${http}: ${JSON.stringify(body).slice(0, 300)}`);
      const already = JSON.stringify(body).toLowerCase().includes("already verified");
      if (http < 200 || http >= 300) {
        if (!already) { console.log(`  ${row.label}: submission rejected, skipping poll`); failed++; continue; }
      }
      const done = await waitVerified(row.address, row.label);
      console.log(`  ${row.label}: ${already ? "already verified, " : ""}${done}`);
      if (done !== "verified") failed++;
    } catch (e) {
      console.log(`  ${row.label} ERROR: ${e.message}`);
      failed++;
    }
  }
  if (failed > 0) { console.log(`${failed} contract(s) NOT fully verified.`); process.exitCode = 1; }
  else console.log("All mainnet CAs report fully verified.");
}

module.exports = { CONTRACTS, AGG, DEX, closureSources };
if (require.main === module) main().catch((e) => { console.error(e); process.exitCode = 1; });
