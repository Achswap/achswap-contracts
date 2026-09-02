const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Live check of the adapter's V2 add-liquidity path.
 *
 * Deliberately offers more of the paired token than the pool's ratio can absorb, so
 * the USDC side binds and the paired side comes back as change. That exercises both
 * refund paths against a real router rather than a mock, which is the half the unit
 * tests cannot reach.
 *
 *   SMOKE_SEND=1 npx hardhat run scripts/smoke-native-adapter-lp.js --network arcMainnet
 */

const SCALE = 10n ** 12n;
const AGG_DIR = path.join(__dirname, "..", "deployments");
const EURC = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";

const ERC20_ABI = [
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
];
const PAIR_ABI = [
  "function token0() view returns (address)",
  "function getReserves() view returns (uint112,uint112,uint32)",
  "function balanceOf(address) view returns (uint256)",
];
const FACTORY_ABI = ["function getPair(address,address) view returns (address)"];

async function main() {
  const network = hre.network.name;
  const [signer] = await hre.ethers.getSigners();
  const rec = JSON.parse(fs.readFileSync(path.join(AGG_DIR, `${network}-arc-native-adapter.json`), "utf8"));

  const adapterAddress = rec.contracts.arcNativeUsdcAdapter;
  const usdcAddress = rec.dependencies.usdc;
  const adapter = await hre.ethers.getContractAt("AchArcNativeUsdcAdapter", adapterAddress);

  const dex = JSON.parse(fs.readFileSync(
    path.join(__dirname, "..", "..", "achswap-dex", "deployments", `${network}-achswap-v2.json`), "utf8",
  ));
  const factory = new hre.ethers.Contract(dex.contracts.factory, FACTORY_ABI, hre.ethers.provider);
  const pairAddress = await factory.getPair(usdcAddress, EURC);
  if (pairAddress === hre.ethers.ZeroAddress) throw new Error("No USDC/EURC V2 pair");

  const pair = new hre.ethers.Contract(pairAddress, PAIR_ABI, hre.ethers.provider);
  const eurc = new hre.ethers.Contract(EURC, ERC20_ABI, signer);
  const usdc = new hre.ethers.Contract(usdcAddress, ERC20_ABI, hre.ethers.provider);

  const [token0, reserves] = await Promise.all([pair.token0(), pair.getReserves()]);
  const usdcIsToken0 = token0.toLowerCase() === usdcAddress.toLowerCase();
  const reserveUsdc = usdcIsToken0 ? reserves[0] : reserves[1];
  const reserveEurc = usdcIsToken0 ? reserves[1] : reserves[0];

  console.log(`Pair ${pairAddress}`);
  console.log(`  reserves: ${reserveUsdc} USDC / ${reserveEurc} EURC (6-decimal units)\n`);

  const usdcDesired = BigInt(process.env.SMOKE_USDC_6 || "2000"); // 0.002 USDC
  const ratioEurc = (usdcDesired * reserveEurc) / reserveUsdc;
  const eurcDesired = (ratioEurc * 120n) / 100n; // 20% more than the ratio wants
  const value = usdcDesired * SCALE;

  console.log(`Offering ${usdcDesired} USDC and ${eurcDesired} EURC units`);
  console.log(`  the ratio absorbs about ${ratioEurc} EURC, so ~${eurcDesired - ratioEurc} should come back\n`);

  const eurcBalance = await eurc.balanceOf(signer.address);
  if (eurcBalance < eurcDesired) throw new Error(`Need ${eurcDesired} EURC units, have ${eurcBalance}`);

  const deadline = BigInt((await hre.ethers.provider.getBlock("latest")).timestamp + 1800);
  const args = [EURC, eurcDesired, 0n, 0n, signer.address, deadline];

  if (process.env.SMOKE_SEND !== "1") {
    console.log("Simulation only. Re-run with SMOKE_SEND=1 (an EURC approval to the adapter is needed first).");
    return;
  }

  if ((await eurc.allowance(signer.address, adapterAddress)) < eurcDesired) {
    console.log("Approving EURC to the adapter…");
    const approveTx = await eurc.approve(adapterAddress, eurcDesired);
    await approveTx.wait();
    console.log(`  ${approveTx.hash}`);
  }

  const beforeEurc = await eurc.balanceOf(signer.address);
  const beforeNative = await hre.ethers.provider.getBalance(signer.address);
  const beforeLp = await pair.balanceOf(signer.address);

  const gas = await adapter.addLiquidityV2.estimateGas(...args, { value });
  const tx = await adapter.addLiquidityV2(...args, { value, gasLimit: (gas * 150n) / 100n });
  const receipt = await tx.wait();

  const afterEurc = await eurc.balanceOf(signer.address);
  const afterNative = await hre.ethers.provider.getBalance(signer.address);
  const afterLp = await pair.balanceOf(signer.address);
  const gasCost = receipt.gasUsed * (receipt.gasPrice ?? 0n);

  console.log(`\nSENT ${receipt.hash}`);
  console.log(`  LP minted to caller: ${afterLp - beforeLp}`);
  console.log(`  EURC spent:  ${beforeEurc - afterEurc} of ${eurcDesired} offered  (refund ${eurcDesired - (beforeEurc - afterEurc)})`);
  console.log(`  USDC spent:  ${(beforeNative - afterNative - gasCost) / SCALE} of ${usdcDesired} offered`);
  console.log(`  gas used:    ${receipt.gasUsed}  (${hre.ethers.formatEther(gasCost)} USDC)`);
  console.log(`\n  adapter left holding: ${await usdc.balanceOf(adapterAddress)} USDC, ${await eurc.balanceOf(adapterAddress)} EURC (expect 0, 0)`);
  console.log(`  adapter allowances:   USDC ${await usdc.allowance(adapterAddress, dex.contracts.router02)}, EURC ${await eurc.allowance(adapterAddress, dex.contracts.router02)} (expect 0, 0)`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
