/**
 * Exports runtime code + constructor-written storage of the direct-pool adapters, bound to the
 * live AchRouteExecutor, for eth_call injection by the router's preview simulation. Runs on a
 * local Arc fork only (the constructors check that every factory has code); nothing is sent to
 * any network.
 *
 *   FORK_ARC=1 ARC_RPC_URL=https://rpc.mainnet.arc.io npx hardhat run scripts/export-preview-adapters.js
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const EXECUTOR = "0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8";
const POOL_MANAGER = "0x8366a39CC670B4001A1121B8F6A443A643e40951";
const LUNYA_FACTORY = "0x711492DF23F320745de6fD7f0ab9564FDBfeA016";
const LUNYA_CALLBACK = "0xd9c40d3a";
const OUT = path.resolve(__dirname, "../../../achswapv3-sponsored/router/lens/preview-adapters.json");
const { V2_FACTORIES, CL_FACTORIES } = require("./direct-adapter-config");
const coder = hre.ethers.AbiCoder.defaultAbiCoder();

async function main() {
  if (hre.network.name !== "hardhat") throw new Error("fork only");
  await hre.network.provider.send("evm_mine", []);
  const specs = [
    [14, "AchV2PairExecutionAdapter", [EXECUTOR, V2_FACTORIES.map((f) => f[1]), V2_FACTORIES.map((f) => f[2]), V2_FACTORIES.map((f) => f[3])],
      V2_FACTORIES.map((f) => f[1])],
    [15, "AchV3PoolExecutionAdapter", [EXECUTOR, CL_FACTORIES.map((f) => f[1]), CL_FACTORIES.map((f) => f[2]), CL_FACTORIES.map((f) => f[3])],
      CL_FACTORIES.map((f) => f[1])],
    [16, "AchV4HookExecutionAdapter", [EXECUTOR, POOL_MANAGER, EXECUTOR], []],
    // Lunya: factory and callback selector are immutables, so the runtime code carries them.
    [17, "AchLunyaPoolExecutionAdapter", [EXECUTOR, LUNYA_FACTORY, LUNYA_CALLBACK], []],
  ];
  const out = { executor: EXECUTOR, executorAdaptersSlot: 3, adapters: {} };
  for (const [id, name, args, factories] of specs) {
    const c = await (await hre.ethers.getContractFactory(name)).deploy(...args);
    await c.waitForDeployment();
    const storage = {};
    // Slot 0 is the per-factory config mapping in both factory-configured adapters.
    for (const f of factories) {
      const key = hre.ethers.keccak256(coder.encode(["address", "uint256"], [f, 0]));
      storage[key] = await hre.ethers.provider.getStorage(c.target, key);
    }
    out.adapters[id] = {
      contractName: name,
      address: "0x" + (0xa0a00000n + BigInt(id)).toString(16).padStart(40, "0"),
      code: await hre.ethers.provider.getCode(c.target),
      storage,
    };
    console.log(`${name} (id ${id}): ${(out.adapters[id].code.length - 2) / 2} bytes, ${Object.keys(storage).length} storage slots`);
  }
  fs.writeFileSync(OUT, JSON.stringify(out) + "\n");
  console.log(`written ${OUT}`);
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
