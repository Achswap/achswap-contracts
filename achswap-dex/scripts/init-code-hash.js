const hre = require("hardhat");

/**
 * The V2 and V3 periphery libraries embed the creation-code hash of the pair /
 * pool as a compile-time constant and use it for CREATE2 address derivation.
 * A fork that renames contracts or changes compiler settings changes that hash,
 * and every router/quoter lookup then resolves to an address with no code.
 *
 * This prints the real hashes for the current build so the constants in
 * AchSwapV2Library and PoolAddress can be verified before anything is deployed.
 */
const fs = require("fs");
const path = require("path");

const REPO = path.resolve(__dirname, "..", "..");

/// Read the constants straight out of the fork sources so this check keeps
/// working after they are updated, instead of comparing against a stale copy.
function constantFromSource(file, regex) {
  const source = fs.readFileSync(path.join(REPO, file), "utf8");
  const match = source.match(regex);
  if (!match) throw new Error(`could not find the init code hash constant in ${file}`);
  return `0x${match[1].toLowerCase()}`;
}

const CONSTANTS = {
  pair: constantFromSource(
    "v2/periphery/contracts/libraries/AchSwapV2Library.sol",
    /hex'([0-9a-fA-F]{64})'/,
  ),
  pool: constantFromSource(
    "v3/periphery/contracts/libraries/PoolAddress.sol",
    /POOL_INIT_CODE_HASH = 0x([0-9a-fA-F]{64})/,
  ),
};

async function creationHash(name) {
  const artifact = await hre.artifacts.readArtifact(name);
  return {
    hash: hre.ethers.keccak256(artifact.bytecode),
    creationBytes: (artifact.bytecode.length - 2) / 2,
    runtimeBytes: (artifact.deployedBytecode.length - 2) / 2,
  };
}

async function main() {
  const pair = await creationHash("AchSwapV2Pair");
  const pool = await creationHash("AchSwapV3Pool");

  console.log("AchSwapV2Pair creation code hash");
  console.log("  computed:", pair.hash);
  console.log("  constant:", CONSTANTS.pair, "(AchSwapV2Library)");
  console.log("  match   :", pair.hash === CONSTANTS.pair ? "YES" : "NO  <-- AchSwapV2Library must be updated");

  console.log("\nAchSwapV3Pool creation code hash");
  console.log("  computed:", pool.hash);
  console.log("  constant:", CONSTANTS.pool, "(PoolAddress.POOL_INIT_CODE_HASH)");
  console.log("  match   :", pool.hash === CONSTANTS.pool ? "YES" : "NO  <-- PoolAddress must be updated");

  console.log("\nDeployable contract sizes (EIP-170 limit 24576):");
  for (const name of [
    "AchSwapV2Factory",
    "AchSwapV2Router02",
    "AchSwapV3Factory",
    "AchSwapV3Router",
    "NonfungiblePositionManager",
    "AchSwapV3Quoter",
    "AchSwapV3QuoterV2",
  ]) {
    try {
      const c = await creationHash(name);
      const over = c.runtimeBytes > 24576 ? "  OVER LIMIT" : "";
      console.log(`  ${name.padEnd(28)} runtime=${String(c.runtimeBytes).padStart(6)} creation=${String(c.creationBytes).padStart(6)}${over}`);
    } catch (e) {
      console.log(`  ${name.padEnd(28)} (not found: ${e.message.split("\n")[0]})`);
    }
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
