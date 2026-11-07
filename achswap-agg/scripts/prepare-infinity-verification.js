// Prepare only the exact deployed adapter and its imported dependencies.
// No credentials, network calls or transaction signing.
const fs = require("fs");
const path = require("path");
const { spawnSync } = require("child_process");
const { AbiCoder, keccak256 } = require("ethers");

const root = path.resolve(__dirname, "..");
const record = JSON.parse(fs.readFileSync(path.join(root, "deployments/arcMainnet-infinity-cl-adapter.json")));
const [source, name] = record.contract.fullyQualifiedName.split(":");
const dir = path.join(root, "artifacts", source);
const artifact = JSON.parse(fs.readFileSync(path.join(dir, `${name}.json`)));
const debug = JSON.parse(fs.readFileSync(path.join(dir, `${name}.dbg.json`)));
const build = JSON.parse(fs.readFileSync(path.resolve(dir, debug.buildInfo)));
const deployedBuild = build.output.contracts[source][name];
const metadata = JSON.parse(deployedBuild.metadata);
const sources = Object.fromEntries(Object.keys(metadata.sources).sort().map((key) => {
  if (!build.input.sources[key]?.content) throw new Error(`Missing exact source: ${key}`);
  return [key, build.input.sources[key]];
}));
const expected = ["src/interfaces/IInfinityCL.sol", "src/interfaces/IShared.sol", source, "src/v2/RouteAdapterV2Base.sol"].sort();
if (JSON.stringify(Object.keys(sources)) !== JSON.stringify(expected)) throw new Error("Unexpected source publication scope");
const input = { ...build.input, sources };
const compiler = process.env.SOLC_0_8_24 || path.join(process.env.LOCALAPPDATA,
  "hardhat-nodejs/Cache/compilers-v2/windows-amd64/solc-windows-amd64-v0.8.24+commit.e11b9ed9.exe");
const result = spawnSync(compiler, ["--standard-json"], { input: JSON.stringify(input), encoding: "utf8", maxBuffer: 16 * 1024 * 1024 });
if (result.error || result.status !== 0) throw new Error("Exact local compiler failed");
const compiled = JSON.parse(result.stdout);
if (compiled.errors?.some((error) => error.severity === "error")) throw new Error("Restricted source compilation failed");
const actual = compiled.contracts[source][name];
for (const kind of ["bytecode", "deployedBytecode"]) {
  if (actual.evm[kind].object !== deployedBuild.evm[kind].object) throw new Error(`${kind} differs from deployed build`);
}
const ctor = artifact.abi.find((item) => item.type === "constructor");
const constructorArguments = AbiCoder.defaultAbiCoder().encode(ctor.inputs, record.contract.args).slice(2);
const destination = path.join(root, "reports/infinity-cl-verification-input.json");
fs.writeFileSync(destination, JSON.stringify(input, null, 2) + "\n");
const receipt = { address: record.contract.address, chainId: record.chainId,
  compiler: `v${build.solcLongVersion}`, fullyQualifiedName: record.contract.fullyQualifiedName,
  sources: Object.keys(sources), sourceInputFile: path.relative(root, destination).replaceAll("\\", "/"),
  sourceInputSha256: require("crypto").createHash("sha256").update(fs.readFileSync(destination)).digest("hex"),
  constructorArguments, license: "GPL-3.0", licenseType: "5",
  creationBytecodeHash: keccak256(artifact.bytecode), restrictedBuildMatches: true,
  checkedAt: new Date().toISOString(), requestSent: false };
fs.writeFileSync(path.join(root, "reports/infinity-cl-verification-package.json"), JSON.stringify(receipt, null, 2) + "\n");
console.log(JSON.stringify(receipt, null, 2));
