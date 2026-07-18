const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const ZERO = hre.ethers.ZeroAddress;
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const ACHS = "0x45Bb5425f293bdd209c894364C462421FF5FfA48";
const MAX_UINT160 = (1n << 160n) - 1n;

const ERC20_ABI = [
  "function balanceOf(address owner) view returns (uint256)",
  "function allowance(address owner,address spender) view returns (uint256)",
  "function decimals() view returns (uint8)",
  "function symbol() view returns (string)",
];

const PERMIT2_ABI = [
  "function allowance(address user,address token,address spender) view returns (uint160 amount,uint48 expiration,uint48 nonce)",
];

function readDeployment() {
  const deploymentPath = process.env.DEPLOYMENT_FILE || path.join(__dirname, "..", "deployments", `${hre.network.name}.json`);
  if (!fs.existsSync(deploymentPath)) throw new Error(`Deployment file not found: ${deploymentPath}`);
  return JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
}

function fmt(value, decimals = 18) {
  return hre.ethers.formatUnits(value, decimals);
}

function sameAddress(a, b) {
  return String(a).toLowerCase() === String(b).toLowerCase();
}

function getErrorMessage(error) {
  return (error && (error.shortMessage || error.message)) || String(error);
}

async function latestDeadline() {
  const block = await hre.ethers.provider.getBlock("latest");
  return BigInt(block.timestamp + 1800);
}

async function signSignedExecution(gaslessAddress, signer, request, permitNonce, permitDeadline) {
  const network = await hre.ethers.provider.getNetwork();
  return signer.signTypedData(
    {
      name: "AchSwapGasless",
      version: "1",
      chainId: network.chainId,
      verifyingContract: gaslessAddress,
    },
    {
      SignedExecution: [
        { name: "kind", type: "uint8" },
        { name: "user", type: "address" },
        { name: "tokenIn", type: "address" },
        { name: "tokenOut", type: "address" },
        { name: "amountIn", type: "uint256" },
        { name: "amountOutMin", type: "uint256" },
        { name: "recipient", type: "address" },
        { name: "referrer", type: "address" },
        { name: "deadline", type: "uint256" },
        { name: "nonce", type: "uint256" },
        { name: "sourceMask", type: "uint256" },
        { name: "dataHash", type: "bytes32" },
        { name: "permitNonce", type: "uint256" },
        { name: "permitDeadline", type: "uint256" },
      ],
    },
    {
      kind: request.kind,
      user: request.user,
      tokenIn: request.tokenIn,
      tokenOut: request.tokenOut,
      amountIn: request.amountIn,
      amountOutMin: request.amountOutMin,
      recipient: request.recipient,
      referrer: request.referrer,
      deadline: request.deadline,
      nonce: request.nonce,
      sourceMask: request.sourceMask,
      dataHash: hre.ethers.keccak256(request.data),
      permitNonce,
      permitDeadline,
    },
  );
}

async function getTokenStatus(tokenAddress, owner, permit2Address, gaslessAddress) {
  const token = new hre.ethers.Contract(tokenAddress, ERC20_ABI, hre.ethers.provider);
  const permit2 = new hre.ethers.Contract(permit2Address, PERMIT2_ABI, hre.ethers.provider);
  const now = BigInt(Math.floor(Date.now() / 1000));

  const [symbol, decimals, balance, tokenAllowance, permitAllowance] = await Promise.all([
    token.symbol().catch(() => "TOKEN"),
    token.decimals().catch(() => 18),
    token.balanceOf(owner).catch(() => 0n),
    token.allowance(owner, permit2Address).catch(() => 0n),
    permit2.allowance(owner, tokenAddress, gaslessAddress).catch(() => [0n, 0n, 0n]),
  ]);

  return {
    symbol,
    decimals,
    balance,
    tokenAllowance,
    permit2Amount: BigInt(permitAllowance[0]),
    permit2Expiration: BigInt(permitAllowance[1]),
    permit2Nonce: BigInt(permitAllowance[2]),
    now,
  };
}

function hasPermit2Approval(status, amount) {
  return status.balance >= amount &&
    status.tokenAllowance >= amount &&
    status.permit2Amount >= amount &&
    status.permit2Expiration > status.now;
}

function printTokenStatus(label, status, amount) {
  console.log(`${label} ${status.symbol} balance: ${status.balance} (${fmt(status.balance, status.decimals)})`);
  console.log(`${label} token->Permit2 allowance: ${status.tokenAllowance} (${fmt(status.tokenAllowance, status.decimals)})`);
  console.log(`${label} Permit2->gasless allowance: ${status.permit2Amount} (${fmt(status.permit2Amount, status.decimals)})`);
  console.log(`${label} Permit2 expiration: ${status.permit2Expiration}`);
  console.log(`${label} required amount: ${amount} (${fmt(amount, status.decimals)})`);
}

async function quoteAggregator(quoteEngine, tokenIn, tokenOut, amountIn, sourceMask, maxSplits) {
  const [grossOut, netOut, routeData] = await quoteEngine.quoteNetWithOptions.staticCall(
    tokenIn,
    tokenOut,
    amountIn,
    sourceMask,
    maxSplits,
  );
  if (grossOut <= 0n || netOut <= 0n || !routeData || routeData === "0x") {
    throw new Error(`No route for ${tokenIn} -> ${tokenOut}`);
  }
  return { grossOut, netOut, routeData };
}

async function runCase({ label, signer, gasless, quoteEngine, tokenIn, permitToken, tokenOut, amountIn, quoteAmountIn, sourceMask, maxSplits, permit2Address, gaslessAddress }) {
  const quote = await quoteAggregator(quoteEngine, tokenIn, tokenOut, quoteAmountIn, sourceMask, maxSplits);
  const deadline = await latestDeadline();
  const permitNonce = 0n;
  const requestNonce = (BigInt(Date.now()) << 32n) + BigInt(label.length);
  const amountOutMin = quote.netOut > 1000n ? (quote.netOut * 9900n) / 10000n : 1n;
  const request = {
    kind: 0,
    user: signer.address,
    tokenIn: permitToken,
    tokenOut,
    amountIn,
    amountOutMin,
    recipient: signer.address,
    referrer: ZERO,
    deadline,
    nonce: requestNonce,
    sourceMask,
    data: quote.routeData,
  };
  const permit = { nonce: permitNonce, deadline, signature: "0x" };
  const requestSignature = await signSignedExecution(gaslessAddress, signer, request, permitNonce, deadline);
  const status = await getTokenStatus(permitToken, signer.address, permit2Address, gaslessAddress);

  console.log(`\n${label}`);
  console.log(`Quote gross: ${quote.grossOut} (${fmt(quote.grossOut)})`);
  console.log(`Quote net:   ${quote.netOut} (${fmt(quote.netOut)})`);
  console.log(`Min out:     ${amountOutMin} (${fmt(amountOutMin)})`);
  console.log(`Route bytes: ${(quote.routeData.length - 2) / 2}`);
  printTokenStatus(label, status, amountIn);

  if (!hasPermit2Approval(status, amountIn)) {
    console.log(`${label} full static execution skipped: signer lacks required balance or one-time Permit2 approvals.`);
  }

  try {
    const amountOut = await gasless.executeSigned.staticCall(request, permit, requestSignature);
    console.log(`${label} static execution passed: ${amountOut} (${fmt(amountOut)})`);
    return true;
  } catch (error) {
    const message = getErrorMessage(error).split("\n")[0];
    if (message.includes("BadSignature")) throw new Error(`${label} failed EIP-712 signature verification`);
    if (hasPermit2Approval(status, amountIn)) throw new Error(`${label} static execution failed despite sufficient approvals: ${message}`);
    console.log(`${label} signed request reached execution but reverted before swap, as expected without approvals: ${message}`);
    return false;
  }
}

async function main() {
  const deployment = readDeployment();
  const c = deployment.contracts;
  const d = deployment.dependencies;
  const [signer] = await hre.ethers.getSigners();
  if (!c.gasless) {
    throw new Error("This deployment has no AchSwapGasless contract (expected for the arc-native profile by default)");
  }
  const gasless = await hre.ethers.getContractAt("AchSwapGasless", c.gasless, signer);
  const quoteEngine = await hre.ethers.getContractAt("AchQuoteEngine", c.quoteEngine, signer);

  console.log(`Gasless live smoke signer: ${signer.address}`);
  console.log(`Gasless contract: ${c.gasless}`);

  const [aggregator, permit2, wusdc, paused] = await Promise.all([
    gasless.AGGREGATOR(),
    gasless.PERMIT2(),
    gasless.WUSDC(),
    gasless.paused(),
  ]);

  if (!sameAddress(aggregator, c.executionRouter)) throw new Error(`Gasless aggregator mismatch: ${aggregator}`);
  if (!sameAddress(permit2, d.permit2)) throw new Error(`Gasless Permit2 mismatch: ${permit2}`);
  if (!sameAddress(wusdc, d.wusdc)) throw new Error(`Gasless WUSDC mismatch: ${wusdc}`);
  if (paused) throw new Error("Gasless contract is paused");
  console.log("Gasless immutable/config checks passed");

  const nativePermitAmount = hre.ethers.parseUnits(process.env.NATIVE_USDC_AMOUNT || "0.01", 6);
  const nativeAggregatorAmount = nativePermitAmount * 1000000000000n;
  await runCase({
    label: "Native USDC -> ACHS aggregator",
    signer,
    gasless,
    quoteEngine,
    tokenIn: ZERO,
    permitToken: USDC_NATIVE,
    tokenOut: ACHS,
    amountIn: nativePermitAmount,
    quoteAmountIn: nativeAggregatorAmount,
    sourceMask: 7n,
    maxSplits: 3,
    permit2Address: d.permit2,
    gaslessAddress: c.gasless,
  });

  const erc20Amount = hre.ethers.parseUnits(process.env.ERC20_AMOUNT || "1", 18);
  await runCase({
    label: "ACHS -> native USDC aggregator",
    signer,
    gasless,
    quoteEngine,
    tokenIn: ACHS,
    permitToken: ACHS,
    tokenOut: ZERO,
    amountIn: erc20Amount,
    quoteAmountIn: erc20Amount,
    sourceMask: 1n,
    maxSplits: 1,
    permit2Address: d.permit2,
    gaslessAddress: c.gasless,
  });

  console.log("Gasless smoke completed");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
