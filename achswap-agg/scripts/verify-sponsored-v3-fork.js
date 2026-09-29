/**
 * Arc-mainnet-fork verification for AchSponsoredExecutorV3 (one-signature
 * Permit2 witness). Deploys the executor on an ephemeral local fork and runs
 * it against the REAL canonical Permit2 and REAL EURC. Nothing is deployed or
 * broadcast to any live network.
 *
 * Run: FORK_ARC=1 ARC_RPC_URL=https://rpc.mainnet.arc.io \
 *        npx hardhat run scripts/verify-sponsored-v3-fork.js
 *
 * Proves, against real Permit2:
 *  1. The witness type string matches Permit2's hashing: a wallet-style
 *     signTypedData signature executes, and executor.signingDigest equals
 *     the ethers EIP-712 digest under the real Permit2 domain.
 *  2. Exact pull, output to recipient, no executor dust, approval reset.
 *  3. Tampering a signed field -> InvalidSigner; replay -> InvalidNonce;
 *     Permit2 invalidateUnorderedNonces cancels a signed swap.
 *  4. Best-effort probe of the 0x3600 USDC native-forward leg. 0x3600 is an
 *     Arc precompile a local fork may not emulate; the outcome is reported,
 *     not assumed. The USDC leg must be confirmed with a small live swap.
 */
const hre = require("hardhat");
const assert = require("node:assert/strict");

const PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3";
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const USDC_SCALE = 1000000000000n;
const EURC = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";
// EURC holder impersonated on the fork. Uniswap V4's PoolManager holds pooled EURC
// and is not going anywhere; override with EURC_HOLDER if that ever changes.
const HOLDER = process.env.EURC_HOLDER || "0x8366a39CC670B4001A1121B8F6A443A643e40951";

const ERC20 = [
  "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function transfer(address,uint256) returns (bool)",
];
const P2 = [
  "function DOMAIN_SEPARATOR() view returns (bytes32)",
  "function invalidateUnorderedNonces(uint256 wordPos, uint256 mask)",
];

const TYPES = {
  PermitWitnessTransferFrom: [
    { name: "permitted", type: "TokenPermissions" },
    { name: "spender", type: "address" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
    { name: "witness", type: "SponsoredSwap" },
  ],
  TokenPermissions: [
    { name: "token", type: "address" },
    { name: "amount", type: "uint256" },
  ],
  SponsoredSwap: [
    { name: "target", type: "address" },
    { name: "spender", type: "address" },
    { name: "tokenOut", type: "address" },
    { name: "minAmountOut", type: "uint256" },
    { name: "recipient", type: "address" },
    { name: "value", type: "uint256" },
    { name: "callDataHash", type: "bytes32" },
  ],
};
const DOMAIN = { name: "Permit2", chainId: 5042n, verifyingContract: PERMIT2 };

function message(order, executor) {
  return {
    permitted: { token: order.tokenIn, amount: order.amountIn },
    spender: executor,
    nonce: order.nonce,
    deadline: order.deadline,
    witness: {
      target: order.target,
      spender: order.spender,
      tokenOut: order.tokenOut,
      minAmountOut: order.minAmountOut,
      recipient: order.recipient,
      value: order.value,
      callDataHash: hre.ethers.keccak256(order.callData),
    },
  };
}

async function reverts(promise, pattern) {
  try {
    await (await promise).wait();
  } catch (e) {
    const text = String(e.message);
    // Real Permit2 errors surface as custom-error selectors when the ABI is unknown.
    return pattern.test(text) ? true : text.slice(0, 200);
  }
  return false;
}

async function main() {
  const out = {};
  const { ethers } = hre;
  const net = await ethers.provider.getNetwork();
  assert.equal(net.chainId, 5042n, "fork must be Arc mainnet (5042)");
  // Mine one local block so calls run under the configured hardfork rules
  // (same workaround as verify-sponsored-fork.js).
  await hre.network.provider.send("evm_mine", []);
  assert.ok((await ethers.provider.getCode(PERMIT2)) !== "0x", "real Permit2 has no code on fork");

  const [owner, user, relayer, attacker] = await ethers.getSigners();
  await hre.network.provider.send("hardhat_setBalance", [user.address, "0x56BC75E2D63100000"]);

  const exec = await (await ethers.getContractFactory("AchSponsoredExecutorV3")).deploy(PERMIT2);
  await exec.waitForDeployment();
  const tgt = await (await ethers.getContractFactory("MockHonestTarget")).deploy();
  await tgt.waitForDeployment();
  const outTok = await (await ethers.getContractFactory("MockERC20")).deploy("ForkOut", "FOUT", 18);
  await outTok.waitForDeployment();
  await outTok.mint(tgt.target, ethers.parseUnits("1000000000", 18));

  await (await exec.addInputToken(EURC)).wait();
  await (await exec.addInputToken(USDC_NATIVE)).wait();
  await (await exec.addTarget(tgt.target)).wait();
  await (await exec.addApprovalTarget(tgt.target)).wait();
  await (await exec.addRelayer(relayer.address)).wait();

  // Real EURC from a real holder to the local user.
  await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [HOLDER] });
  await hre.network.provider.send("hardhat_setBalance", [HOLDER, "0x56BC75E2D63100000"]);
  const holder = await ethers.getSigner(HOLDER);
  const eurcHolder = new ethers.Contract(EURC, ERC20, holder);
  const holderBal = await eurcHolder.balanceOf(HOLDER);
  assert.ok(holderBal > 0n, "holder has no EURC at fork block");
  const amountIn = holderBal / 10n;
  assert.ok(amountIn > 0n, "holder EURC too small");
  await (await eurcHolder.transfer(user.address, amountIn * 4n)).wait();
  await hre.network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [HOLDER] });
  const eurc = new ethers.Contract(EURC, ERC20, user);
  await (await eurc.approve(PERMIT2, ethers.MaxUint256)).wait();
  const permit2 = new ethers.Contract(PERMIT2, P2, user);

  const deadline = BigInt((await ethers.provider.getBlock("latest")).timestamp + 1800);
  let nonce = 0xa5a5000n;
  const order = (over = {}) => ({
    user: user.address,
    tokenIn: EURC,
    amountIn,
    nonce: (nonce += 1n),
    deadline,
    target: tgt.target,
    spender: tgt.target,
    tokenOut: outTok.target,
    minAmountOut: amountIn * 2n,
    recipient: user.address,
    value: 0n,
    callData: tgt.interface.encodeFunctionData("swap", [EURC, outTok.target, amountIn, user.address, 1n]),
    ...over,
  });
  const sign = (o) => user.signTypedData(DOMAIN, TYPES, message(o, exec.target));

  // 1. Digest agreement under the REAL Permit2 domain separator.
  const o1 = order();
  const walletDigest = ethers.TypedDataEncoder.hash(DOMAIN, TYPES, message(o1, exec.target));
  out.domainSeparatorMatches =
    (await permit2.DOMAIN_SEPARATOR()) === ethers.TypedDataEncoder.hashDomain(DOMAIN);
  out.signingDigestMatches = (await exec.signingDigest(o1)) === walletDigest;
  assert.ok(out.domainSeparatorMatches, "Permit2 domain differs from the one wallets sign");
  assert.ok(out.signingDigestMatches, "executor digest differs from wallet digest");

  // 2. Real execution.
  const sig1 = await sign(o1);
  const userEurcBefore = await eurc.balanceOf(user.address);
  const outBefore = await outTok.balanceOf(user.address);
  await (await exec.connect(relayer).execute(o1, sig1)).wait();
  out.eurcSpent = (userEurcBefore - (await eurc.balanceOf(user.address))).toString();
  out.netOut = ((await outTok.balanceOf(user.address)) - outBefore).toString();
  out.executorEurcDust = (await eurc.balanceOf(exec.target)).toString();
  out.approvalLeft = (await eurc.allowance(exec.target, tgt.target)).toString();
  assert.equal(BigInt(out.eurcSpent), amountIn);
  assert.equal(BigInt(out.netOut), amountIn * 2n);
  assert.equal(out.executorEurcDust, "0");
  assert.equal(out.approvalLeft, "0");

  // 3. Security properties enforced by the real Permit2.
  // InvalidNonce() = 0x756688fe, InvalidSigner() = 0x815e1d64
  out.replayRejected = await reverts(exec.connect(relayer).execute(o1, sig1), /InvalidNonce|0x756688fe/);
  const o2 = order();
  const sig2 = await sign(o2);
  out.tamperRecipientRejected = await reverts(
    exec.connect(relayer).execute({ ...o2, recipient: attacker.address }, sig2),
    /InvalidSigner|0x815e1d64/,
  );
  out.tamperMinOutRejected = await reverts(
    exec.connect(relayer).execute({ ...o2, minAmountOut: 1n }, sig2),
    /InvalidSigner|0x815e1d64/,
  );
  await (await permit2.invalidateUnorderedNonces(o2.nonce >> 8n, 1n << (o2.nonce & 255n))).wait();
  out.cancelledNonceRejected = await reverts(exec.connect(relayer).execute(o2, sig2), /InvalidNonce|0x756688fe/);
  for (const k of ["replayRejected", "tamperRecipientRejected", "tamperMinOutRejected", "cancelledNonceRejected"]) {
    assert.equal(out[k], true, `${k}: ${out[k]}`);
  }

  // 4. Best-effort USDC (0x3600) native-forward probe.
  const usdc = new ethers.Contract(USDC_NATIVE, ERC20, user);
  const amount6 = 1_000_000n;
  try {
    await (await usdc.approve(PERMIT2, ethers.MaxUint256)).wait();
    const o3 = order({
      tokenIn: USDC_NATIVE,
      amountIn: amount6,
      spender: ethers.ZeroAddress,
      value: amount6 * USDC_SCALE,
      minAmountOut: amount6 * USDC_SCALE * 2n,
      callData: tgt.interface.encodeFunctionData("swapNative", [outTok.target, user.address, 1n]),
    });
    const before = await outTok.balanceOf(user.address);
    await (await exec.connect(relayer).execute(o3, await sign(o3))).wait();
    out.usdcNativeForward = {
      ok: true,
      netOut: ((await outTok.balanceOf(user.address)) - before).toString(),
      executorNativeDust: (await ethers.provider.getBalance(exec.target)).toString(),
    };
  } catch (e) {
    out.usdcNativeForward = {
      ok: false,
      note: "0x3600 precompile not emulated on this fork; confirm with a small live swap",
      error: String(e.message).slice(0, 200),
    };
  }

  console.log(JSON.stringify(out, null, 2));
  console.log("V3-FORK-VERIFY: PASS (EURC leg against real Permit2)");
}

main().catch((e) => {
  console.error("V3-FORK-VERIFY-FAILED:", e);
  process.exitCode = 1;
});
