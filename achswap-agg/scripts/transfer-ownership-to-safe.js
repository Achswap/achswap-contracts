/**
 * Moves contract administration from the deployer key (0x5820…DC11) to the treasury Safe
 * (security review 2026-10, M-01): no single key can then pause, schedule adapters or fees, deny
 * hooks or change the gasless allowlists.
 *
 *   AchRouteExecutor, AchV4HookExecutionAdapter (Ownable2Step): transferOwnership(Safe) here, then
 *     the Safe sends acceptOwnership() to each (a Safe transaction; the call data is printed).
 *   AchSponsoredExecutorV3 (single-step Ownable): transferOwnership(Safe) takes effect at once.
 *
 * Do this AFTER anything that still needs the deployer key, such as scheduling the Virtuals adapter
 * (scripts/deploy-virtuals-adapter.js). Afterwards every owner action is a Safe transaction,
 * including the gasless relayer list (scripts/manage-sponsored-executor.js).
 *
 *   Dry run (reads only):   npx hardhat run scripts/transfer-ownership-to-safe.js --network arcMainnet
 *   Rehearsal on a fork:    FORK_ARC=1 ARC_RPC_URL=… npx hardhat run scripts/transfer-ownership-to-safe.js
 *   Live (owner key):       LIVE=YES npx hardhat run scripts/transfer-ownership-to-safe.js --network arcMainnet
 *   ONLY=executor,v4adapter,sponsored limits which contracts are moved.
 */

const hre = require("hardhat");

const { ethers } = hre;
const OWNER = ethers.getAddress("0x5820cdcEE868F395eB26fA9b00123f4b7530DC11");
const SAFE = ethers.getAddress("0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0");
const CONTRACTS = [
  { key: "executor", label: "AchRouteExecutor", address: ethers.getAddress("0x1B844738455b8060D12839331b35893526E9d314"), twoStep: true },
  { key: "v4adapter", label: "AchV4HookExecutionAdapter", address: ethers.getAddress("0x74A60d5aAA7515b199Ce4aAd4E6D2eB7f25F0E16"), twoStep: true },
  { key: "sponsored", label: "AchSponsoredExecutorV3", address: ethers.getAddress("0x5D5B486D032Da0B9d02651375CEe1107D40bef0b"), twoStep: false },
];
const ABI = [
  "function owner() view returns (address)",
  "function pendingOwner() view returns (address)",
  "function transferOwnership(address newOwner)",
  "function acceptOwnership()",
];

async function main() {
  const live = process.env.LIVE === "YES";
  const isFork = hre.network.name === "hardhat";
  const only = process.env.ONLY ? new Set(process.env.ONLY.split(",").map((s) => s.trim())) : null;
  let [signer] = await ethers.getSigners();
  if (isFork) {
    await hre.network.provider.send("evm_mine", []);
    await hre.network.provider.send("hardhat_impersonateAccount", [OWNER]);
    await hre.network.provider.send("hardhat_setBalance", [OWNER, "0x3635C9ADC5DEA00000"]);
    signer = await ethers.getSigner(OWNER);
  }
  if ((await ethers.provider.getNetwork()).chainId !== 5042n) throw new Error("expected Arc mainnet (5042) or an Arc fork");
  const safe = new ethers.Contract(SAFE, ["function getThreshold() view returns (uint256)", "function getOwners() view returns (address[])"], ethers.provider);
  const [threshold, owners] = await Promise.all([safe.getThreshold(), safe.getOwners()]);
  if (threshold < 2n || owners.length < 2) throw new Error("the Safe is not a multi-owner Safe: refusing to move ownership to it");
  console.log(`Safe ${SAFE}: ${threshold}-of-${owners.length}`);

  const accept = [];
  for (const c of CONTRACTS) {
    if (only && !only.has(c.key)) continue;
    const contract = new ethers.Contract(c.address, ABI, signer);
    const owner = await contract.owner();
    if (owner === SAFE) { console.log(`${c.label}: already owned by the Safe`); continue; }
    if (owner !== signer.address) throw new Error(`${c.label}: owned by ${owner}, not the signer`);
    if (c.twoStep && (await contract.pendingOwner()) === SAFE) {
      console.log(`${c.label}: transfer already started; the Safe must accept`);
      accept.push(c);
      continue;
    }
    if (!live && !isFork) {
      console.log(`DRY RUN: would transferOwnership(${SAFE}) on ${c.label}${c.twoStep ? " (then the Safe accepts)" : " (immediate)"}`);
      if (c.twoStep) accept.push(c);
      continue;
    }
    const receipt = await (await contract.transferOwnership(SAFE)).wait();
    console.log(`${c.label}: transferOwnership(Safe) tx ${receipt.hash}${c.twoStep ? " — pending the Safe's acceptOwnership()" : " — the Safe owns it now"}`);
    if (c.twoStep) accept.push(c);
  }
  if (accept.length) {
    const data = new ethers.Interface(ABI).encodeFunctionData("acceptOwnership");
    console.log("\nSafe transactions to send (Safe → New transaction → Transaction builder, or a batch):");
    for (const c of accept) console.log(`  to ${c.address} (${c.label}), value 0, data ${data}`);
    if (isFork) {
      await hre.network.provider.send("hardhat_impersonateAccount", [SAFE]);
      await hre.network.provider.send("hardhat_setBalance", [SAFE, "0x3635C9ADC5DEA00000"]);
      const safeSigner = await ethers.getSigner(SAFE);
      for (const c of accept) {
        await (await new ethers.Contract(c.address, ABI, safeSigner).acceptOwnership()).wait();
        console.log(`fork: ${c.label} owner now ${await new ethers.Contract(c.address, ABI, ethers.provider).owner()}`);
      }
    }
  }
  if (!live && !isFork) console.log("Set LIVE=YES to send. Nothing sent.");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
