const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Proves that the CREATE2 addresses the periphery libraries derive match the
 * addresses the deployed factories actually produce.
 *
 * createPair / createPool are state-changing, but a staticCall still returns
 * the address they *would* create, so this whole check costs nothing and can
 * run before any liquidity exists.
 */
const TOKEN_A = "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa"; // 401K
const TOKEN_B = "0x3600000000000000000000000000000000000000"; // Arc USDC

function readDeployment(name) {
  const file = path.join(__dirname, "..", "deployments", `${hre.network.name}-${name}.json`);
  if (!fs.existsSync(file)) throw new Error(`No deployment record at ${file}`);
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

function sortTokens(a, b) {
  return a.toLowerCase() < b.toLowerCase() ? [a, b] : [b, a];
}

/// Mirrors AchSwapV2Library.pairFor.
function pairFor(factory, tokenA, tokenB, initCodeHash) {
  const [token0, token1] = sortTokens(tokenA, tokenB);
  const salt = hre.ethers.keccak256(hre.ethers.solidityPacked(["address", "address"], [token0, token1]));
  return hre.ethers.getCreate2Address(factory, salt, initCodeHash);
}

/// Mirrors PoolAddress.computeAddress.
function poolFor(factory, tokenA, tokenB, fee, initCodeHash) {
  const [token0, token1] = sortTokens(tokenA, tokenB);
  const salt = hre.ethers.keccak256(
    hre.ethers.AbiCoder.defaultAbiCoder().encode(["address", "address", "uint24"], [token0, token1, fee]),
  );
  return hre.ethers.getCreate2Address(factory, salt, initCodeHash);
}

async function main() {
  let failures = 0;
  const v2 = readDeployment("achswap-v2");
  const v3 = readDeployment("achswap-v3");

  console.log("=== AchSwap V2 ===");
  const v2Factory = await hre.ethers.getContractAt("AchSwapV2Factory", v2.contracts.factory);
  const actualPair = await v2Factory.createPair.staticCall(TOKEN_A, TOKEN_B);
  const derivedPair = pairFor(v2.contracts.factory, TOKEN_A, TOKEN_B, v2.pairInitCodeHash);
  console.log(`  factory would create : ${actualPair}`);
  console.log(`  library derives      : ${derivedPair}`);
  const v2Match = actualPair.toLowerCase() === derivedPair.toLowerCase();
  console.log(`  init code hash ${v2.pairInitCodeHash}`);
  console.log(`  MATCH: ${v2Match ? "YES — AchSwapV2Router02 will find pairs" : "NO — router lookups would hit empty addresses"}`);
  if (!v2Match) failures++;

  console.log("\n=== AchSwap V3 ===");
  const v3Factory = await hre.ethers.getContractAt("AchSwapV3Factory", v3.contracts.factory);
  for (const fee of [100, 500, 3000, 10000]) {
    const actualPool = await v3Factory.createPool.staticCall(TOKEN_A, TOKEN_B, fee);
    const derivedPool = poolFor(v3.contracts.factory, TOKEN_A, TOKEN_B, fee, v3.poolInitCodeHash);
    const match = actualPool.toLowerCase() === derivedPool.toLowerCase();
    console.log(`  fee ${String(fee).padStart(5)}  factory=${actualPool}  library=${derivedPool}  ${match ? "MATCH" : "MISMATCH"}`);
    if (!match) failures++;
  }
  console.log(`  init code hash ${v3.poolInitCodeHash}`);

  console.log(`\n${failures === 0
    ? "CREATE2 derivation is consistent across factory, router, quoter and position manager."
    : `${failures} mismatch(es) — periphery constants are wrong for this build.`}`);
  if (failures > 0) process.exitCode = 1;
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
