const hre = require("hardhat");
const { MAX_UINT256, MAX_SQRT_PRICE_MINUS_ONE, MIN_SQRT_PRICE_PLUS_ONE, getCoreAddresses, getPoolKey } = require("./v4Params");

const ERC20_ABI = [
  "function approve(address spender, uint256 amount) returns (bool)",
];

async function main() {
  const { router } = getCoreAddresses();
  const [swapper] = await hre.ethers.getSigners();
  const tokenA = process.env.TOKEN_A;
  const tokenB = process.env.TOKEN_B;
  const hook = process.env.HOOK;
  if (!tokenA || !tokenB || !hook) throw new Error("TOKEN_A, TOKEN_B, and HOOK env vars are required");

  const key = getPoolKey(tokenA, tokenB, hook);
  const zeroForOne = process.env.ZERO_FOR_ONE !== "false";
  const inputToken = zeroForOne ? key.currency0 : key.currency1;
  const outputToken = zeroForOne ? key.currency1 : key.currency0;
  const tokenIn = await hre.ethers.getContractAt(ERC20_ABI, inputToken);
  await (await tokenIn.approve(router, MAX_UINT256)).wait();

  const Router = await hre.ethers.getContractAt("AchSwapV4Router", router);
  const amountIn = hre.ethers.parseEther(process.env.SWAP_AMOUNT_IN || "1");
  const tx = await Router.exactInputSingle({
    key,
    zeroForOne,
    amountIn,
    amountOutMinimum: 0,
    sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE_PLUS_ONE : MAX_SQRT_PRICE_MINUS_ONE,
    recipient: swapper.address,
    deadline: Math.floor(Date.now() / 1000) + 3600,
    hookData: hre.ethers.toUtf8Bytes("achswap:swap"),
  });
  const receipt = await tx.wait();

  console.log("Swap complete");
  console.log("Router:", router);
  console.log("input token:", inputToken);
  console.log("output token:", outputToken);
  console.log("tx:", receipt.hash);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
