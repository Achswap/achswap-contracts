// Compares the compiled runtime bytecode of every in-scope contract with the code deployed on Arc Mainnet.
// Immutable slots are zeroed on both sides (they hold constructor values). Run after `npx hardhat compile`:
//   node scripts/check-deployed-bytecode.js [rpcUrl]
const fs = require("fs");
const path = require("path");

const RPC = process.argv[2] || "https://rpc.mainnet.arc.io";
const root = path.join(__dirname, "..");
const executorV2 = require("../deployments/arcMainnet-route-executor-v2.json");
const gasless = require("../deployments/arcMainnet-sponsored-executor-v3.json");
const native = require("../deployments/arcMainnet-arc-native-adapter.json");

const targets = [
  ...Object.values(executorV2.contracts).map((c) => [c.contractName, c.address]),
  ["AchSponsoredExecutorV3", gasless.executor],
  ["AchArcNativeUsdcAdapter", native.contracts.arcNativeUsdcAdapter],
];

function compiled(name) {
  const dir = path.join(root, "artifacts/build-info");
  for (const file of fs.readdirSync(dir)) {
    const build = JSON.parse(fs.readFileSync(path.join(dir, file)));
    for (const [source, contracts] of Object.entries(build.output.contracts)) {
      if (contracts[name] && !source.startsWith("src/mocks/")) return { source, contract: contracts[name] };
    }
  }
  throw new Error(`${name} not compiled`);
}

function zeroImmutables(hex, refs) {
  const code = Buffer.from(hex.replace(/^0x/, ""), "hex");
  for (const list of Object.values(refs || {})) for (const { start, length } of list) code.fill(0, start, start + length);
  return code;
}

function withoutMetadata(code) {
  const length = code.readUInt16BE(code.length - 2);
  return code.subarray(0, code.length - 2 - length);
}

async function getCode(address) {
  const res = await fetch(RPC, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getCode", params: [address, "latest"] }),
  });
  const json = await res.json();
  if (!json.result || json.result === "0x") throw new Error(`no code at ${address}`);
  return json.result;
}

(async () => {
  let failed = false;
  for (const [name, address] of targets) {
    const { source, contract } = compiled(name);
    const refs = contract.evm.deployedBytecode.immutableReferences;
    const local = zeroImmutables(contract.evm.deployedBytecode.object, refs);
    const chain = zeroImmutables(await getCode(address), refs);
    const result = local.equals(chain)
      ? "exact match"
      : withoutMetadata(local).equals(withoutMetadata(chain))
        ? "match (executable code identical; metadata hash differs)"
        : "MISMATCH";
    if (result === "MISMATCH") failed = true;
    console.log(`${name.padEnd(28)} ${address}  ${source.padEnd(44)} ${result}`);
  }
  process.exit(failed ? 1 : 0);
})();
