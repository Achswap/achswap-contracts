const hre = require("hardhat");
const { MAX_UINT256, getCoreAddresses, getFullRangeTicks, getPoolKey } = require("./v4Params");

const ERC20_ABI = [
  "function approve(address spender, uint256 amount) returns (bool)",
];

async function main() {
  const { router } = getCoreAddresses();
  const tokenA = process.env.TOKEN_A;
  const tokenB = process.env.TOKEN_B;
  const hook = process.env.HOOK;
  if (!tokenA || !tokenB || !hook) throw new Error("TOKEN_A, TOKEN_B, and HOOK env vars are required");

  const key = getPoolKey(tokenA, tokenB, hook);
  const token0 = await hre.ethers.getContractAt(ERC20_ABI, key.currency0);
  const token1 = await hre.ethers.getContractAt(ERC20_ABI, key.currency1);
  await (await token0.approve(router, MAX_UINT256)).wait();
  await (await token1.approve(router, MAX_UINT256)).wait();

  const Router = await hre.ethers.getContractAt("AchSwapV4Router", router);
  const { tickLower, tickUpper } = getFullRangeTicks();
  const amount0Desired = hre.ethers.parseUnits(process.env.AMOUNT0_DESIRED || "1", Number(process.env.TOKEN0_DECIMALS || 18));
  const amount1Desired = hre.ethers.parseUnits(process.env.AMOUNT1_DESIRED || "1", Number(process.env.TOKEN1_DECIMALS || 18));

  const tx = await Router.addLiquidityFromAmounts({
    key,
    tickLower,
    tickUpper,
    salt: hre.ethers.ZeroHash,
    amount0Desired,
    amount1Desired,
    amount0Max: amount0Desired,
    amount1Max: amount1Desired,
    recipient: (await hre.ethers.getSigners())[0].address,
    deadline: Math.floor(Date.now() / 1000) + 3600,
    hookData: hre.ethers.toUtf8Bytes("achswap:add-liquidity"),
  });
  const receipt = await tx.wait();

  console.log("Liquidity added");
  console.log("Router:", router);
  console.log("tx:", receipt.hash);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
