// Source verification of the aggregator release on arc.etherscan.io (Etherscan API v2), from the
// exact build-info each contract was deployed with. Results go into the deployment record.
// The API key comes from ETHERSCAN_API_KEY only and is never printed or stored.
//
//   ETHERSCAN_API_KEY=<key> node scripts/verify-aggregator.js
// Another deployment record (one contract under `contract`, e.g. the Virtuals adapter):
//   RECORD=deployments/arcMainnet-virtuals-adapter.json ETHERSCAN_API_KEY=<key> node scripts/verify-aggregator.js
const fs = require("fs");
const path = require("path");
const { AbiCoder } = require("ethers");

const ROOT = path.join(__dirname, "..");
const RECORD = path.resolve(ROOT, process.env.RECORD || path.join("deployments", "arcMainnet-aggregator.json"));
const key = process.env.ETHERSCAN_API_KEY;
const pause = (ms) => new Promise((r) => setTimeout(r, ms));
const redact = (value) => String(value).split(key).join("[redacted]");

async function api(params, post = false) {
  const body = new URLSearchParams({ chainid: "5042", module: "contract", apikey: key, ...params });
  const url = "https://api.etherscan.io/v2/api" + (post ? `?chainid=5042&apikey=${encodeURIComponent(key)}` : `?${body}`);
  const res = await fetch(url, { method: post ? "POST" : "GET", ...(post ? { body } : {}), signal: AbortSignal.timeout(90_000) });
  if (!res.ok) throw new Error(`Etherscan HTTP ${res.status}`);
  return res.json();
}

function buildFor(fqn) {
  const [source, name] = fqn.split(":");
  const artifactDir = path.join(ROOT, "artifacts", source);
  const artifact = JSON.parse(fs.readFileSync(path.join(artifactDir, `${name}.json`), "utf8"));
  const dbg = JSON.parse(fs.readFileSync(path.join(artifactDir, `${name}.dbg.json`), "utf8"));
  const buildInfo = JSON.parse(fs.readFileSync(path.resolve(artifactDir, dbg.buildInfo), "utf8"));
  return { artifact, buildInfo };
}

async function verify(entry) {
  const already = (await api({ action: "getsourcecode", address: entry.address })).result?.[0] ?? {};
  // A "similar match" (identical bytecode verified elsewhere) shows no constructor arguments;
  // submit anyway so the contract gets its own full verification.
  if (already.SourceCode && already.ConstructorArguments) return { result: "Already Verified", guid: null };
  const { artifact, buildInfo } = buildFor(entry.fullyQualifiedName);
  const ctor = artifact.abi.find((item) => item.type === "constructor");
  const encoded = ctor ? AbiCoder.defaultAbiCoder().encode(ctor.inputs, entry.args).slice(2) : "";
  const submitted = await api({
    action: "verifysourcecode", contractaddress: entry.address, sourceCode: JSON.stringify(buildInfo.input),
    codeformat: "solidity-standard-json-input", contractname: entry.fullyQualifiedName,
    compilerversion: `v${buildInfo.solcLongVersion}`, constructorArguements: encoded, licenseType: "5",
  }, true);
  if (submitted.status !== "1") throw new Error(`submit failed: ${redact(JSON.stringify(submitted))}`);
  let result = "Pending in queue";
  for (let i = 0; i < 60 && /pending|queue/i.test(result); i++) {
    await pause(5000);
    result = String((await api({ action: "checkverifystatus", guid: submitted.result })).result);
  }
  return { result, guid: submitted.result };
}

async function main() {
  if (!key) throw new Error("ETHERSCAN_API_KEY not set");
  const record = JSON.parse(fs.readFileSync(RECORD, "utf8"));
  let failures = 0;
  const entries = record.contracts ? Object.entries(record.contracts) : [[`adapter ${record.adapterId ?? ""}`.trim(), record.contract]];
  for (const [slot, entry] of entries) {
    try {
      const { result, guid } = await verify(entry);
      const live = await api({ action: "getsourcecode", address: entry.address });
      const verified = Boolean(live.result?.[0]?.SourceCode);
      entry.explorerVerification = { result: redact(result), guid, verified, at: new Date().toISOString() };
      if (!verified) failures++;
      console.log(`${slot.padEnd(9)} ${entry.contractName.padEnd(30)} ${entry.address} ${verified ? "verified" : "NOT verified"} (${redact(result)})`);
    } catch (error) {
      failures++;
      console.log(`${slot.padEnd(9)} ${entry.contractName.padEnd(30)} ${entry.address} error: ${redact(error.message)}`);
    }
    fs.writeFileSync(RECORD, JSON.stringify(record, null, 2) + "\n");
  }
  if (failures) process.exitCode = 1;
}

main().catch((e) => { console.error(redact(e.message)); process.exitCode = 1; });
