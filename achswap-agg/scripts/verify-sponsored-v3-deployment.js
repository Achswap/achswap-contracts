/**
 * Proves the deployed AchSponsoredExecutorV3 is the audited source, and records it.
 *
 *   ARC_RPC_URL=https://rpc.mainnet.arc.io \
 *     npx hardhat run scripts/verify-sponsored-v3-deployment.js --network arcMainnet
 *
 * Checks, against the compiled artifact in this checkout:
 *   1. creation: the deploy transaction's input is byte-for-byte the artifact's
 *      creation bytecode followed by the ABI-encoded constructor argument;
 *   2. runtime: the live code equals the artifact's deployedBytecode once the
 *      compiler-reported immutable slots are filled with the deployed Permit2.
 * Writes the result into deployments/<network>-sponsored-executor-v3.json.
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");
const { ethers } = hre;

async function main() {
  const recordPath = path.join(__dirname, "..", "deployments", `${hre.network.name}-sponsored-executor-v3.json`);
  const record = JSON.parse(fs.readFileSync(recordPath, "utf8"));
  const artifact = await hre.artifacts.readArtifact("AchSponsoredExecutorV3");
  const buildInfo = await hre.artifacts.getBuildInfo(`${artifact.sourceName}:${artifact.contractName}`);
  const compiled = buildInfo.output.contracts[artifact.sourceName][artifact.contractName];

  const tx = await ethers.provider.getTransaction(record.deployTx);
  const receipt = await ethers.provider.getTransactionReceipt(record.deployTx);
  if (ethers.getAddress(receipt.contractAddress) !== ethers.getAddress(record.executor)) {
    throw new Error("deploy receipt does not create the recorded executor");
  }
  const constructorArgs = ethers.AbiCoder.defaultAbiCoder().encode(["address"], [record.permit2]);
  const creationMatches = tx.data.toLowerCase() === (artifact.bytecode + constructorArgs.slice(2)).toLowerCase();

  let expectedRuntime = artifact.deployedBytecode.slice(2).toLowerCase();
  const permit2Word = ethers.zeroPadValue(record.permit2, 32).slice(2).toLowerCase();
  const refs = compiled.evm.deployedBytecode.immutableReferences || {};
  for (const slots of Object.values(refs)) {
    for (const { start, length } of slots) {
      expectedRuntime = expectedRuntime.slice(0, start * 2) + permit2Word.slice(64 - length * 2) + expectedRuntime.slice((start + length) * 2);
    }
  }
  const live = (await ethers.provider.getCode(record.executor)).slice(2).toLowerCase();
  const runtimeMatches = live === expectedRuntime;

  const exec = await ethers.getContractAt("AchSponsoredExecutorV3", record.executor);
  const onChain = {
    PERMIT2: await exec.PERMIT2(),
    WITNESS_TYPE_STRING: await exec.WITNESS_TYPE_STRING(),
    owner: await exec.owner(),
  };
  if (ethers.getAddress(onChain.PERMIT2) !== ethers.getAddress(record.permit2)) throw new Error("PERMIT2 mismatch");
  if (onChain.WITNESS_TYPE_STRING !== record.witnessTypeString) throw new Error("witness type string mismatch");

  record.bytecodeVerification = {
    checkedAt: new Date().toISOString(),
    compiler: {
      solc: buildInfo.solcLongVersion,
      optimizer: buildInfo.input.settings.optimizer,
      viaIR: Boolean(buildInfo.input.settings.viaIR),
      evmVersion: buildInfo.input.settings.evmVersion,
    },
    creationBytecodeHash: ethers.keccak256(artifact.bytecode),
    creationInputMatchesArtifact: creationMatches,
    runtimeCodeHash: ethers.keccak256("0x" + live),
    runtimeBytes: live.length / 2,
    runtimeMatchesArtifact: runtimeMatches,
    immutableSlotsFilled: Object.values(refs).reduce((n, s) => n + s.length, 0),
    gasUsed: receipt.gasUsed.toString(),
    owner: onChain.owner,
  };
  console.log(JSON.stringify(record.bytecodeVerification, null, 2));
  if (!creationMatches || !runtimeMatches) {
    process.exitCode = 1;
    console.error("BYTECODE MISMATCH: deployed code is not this checkout's artifact");
    return;
  }
  fs.writeFileSync(recordPath, JSON.stringify(record, null, 2) + "\n");
  console.log(`verified and recorded in ${recordPath}`);
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
