/**
 * Compares live runtime bytecode against the locally compiled artifact.
 *
 *   ARC_RPC_URL=https://rpc.mainnet.arc.io node/hardhat run scripts/security-review/verify-bytecode.js --network arcMainnet
 *   TARGETS='AchSwapV2Factory=0x..,AchSwapV2Router02=0x..,AchSwapV2Pair=0x..' npx hardhat run ...
 *
 * Reports two levels:
 *   exact          - byte-for-byte equal once immutable slots are masked
 *   modulo-metadata - equal once the trailing CBOR metadata hash is also stripped
 * Immutable slots are taken from the compiler's own immutableReferences, not guessed.
 */
const hre = require("hardhat");
const { ethers } = hre;

async function compare(name, address, provider) {
  const artifact = await hre.artifacts.readArtifact(name);
  const fqn = `${artifact.sourceName}:${artifact.contractName}`;
  const bi = await hre.artifacts.getBuildInfo(fqn);
  const refs = bi.output.contracts[artifact.sourceName][artifact.contractName].evm.deployedBytecode.immutableReferences || {};
  const live = (await provider.getCode(address)).toLowerCase();
  const ours = artifact.deployedBytecode.toLowerCase();
  if (live.length !== ours.length) return { name, address, lengthMatch: false, liveBytes: (live.length - 2) / 2, srcBytes: (ours.length - 2) / 2 };

  const mask = new Set();
  const immutables = [];
  for (const list of Object.values(refs)) for (const { start, length } of list) {
    for (let i = 0; i < length; i++) mask.add(start + i);
    immutables.push(live.slice(2 + start * 2, 2 + (start + length) * 2));
  }
  const totalBytes = (ours.length - 2) / 2;
  // Metadata hash slots: the 32 bytes after a CBOR bzzr1 (solc 0.5) or ipfs (solc 0.6) marker.
  // A factory also embeds its pair's creation code, so there can be more than one.
  const metaSlots = new Set();
  const re = /a265627a7a72315820|a26469706673582212 20/.source.replace(" ", "");
  for (const m of ours.matchAll(new RegExp(re, "g"))) {
    const start = (m.index - 2) / 2 + m[0].length / 2;
    for (let i = 0; i < 32; i++) metaSlots.add(start + i);
  }
  let diffOutside = 0, diffMeta = 0;
  for (let b = 0; b < totalBytes; b++) {
    if (mask.has(b)) continue;
    if (live.slice(2 + b * 2, 4 + b * 2) !== ours.slice(2 + b * 2, 4 + b * 2)) (metaSlots.has(b) ? diffMeta++ : diffOutside++);
  }
  return {
    name, address, lengthMatch: true, bytes: totalBytes,
    immutableBytesMasked: mask.size, immutableValues: [...new Set(immutables)],
    codeDiffBytes: diffOutside, metadataDiffBytes: diffMeta,
    exact: diffOutside === 0 && diffMeta === 0,
    moduloMetadata: diffOutside === 0,
    liveRuntimeHash: ethers.keccak256(live),
  };
}

async function main() {
  const provider = ethers.provider;
  const targets = (process.env.TARGETS || "").split(",").filter(Boolean).map((t) => t.split("="));
  if (!targets.length) throw new Error("set TARGETS=Name=0xaddr,...");
  const results = [];
  for (const [name, address] of targets) results.push(await compare(name, address, provider));
  console.log(JSON.stringify(results, null, 2));
}
main().catch((e) => { console.error(e); process.exitCode = 1; });
