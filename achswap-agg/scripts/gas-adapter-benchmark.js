const hre = require("hardhat");

/**
 * Measures a swap through a real V2 adapter rather than a mock one.
 *
 * gas-benchmark.js isolates the router; this adds the adapter's own work — the
 * allowance handling and the router call — which is where most of a live swap's gas
 * actually goes. The first swap pays to establish the allowance and every later one
 * does not, so both are reported: the first number is a one-off per token, the
 * steady-state number is what a user pays.
 */
const abi = hre.ethers.AbiCoder.defaultAbiCoder();
const ZERO = hre.ethers.ZeroAddress;
const FAR_DEADLINE = 9999999999n;

async function deploy(name, args = []) {
  const factory = await hre.ethers.getContractFactory(name, args.length === 0 ? undefined : undefined);
  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

async function main() {
  const [owner, user] = await hre.ethers.getSigners();

  const tokenIn = await deploy("MockERC20", ["Token A", "A", 18]);
  const tokenOut = await deploy("MockERC20", ["Token B", "B", 18]);
  const v2Router = await deploy("MockV2Router");
  const v2Factory = await deploy("MockV2Factory");

  const feeController = await deploy("AchFeeController", [owner.address]);
  const vault = await deploy("AchVault");
  const quoteEngine = await deploy("AchQuoteEngine", [feeController.target]);
  const router = await deploy("AchExecutionRouter", [
    quoteEngine.target, vault.target, feeController.target,
  ]);
  await (await vault.setRouter(router.target)).wait();
  await (await quoteEngine.setRouter(router.target)).wait();

  const adapter = await deploy("AchV2Adapter", [v2Router.target, v2Factory.target, tokenOut.target]);
  await (await adapter.setExecutor(router.target)).wait();
  await (await quoteEngine.addAdapterWithMetadata(
    adapter.target, 1,
    hre.ethers.encodeBytes32String("V2"),
    hre.ethers.keccak256(hre.ethers.toUtf8Bytes("V2_DOMAIN")),
    v2Router.target, v2Factory.target, ZERO, tokenOut.target,
  )).wait();

  await (await v2Factory.setPair(tokenIn.target, tokenOut.target, v2Router.target)).wait();
  await (await tokenIn.mint(user.address, hre.ethers.parseEther("1000"))).wait();
  await (await tokenOut.mint(v2Router.target, hre.ethers.parseEther("100000"))).wait();
  await (await tokenIn.connect(user).approve(router.target, hre.ethers.MaxUint256)).wait();

  const amount = 10000n;
  const path = abi.encode(["address[]"], [[tokenIn.target, tokenOut.target]]);
  const routeData = abi.encode(
    ["tuple(uint8 adapterIdx,uint16 bps,bytes data)[]"],
    [[[0, 10000, path]]],
  );

  console.log("V2 adapter path, single segment\n");
  for (let i = 1; i <= 3; i++) {
    const tx = await router.connect(user).swap(
      tokenIn.target, tokenOut.target, amount, 1n, user.address, ZERO, routeData, FAR_DEADLINE,
    );
    const receipt = await tx.wait();
    const label = i === 1 ? "first swap (establishes allowance)" : `swap ${i}`;
    console.log(`  ${label.padEnd(36)} ${receipt.gasUsed}`);
  }
  console.log("\nThe allowance is granted once per token/router pair. Before this change");
  console.log("every swap paid an approve plus a reset-to-zero on top of the steady figure.");
}

main().catch((error) => { console.error(error); process.exitCode = 1; });
