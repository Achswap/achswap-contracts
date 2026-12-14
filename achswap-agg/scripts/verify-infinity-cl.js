// Publish the reviewed four-source package to Arc's Etherscan verifier.
// ETHERSCAN_API_KEY stays in process memory and is never saved or printed.
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const root = path.resolve(__dirname, "..");
const recordPath = path.join(root, "deployments/arcMainnet-infinity-cl-adapter.json");
const key = process.env.ETHERSCAN_API_KEY;
const redact = (text) => key ? String(text).split(key).join("[redacted]") : String(text);
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function api(params) {
  const response = await fetch("https://api.etherscan.io/v2/api?chainid=5042", { method: "POST",
    body: new URLSearchParams({ chainid: "5042", module: "contract", apikey: key, ...params }),
    signal: AbortSignal.timeout(90_000) });
  if (!response.ok) throw new Error(`Explorer HTTP ${response.status}`);
  return response.json();
}
async function main() {
  if (!key) throw new Error("ETHERSCAN_API_KEY is required in process memory");
  const record = JSON.parse(fs.readFileSync(recordPath));
  const pkg = JSON.parse(fs.readFileSync(path.join(root, "reports/infinity-cl-verification-package.json")));
  const input = fs.readFileSync(path.resolve(root, pkg.sourceInputFile));
  if (record.chainId !== 5042 || record.adapterId !== 8 || pkg.address !== record.contract.address
      || pkg.address !== "0xFD12643beFdaec51f98A35fdf95920F63175b42D" || !pkg.restrictedBuildMatches
      || crypto.createHash("sha256").update(input).digest("hex") !== pkg.sourceInputSha256) throw new Error("Package identity mismatch");
  if (process.env.PUBLISH_APPROVED !== "YES") throw new Error("Explicit public publication approval required");
  let guid = record.contract.explorerVerification?.guid;
  record.sourceVerification = { status: guid ? "submitted" : "approved-prepared", requestSent: Boolean(guid),
    explorer: "https://arc.etherscan.io", sourceInputSha256: pkg.sourceInputSha256,
    publicationApproved: true, sources: pkg.sources, at: new Date().toISOString() };
  fs.writeFileSync(recordPath, JSON.stringify(record, null, 2) + "\n");
  if (!guid) {
    const submitted = await api({ action: "verifysourcecode", contractaddress: pkg.address,
      sourceCode: input.toString(), codeformat: "solidity-standard-json-input",
      contractname: pkg.fullyQualifiedName, compilerversion: pkg.compiler,
      constructorArguements: pkg.constructorArguments, licenseType: pkg.licenseType });
    record.sourceVerification.requestSent = true;
    record.sourceVerification.status = submitted.status === "1" ? "submitted" : "submission-rejected";
    record.sourceVerification.result = redact(submitted.result);
    if (submitted.status === "1") {
      guid = submitted.result;
      record.contract.explorerVerification = { guid, verified: false, result: "Submitted", at: new Date().toISOString() };
    }
    fs.writeFileSync(recordPath, JSON.stringify(record, null, 2) + "\n");
    if (!guid) throw new Error(`Submission rejected: ${redact(submitted.result)}`);
  }
  for (let i = 0; i < 60; i++) {
    await pause(5000);
    const checked = await api({ action: "checkverifystatus", guid });
    const message = redact(checked.result);
    if (/pending|queue/i.test(message)) continue;
    const verified = checked.status === "1" && /pass|verified|success/i.test(message);
    record.sourceVerification.status = verified ? "verified" : "verification-failed";
    record.sourceVerification.result = message;
    record.contract.explorerVerification = { guid, verified, result: message, at: new Date().toISOString() };
    fs.writeFileSync(recordPath, JSON.stringify(record, null, 2) + "\n");
    console.log(JSON.stringify({ address: pkg.address, verified, result: message }));
    if (!verified) process.exitCode = 1;
    return;
  }
  console.log(JSON.stringify({ address: pkg.address, verified: false, result: "Still pending; saved GUID for reconciliation" }));
  process.exitCode = 1;
}
main().catch((error) => { console.error(redact(error.message)); process.exitCode = 1; });
