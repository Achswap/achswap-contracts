const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * Simulates a first-LP deposit into the AchSwap V2 fork, the exact call the app's
 * Add Liquidity form makes: approve both ERC20s, then addLiquidity (never
 * addLiquidityETH — the router's WETH is UnsupportedProtocol and reverts).
 *
 * staticCall only unless LIVE=true, so this costs nothing to run.
 */
const USDC = "0x3600000000000000000000000000000000000000";

async function main() {
  const [signer] = await hre.ethers.getSigners();
  const file = path.join(__dirname, "..", "deployments", `${hre.network.name}-achswap-v2.json`);
  const record = JSON.parse(fs.readFileSync(file, "utf8"));
  const routerAddress = record.contracts.router02;
  const factoryAddress = record.contracts.factory;

  const token = hre.ethers.getAddress(process.env.LP_TOKEN || "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa");
  const erc20 = [
    "function balanceOf(address) view returns (uint256)",
    "function decimals() view returns (uint8)",
    "function symbol() view returns (string)",
    "function allowance(address,address) view returns (uint256)",
    "function approve(address,uint256) returns (bool)",
  ];

  const usdc = new hre.ethers.Contract(USDC, erc20, signer);
  const other = new hre.ethers.Contract(token, erc20, signer);
  const [sym, dec] = [await other.symbol(), Number(await other.decimals())];

  const usdcAmount = hre.ethers.parseUnits(process.env.LP_USDC || "0.02", 6);
  const tokenAmount = hre.ethers.parseUnits(process.env.LP_TOKEN_AMOUNT || "1000", dec);

  console.log(`Signer   : ${signer.address}`);
  console.log(`Router   : ${routerAddress}`);
  console.log(`Balances : ${hre.ethers.formatUnits(await usdc.balanceOf(signer.address), 6)} USDC, `
    + `${hre.ethers.formatUnits(await other.balanceOf(signer.address), dec)} ${sym}`);
  console.log(`Depositing: ${hre.ethers.formatUnits(usdcAmount, 6)} USDC + ${hre.ethers.formatUnits(tokenAmount, dec)} ${sym}`);

  const factory = new hre.ethers.Contract(factoryAddress,
    ["function getPair(address,address) view returns (address)"], hre.ethers.provider);
  const existing = await factory.getPair(USDC, token);
  console.log(`Pair     : ${existing === hre.ethers.ZeroAddress ? "does not exist yet — this creates it" : existing}`);

  const router = new hre.ethers.Contract(routerAddress, [
    "function addLiquidity(address tokenA,address tokenB,uint256 amountADesired,uint256 amountBDesired,uint256 amountAMin,uint256 amountBMin,address to,uint256 deadline) returns (uint256 amountA,uint256 amountB,uint256 liquidity)",
  ], signer);

  const live = /^(1|true|yes)$/i.test(process.env.LIVE || "");
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 1200);

  for (const [c, amt, label] of [[usdc, usdcAmount, "USDC"], [other, tokenAmount, sym]]) {
    const allowance = await c.allowance(signer.address, routerAddress);
    if (allowance >= amt) { console.log(`  ${label} already approved`); continue; }
    if (!live) { console.log(`  ${label} needs approval (skipped in simulation)`); continue; }
    const tx = await c.approve(routerAddress, amt);
    console.log(`  approve ${label}: ${tx.hash}`);
    await tx.wait();
  }

  // A first deposit sets the price, so minimums must be zero: there is no existing
  // reserve ratio to protect against, and any nonzero minimum just reverts.
  const args = [USDC, token, usdcAmount, tokenAmount, 0n, 0n, signer.address, deadline];

  if (!live) {
    try {
      const r = await router.addLiquidity.staticCall(...args);
      console.log(`\nSimulation OK: would deposit ${hre.ethers.formatUnits(r[0], 6)} USDC + `
        + `${hre.ethers.formatUnits(r[1], dec)} ${sym}, minting ${r[2]} LP`);
    } catch (e) {
      console.log(`\nSimulation reverted: ${(e.shortMessage || e.message || "").slice(0, 200)}`);
      console.log("(expected before approvals — re-run with LIVE=true to approve and deposit)");
    }
    console.log("\nSimulation only. Re-run with LIVE=true to broadcast.");
    return;
  }

  const gas = await router.addLiquidity.estimateGas(...args);
  const tx = await router.addLiquidity(...args, { gasLimit: gas * 150n / 100n });
  console.log(`\naddLiquidity tx ${tx.hash}`);
  const receipt = await tx.wait();
  const pair = await factory.getPair(USDC, token);
  const lp = new hre.ethers.Contract(pair, erc20, hre.ethers.provider);
  console.log(`  mined in block ${receipt.blockNumber}, gas ${receipt.gasUsed}`);
  console.log(`  pair    : ${pair}`);
  console.log(`  LP held : ${hre.ethers.formatUnits(await lp.balanceOf(signer.address), 18)}`);
  console.log("\nAdd liquidity confirmed on the AchSwap V2 fork.");
}

main().catch((e) => { console.error(e); process.exitCode = 1; });
