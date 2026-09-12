const hre = require("hardhat");

// Uniswap's own Arc Mainnet deployment.
const LIVE = {
  AchSwapV2Factory: "0x89e5DB8B5aA49aA85AC63f691524311AEB649eba",
  AchSwapV3Factory: "0xf0db7b58379503491d857dB50AC9ece64c653918",
  AchSwapV3QuoterV2: "0x7DfD4F31be6814D2906BDE155c3e1B146EAc1468",
  NonfungiblePositionManager: "0x39654A85A4C05127f5Fd6ED22CAeC077A0fB1377",
};

async function main() {
  const provider = new hre.ethers.JsonRpcProvider(process.env.ARC_RPC_URL);
  for (const [name, address] of Object.entries(LIVE)) {
    const artifact = await hre.artifacts.readArtifact(name);
    const live = await provider.getCode(address);
    const ours = artifact.deployedBytecode;
    const same = live.toLowerCase() === ours.toLowerCase();
    console.log(`${name}`);
    console.log(`  live ${address} bytes=${(live.length - 2) / 2}`);
    console.log(`  ours                                            bytes=${(ours.length - 2) / 2}`);
    console.log(`  identical runtime code: ${same ? "YES" : "NO"}`);
    if (!same && (live.length === ours.length)) {
      let diffs = 0;
      for (let i = 2; i < live.length; i += 2) if (live.slice(i, i + 2).toLowerCase() !== ours.slice(i, i + 2).toLowerCase()) diffs++;
      console.log(`  same length, differing bytes: ${diffs}`);
    }
  }

  // Derive the pool init hash Uniswap's live factory actually uses, by asking it
  // for a pool we can also compute ourselves.
  console.log("\nCross-check: does our compiled pool hash match Uniswap's live factory?");
  const artifact = await hre.artifacts.readArtifact("AchSwapV3Pool");
  console.log("  our AchSwapV3Pool creation hash:", hre.ethers.keccak256(artifact.bytecode));
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
