/**
 * Fork-proof that AchSponsoredExecutor drives the REAL KyberSwap router and
 * the REAL LI.FI contract with REAL tokens + REAL Permit2 (Arc mainnet fork).
 *
 * Pair 401K -> KTEST is used because both are ordinary ERC20s (no 0x3600 leg,
 * which is fork-unrunnable — proven separately). Router addresses come from
 * the providers' own live APIs, never hardcoded from memory:
 *   Kyber /routes -> routerAddress ; LI.FI /quote -> transactionRequest.to
 *
 * Ephemeral fork only. NOTHING is broadcast to any live network.
 *
 * Run: FORK_ARC=1 ARC_RPC_URL=<endpoint> npx hardhat run scripts/verify-sponsored-swaps.js
 */
const hre = require("hardhat");
const assert = require("node:assert/strict");

const PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3";
const A401 = "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa";
const KTEST = "0x7555A09d2a6798fd863C014d54226E15b45B5085";
const HOLDER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";

const ERC20 = [
  "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function transfer(address,uint256) returns (bool)",
];

const PERMIT_TYPES = {
  PermitTransferFrom: [
    { name: "permitted", type: "TokenPermissions" },
    { name: "spender", type: "address" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
  ],
  TokenPermissions: [
    { name: "token", type: "address" },
    { name: "amount", type: "uint256" },
  ],
};
const SPONSORED_TYPES = {
  SponsoredCall: [
    { name: "user", type: "address" }, { name: "tokenIn", type: "address" },
    { name: "amountIn", type: "uint256" }, { name: "target", type: "address" },
    { name: "spender", type: "address" }, { name: "tokenOut", type: "address" },
    { name: "minAmountOut", type: "uint256" }, { name: "recipient", type: "address" },
    { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint256" },
    { name: "value", type: "uint256" }, { name: "callDataHash", type: "bytes32" },
    { name: "permitNonce", type: "uint256" }, { name: "permitDeadline", type: "uint256" },
  ],
};

async function main() {
  const out = {};
  const net = await hre.ethers.provider.getNetwork();
  assert.equal(net.chainId, 5042n);
  await hre.network.provider.send("evm_mine", []); // above fork block: configured rules
  const [user, relayer] = await hre.ethers.getSigners();

  const ExecF = await hre.ethers.getContractFactory("AchSponsoredExecutor");
  const exec = await ExecF.deploy(PERMIT2);
  await exec.waitForDeployment();
  await exec.addGaslessToken(A401);
  await exec.addRelayer(relayer.address);

  // Fund the fork user with real 401K from the holder (impersonated transfer).
  await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [HOLDER] });
  await hre.network.provider.send("hardhat_setBalance", [HOLDER, "0x56BC75E2D63100000"]);
  const holder = await hre.ethers.getSigner(HOLDER);
  const a401holder = new hre.ethers.Contract(A401, ERC20, holder);
  const amountIn = hre.ethers.parseUnits("1", 18);
  await (await a401holder.transfer(user.address, amountIn * 2n)).wait();
  await hre.network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [HOLDER] });

  const a401 = new hre.ethers.Contract(A401, ERC20, hre.ethers.provider);
  const ktest = new hre.ethers.Contract(KTEST, ERC20, hre.ethers.provider);

  async function runLeg(tag, target, spender, callData, value, recipient) {
    const dl = 9999999999n;
    const pNonce = BigInt(out.legs ? out.legs.length : 0);
    await exec.addTarget(target).catch(() => {});
    await exec.addApprovalTarget(spender).catch(() => {});
    const a401u = new hre.ethers.Contract(A401, ERC20, user);
    await (await a401u.approve(PERMIT2, amountIn)).wait();
    const psig = await user.signTypedData(
      { name: "Permit2", chainId: 5042n, verifyingContract: PERMIT2 },
      PERMIT_TYPES,
      { permitted: { token: A401, amount: amountIn }, spender: exec.target, nonce: pNonce, deadline: dl }
    );
    const rNonce = 1000n + pNonce;
    const req = {
      user: user.address, tokenIn: A401, amountIn, target, spender,
      tokenOut: KTEST, minAmountOut: 1n, recipient,
      nonce: rNonce, deadline: dl, value, callData,
    };
    const rsig = await user.signTypedData(
      { name: "AchSponsoredExecutor", version: "1", chainId: 5042n, verifyingContract: exec.target },
      SPONSORED_TYPES,
      { ...req, callDataHash: hre.ethers.keccak256(callData), permitNonce: pNonce, permitDeadline: dl }
    );
    const bOut = await ktest.balanceOf(recipient);
    const bIn = await a401.balanceOf(user.address);
    await (await exec.connect(relayer).execute(req, { nonce: pNonce, deadline: dl, signature: psig }, rsig)).wait();
    const leg = {
      tag, target,
      gotOut: ((await ktest.balanceOf(recipient)) - bOut).toString(),
      spentIn: (bIn - (await a401.balanceOf(user.address))).toString(),
      approvalLeft: (await a401.allowance(exec.target, spender)).toString(),
      execDustIn: (await a401.balanceOf(exec.target)).toString(),
      execDustOut: (await ktest.balanceOf(exec.target)).toString(),
    };
    assert.equal(leg.spentIn, amountIn.toString(), `${tag}: must pull exactly amountIn`);
    assert.equal(leg.approvalLeft, "0", `${tag}: approval must reset`);
    assert.equal(leg.execDustIn, "0", `${tag}: no input dust`);
    assert.equal(leg.execDustOut, "0", `${tag}: no output dust`);
    assert.ok(BigInt(leg.gotOut) > 0n, `${tag}: recipient must receive output`);
    (out.legs = out.legs || []).push(leg);
  }

  // ---- KYBER leg: real routes + real build, sender = executor ----
  const rq = await fetch(
    "https://aggregator-api.kyberswap.com/arc/api/v1/routes?tokenIn=" + A401 +
    "&tokenOut=" + KTEST + "&amountIn=" + amountIn.toString()
  ).then((r) => r.json());
  assert.equal(Number(rq.code), 0, "kyber routes failed: " + JSON.stringify(rq).slice(0, 200));
  out.kyberRouter = rq.data.routerAddress;
  // Sponsored flow must skip Kyber's server simulation (proven: it simulates a
  // direct router pull from `sender`, but sponsored users approve Permit2, not
  // the router — sim can never pass). Simulation happens locally instead, via
  // the executor/relay estimateGas on real calldata. See backend wiring notes.
  // Proven by calldata inspection (selector 0xe21fd0e9): the built calldata
  // encodes the RECIPIENT but NOT the sender — the Kyber router pulls input
  // from msg.sender (the executor) and pays the encoded recipient. So `sender`
  // is validation/simulation-only upstream: use the real mainnet executor
  // (passes Kyber wallet validation; the fork executor is a fresh address
  // Kyber rejects as "wallets invalid"). The fork executor still performs the
  // real pull + call + settlement under test.
  // Recipient must ALSO pass Kyber wallet validation (a fresh fork key does
  // not): use the operator's sponsor wallet. Output is asserted on its delta,
  // which additionally proves third-party recipients work.
  const REAL_EXECUTOR = "0x1bC5c96ce21bc721e97DcBeABe787B9d83Dc8b1d";
  const SPONSOR = "0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC";
  const buildPayload = {
    routeSummary: rq.data.routeSummary,
    sender: REAL_EXECUTOR,
    recipient: SPONSOR,
    enableGasEstimation: false,
    slippageTolerance: 500,
  };
  const bd = await fetch("https://aggregator-api.kyberswap.com/arc/api/v1/route/build", {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(buildPayload),
  }).then((r) => r.json());
  assert.equal(Number(bd.code), 0, "kyber build failed: " + JSON.stringify(bd).slice(0, 300));
  out.kyberBuildTo = bd.data.routerAddress || bd.data.to;
  await runLeg("kyber", out.kyberBuildTo, out.kyberBuildTo, bd.data.data, 0n, SPONSOR);

  // ---- LI.FI leg: real quote, fromAddress = user ----
  const lq = new URL("https://li.quest/v1/quote");
  for (const [k, v] of [
    ["fromChain", "5042"], ["toChain", "5042"], ["fromToken", A401], ["toToken", KTEST],
    ["fromAmount", amountIn.toString()], ["fromAddress", user.address],
    ["integrator", "achswap"], ["order", "CHEAPEST"], ["slippage", "0.05"], ["fee", "0"],
  ]) lq.searchParams.set(k, v);
  const lifi = await fetch(lq, { headers: { accept: "application/json" } }).then((r) => r.json());
  const ltx = lifi.transactionRequest || {};
  assert.ok(ltx.to && ltx.data, "lifi quote missing tx: " + JSON.stringify(lifi).slice(0, 200));
  out.lifiTo = ltx.to;
  out.lifiApproval = lifi.approvalAddress || null;
  out.lifiValue = String(ltx.value ?? "0x0");
  await runLeg("lifi", ltx.to, lifi.approvalAddress || ltx.to, ltx.data, BigInt(ltx.value ?? "0x0"), user.address);

  console.log(JSON.stringify(out, null, 2));
}

main().catch((e) => {
  console.error("SWAP-VERIFY-FAILED:", e);
  process.exitCode = 1;
});
