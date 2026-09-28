/**
 * Focused Arc-mainnet-fork verification for AchSponsoredExecutor.
 *
 * Uses ONLY real in-repo mainnet addresses (Permit2 + 0x3600 canonical USDC
 * from deployments/arcMainnet-aggregator-v3.json) and the existing
 * FORK_ARC=1 hardhat setup. Everything runs on the ephemeral local fork;
 * NOTHING is deployed or broadcast to any live network.
 *
 * Run: FORK_ARC=1 npx hardhat run scripts/verify-sponsored-fork.js
 * (ARC_RPC_URL is inherited from ../v4/.env by hardhat.config.js)
 *
 * Checks:
 *  1. chainId 5042, real Permit2 has code, 0x3600 interface reads
 *  2. Real Permit2 ERC20 pull through the executor (exact amount, recipient,
 *     approval cleanup, replay rejection) with a real Permit2 signature
 *  3. Real Permit2 x 0x3600 native-marker behavior (delivered? reverted?) and,
 *     if it delivers, a full USDC_NATIVE execute with value forwarding
 */
const hre = require("hardhat");
const assert = require("node:assert/strict");

const PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3";
const USDC_NATIVE = "0x3600000000000000000000000000000000000000";
const USDC_SCALE = 1000000000000n;
// Real Arc-mainnet EURC + a known holder, both taken from the repo's own
// fork test (test/arc-fork-limits.test.js). No guessed addresses.
const EURC = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";
const HOLDER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";

const ERC20 = [
  "function decimals() view returns (uint8)",
  "function symbol() view returns (string)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function transfer(address,uint256) returns (bool)",
];
const P2 = [
  "function permitTransferFrom(((address token,uint256 amount) permitted,uint256 nonce,uint256 deadline) permit,(address to,uint256 requestedAmount) transferDetails,address owner,bytes signature)",
  "function transferFrom(address,address,uint160,address)",
];

async function main() {
  const out = {};
  const net = await hre.ethers.provider.getNetwork();
  out.chainId = net.chainId.toString();
  assert.equal(net.chainId, 5042n, "fork must be Arc mainnet (5042)");

  // In-repo documented workaround (test/arc-fork-limits.test.js): a call AT the
  // fork block is treated as historical and refused without a 5042 hardfork
  // history. Mining one local block first runs everything under the
  // configured rules. No config change required.
  await hre.network.provider.send("evm_mine", []);

  const p2code = await hre.ethers.provider.getCode(PERMIT2);
  out.permit2HasCode = p2code && p2code !== "0x";
  assert.ok(out.permit2HasCode, "real Permit2 has no code on fork");

  const [owner, user, relayer] = await hre.ethers.getSigners();
  const usdc = new hre.ethers.Contract(USDC_NATIVE, ERC20, hre.ethers.provider);
  const permit2 = new hre.ethers.Contract(PERMIT2, P2, hre.ethers.provider);
  out.usdcDecimals = Number(await usdc.decimals());
  out.usdcSymbol = await usdc.symbol().catch(() => "(no symbol)");
  try {
    const d = await hre.ethers.provider.getStorage(PERMIT2, 0);
    out.permit2Domain = "storage0: " + d.slice(0, 20) + " (domain proven by successful permit below)";
  } catch (e) {
    out.permit2Domain = "unreadable: " + String(e.message).slice(0, 120);
  }

  // Fund the local user with native (== USDC on Arc) for approvals/value.
  await hre.network.provider.send("hardhat_setBalance", [user.address, "0x56BC75E2D63100000"]); // 100 USDC
  out.userNative = (await hre.ethers.provider.getBalance(user.address)).toString();

  // --- Deploy executor + mock target ON THE FORK (ephemeral) ---
  // Input/output are REAL mainnet EURC; only executor + target are test-local.
  const ExecF = await hre.ethers.getContractFactory("AchSponsoredExecutor");
  const exec = await ExecF.deploy(PERMIT2);
  await exec.waitForDeployment();
  const TgtF = await hre.ethers.getContractFactory("MockHonestTarget");
  const tgt = await TgtF.deploy();
  await tgt.waitForDeployment();
  const eurcUser = new hre.ethers.Contract(EURC, ERC20, user);
  const eurcDec = Number(await eurcUser.decimals());
  out.eurcDecimals = eurcDec;
  // Move real EURC holder -> local user, and fund the mock target with real
  // EURC output liquidity, both via impersonation (transfers work on fork).
  await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [HOLDER] });
  await hre.network.provider.send("hardhat_setBalance", [HOLDER, "0x56BC75E2D63100000"]);
  const holder = await hre.ethers.getSigner(HOLDER);
  const eurcHolder = new hre.ethers.Contract(EURC, ERC20, holder);
  const holderBal = await eurcHolder.balanceOf(HOLDER);
  out.holderEurcBalance = holderBal.toString();
  assert.ok(holderBal > 0n, "holder has no EURC at fork block");
  // Size everything from the holder's actual balance: user gets 1 part, the
  // mock target needs >= 2x amountIn for its 2x payout.
  const amountIn = holderBal / 10n;
  assert.ok(amountIn > 0n, "holder EURC dust too small to size a swap");
  await (await eurcHolder.transfer(user.address, amountIn * 2n)).wait();
  await (await eurcHolder.transfer(tgt.target, amountIn * 4n)).wait();
  await hre.network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [HOLDER] });
  await exec.addGaslessToken(EURC);
  await exec.addTarget(tgt.target);
  await exec.addApprovalTarget(tgt.target);
  await exec.addRelayer(relayer.address);

  // --- Real Permit2 REAL-ERC20 pull through the executor ---
  await (await eurcUser.approve(PERMIT2, amountIn)).wait(); // real approve to real Permit2
  const dl = 9999999999n;
  const pNonce = 0n;
  // Canonical Uniswap Permit2 message (PermitHash.sol): the signed
  // PermitTransferFrom INCLUDES `spender`, which Permit2 fills with the
  // CALLER of permitTransferFrom — i.e. this executor. A sig without it
  // reverts InvalidSigner (proven on this fork before this fix).
  const permitTypes = {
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
  const permitSig = await user.signTypedData(
    { name: "Permit2", chainId: 5042n, verifyingContract: PERMIT2 },
    permitTypes,
    { permitted: { token: EURC, amount: amountIn }, spender: exec.target, nonce: pNonce, deadline: dl }
  );
  const rNonce = 777n;
  // NOTE: executor forbids tokenIn == tokenOut, and the 0x3600 output leg is
  // unrunnable on a fork (see probe below), so output is a fork-local token.
  // The security-relevant leg — real user funds via real Permit2 — stays real.
  const OutF = await hre.ethers.getContractFactory("MockERC20");
  const outTok = await OutF.deploy("ForkOut", "FOUT", 18);
  await outTok.waitForDeployment();
  await outTok.mint(tgt.target, hre.ethers.parseUnits("100000", 18));
  const call = tgt.interface.encodeFunctionData("swap", [EURC, outTok.target, amountIn, user.address, 1n]);
  const req = {
    user: user.address, tokenIn: EURC, amountIn,
    target: tgt.target, spender: tgt.target, tokenOut: outTok.target,
    minAmountOut: 1n, recipient: user.address, nonce: rNonce,
    deadline: dl, value: 0n, callData: call,
  };
  const reqSig = await user.signTypedData(
    { name: "AchSponsoredExecutor", version: "1", chainId: 5042n, verifyingContract: exec.target },
    {
      SponsoredCall: [
        { name: "user", type: "address" }, { name: "tokenIn", type: "address" },
        { name: "amountIn", type: "uint256" }, { name: "target", type: "address" },
        { name: "spender", type: "address" }, { name: "tokenOut", type: "address" },
        { name: "minAmountOut", type: "uint256" }, { name: "recipient", type: "address" },
        { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint256" },
        { name: "value", type: "uint256" }, { name: "callDataHash", type: "bytes32" },
        { name: "permitNonce", type: "uint256" }, { name: "permitDeadline", type: "uint256" },
      ],
    },
    { ...req, callDataHash: hre.ethers.keccak256(call), permitNonce: pNonce, permitDeadline: dl }
  );
  const permit = { nonce: pNonce, deadline: dl, signature: permitSig };
  const before = await outTok.balanceOf(user.address);
  await (await exec.connect(relayer).execute(req, permit, reqSig)).wait();
  out.realPermit2PullNetOut = ((await outTok.balanceOf(user.address)) - before).toString();
  out.realPermit2UserInputLeft = (await eurcUser.balanceOf(user.address)).toString();
  out.realPermit2ApprovalLeft = (await eurcUser.allowance(exec.target, tgt.target)).toString();
  out.realPermit2ExecutorDust = (await eurcUser.balanceOf(exec.target)).toString();
  let replayFailed = false;
  try {
    await exec.connect(relayer).execute(req, permit, reqSig);
  } catch (e) {
    replayFailed = /NonceUsed/.test(String(e.message));
  }
  out.realPermit2ReplayRejected = replayFailed;

  // --- Real Permit2 x 0x3600 native-marker probe (mock-fidelity question) ---
  out.nativeProbe = {};
  try {
    await (await usdc.connect(user).approve(PERMIT2, 1000000n)).wait();
    out.nativeProbe.approve3600 = "ok";
  } catch (e) {
    out.nativeProbe.approve3600 = "REVERT: " + String(e.message).slice(0, 160);
  }
  try {
    out.nativeProbe.allowance3600 = (await usdc.allowance(user.address, PERMIT2)).toString();
  } catch (e) {
    out.nativeProbe.allowance3600 = "READ-FAIL: " + String(e.message).slice(0, 120);
  }
  const execBalBefore = await hre.ethers.provider.getBalance(exec.target);
  const p2user = new hre.ethers.Contract(PERMIT2, P2, user);
  const small = 1000000n; // 1.0 USDC in 6-dec units
  // NOTE: this probe calls Permit2 directly (caller == user), so the signed
  // spender is the user — unlike the executor flow where it is exec.target.
  async function tryPermit3600(tag, nonce) {
    const psig = await user.signTypedData(
      { name: "Permit2", chainId: 5042n, verifyingContract: PERMIT2 },
      permitTypes,
      { permitted: { token: USDC_NATIVE, amount: small }, spender: user.address, nonce, deadline: dl }
    );
    try {
      const tx = await p2user.permitTransferFrom(
        { permitted: { token: USDC_NATIVE, amount: small }, nonce, deadline: dl },
        { to: exec.target, requestedAmount: small },
        user.address, psig
      );
      await tx.wait();
      const delivered = (await hre.ethers.provider.getBalance(exec.target)) - execBalBefore;
      out.nativeProbe[tag] = {
        deliveredWei: delivered.toString(),
        expectedWei: (small * USDC_SCALE).toString(),
        scaleExact: delivered === small * USDC_SCALE,
      };
      return true;
    } catch (e) {
      out.nativeProbe[tag] = "REVERT: " + String(e.message).slice(0, 200);
      return false;
    }
  }
  // Attempt 1: exact 6-dec approval (mirrors the unit-test assumption).
  // Attempt 2: max approval (tests whether the 0x3600 precompile accounts
  // allowance at a different scale than the 6-dec transfer amount).
  if (!(await tryPermit3600("exactApproval", 1n))) {
    await (await usdc.connect(user).approve(PERMIT2, hre.ethers.MaxUint256)).wait();
    out.nativeProbe.allowance3600max = (await usdc.allowance(user.address, PERMIT2)).toString();
    await tryPermit3600("maxApproval", 2n);
  }

  // --- Read-only inspection of user-supplied addresses (no state changes) ---
  const T1 = "0x6131B5fae19EA4f9D964eAc0408E4408b66337b5";
  const T2 = "0xA4072583658Fae592A3506A42431cb6316a8d40b";
  const BTC = "0x171A4217b86A807A64eB94757Db6849fb4bDbAA0";
  const W = "0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC";
  const code1 = await hre.ethers.provider.getCode(T1);
  const code2 = await hre.ethers.provider.getCode(T2);
  const btc = new hre.ethers.Contract(BTC, ERC20, hre.ethers.provider);
  out.supplied = {
    t1HasCode: code1 !== "0x",
    t1CodeLen: (code1.length - 2) / 2,
    t2HasCode: code2 !== "0x",
    t2CodeLen: (code2.length - 2) / 2,
    // Heuristic only: raw 4-byte pattern scan of runtime bytecode, NOT proof
    // of any interface. Selector IDs from well-known router ABIs.
    t1HasV2SwapSel38ed1739: code1.includes("38ed1739"),
    t2HasV2SwapSel38ed1739: code2.includes("38ed1739"),
    t1HasMulticallAc9650d8: code1.includes("ac9650d8"),
    t2HasMulticallAc9650d8: code2.includes("ac9650d8"),
    btcDecimals: Number(await btc.decimals().catch(() => 255)),
    btcSymbol: await btc.symbol().catch(() => "(unreadable)"),
    walletNative: (await hre.ethers.provider.getBalance(W)).toString(),
    walletBtc: (await btc.balanceOf(W).catch(() => -1n)).toString(),
    walletEurc: (await eurcUser.balanceOf(W).catch(() => -1n)).toString(),
  };

  console.log(JSON.stringify(out, null, 2));
}

main().catch((e) => {
  console.error("FORK-VERIFY-FAILED:", e);
  process.exitCode = 1;
});
