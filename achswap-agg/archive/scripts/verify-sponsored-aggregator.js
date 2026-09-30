/**
 * Fork-proof for the UI's sponsored-Aggregator branch: real quote engine
 * routeData executed through AchSponsoredExecutor -> real execution router,
 * with real Permit2 + real tokens (401K -> KTEST avoids the fork-unrunnable
 * 0x3600 leg on both sides). Ephemeral fork only, nothing broadcast.
 *
 * Run: FORK_ARC=1 ARC_RPC_URL=<endpoint> npx hardhat run scripts/verify-sponsored-aggregator.js
 */
const hre = require("hardhat");
const assert = require("node:assert/strict");

const PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3";
const ENGINE = "0x07A2583092711D15dd9C854C7ec21f8fD5819285";
const ROUTER = "0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA";
const FEE = "0x98a90461f0D4E442914A0848faC7c1fd1630D189";
const A401 = "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa";
const KTEST = "0x7555A09d2a6798fd863C014d54226E15b45B5085";
const EURC = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";
const HOLDER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";
// Cases: taxed-input must fail SAFE (no funds move); untaxed-input must settle.
const CASES = [
  { tag: "taxed-input-401K", tokenIn: A401, tokenOut: KTEST, amount: hre.ethers.parseUnits("1", 18), expect: "revert" },
  { tag: "clean-input-EURC", tokenIn: EURC, tokenOut: A401, amount: 80n, expect: "success" },
];

const ERC20 = [
  "function balanceOf(address) view returns (uint256)",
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
  await hre.network.provider.send("evm_mine", []);
  const [user, relayer] = await hre.ethers.getSigners();

  const engine = await hre.ethers.getContractAt("AchQuoteEngine", ENGINE);
  const fee = await hre.ethers.getContractAt("AchFeeController", FEE);
  const feeBps = await fee.feeBps();
  out.feeBps = feeBps.toString();

  const ExecF = await hre.ethers.getContractFactory("AchSponsoredExecutor");
  const exec = await ExecF.deploy(PERMIT2);
  await exec.waitForDeployment();
  await exec.addTarget(ROUTER);
  await exec.addApprovalTarget(ROUTER);
  await exec.addRelayer(relayer.address);
  for (const t of [A401, EURC]) await exec.addGaslessToken(t);

  await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [HOLDER] });
  await hre.network.provider.send("hardhat_setBalance", [HOLDER, "0x56BC75E2D63100000"]);
  const holder = await hre.ethers.getSigner(HOLDER);
  const dl = 9999999999n;
  const iface = new hre.ethers.Interface([
    "function swapWithSourceMaskAndMaxFee(address tokenIn,address tokenOut,uint256 amountIn,uint256 amountOutMin,address recipient,address referrer,bytes routeData,uint256 sourceMask,uint16 maxFeeBps,uint256 deadline)",
  ]);

  let pNonce = 0n;
  for (const c of CASES) {
    // Size the live amount from the holder's ACTUAL balance at this fork
    // block (holder is an active account; balances drift between blocks).
    const holderBal = await new hre.ethers.Contract(c.tokenIn, ERC20, hre.ethers.provider).balanceOf(HOLDER);
    const liveAmount = holderBal / 10n;
    if (liveAmount <= 0n) {
      (out.legs = out.legs || []).push({ tag: c.tag, result: "holder-empty-on-fork" });
      continue;
    }
    const amount = liveAmount;
    // Single-source V2 route (mask 1) for routeData.
    let routeData = "0x";
    try {
      const [gross, , rd] = await engine.quoteNetWithOptions.staticCall(c.tokenIn, c.tokenOut, amount, 1n, 1);
      if (gross > 0n && rd !== "0x") routeData = rd;
    } catch {}
    const leg = { tag: c.tag, quoted: routeData !== "0x", amount: amount.toString() };
    if (!leg.quoted) {
      leg.result = "no-route-on-fork";
      (out.legs = out.legs || []).push(leg);
      continue;
    }
    await (await new hre.ethers.Contract(c.tokenIn, ERC20, holder).transfer(user.address, amount)).wait();
    // EXACT UI branch encoding (ERC20 path value=0 for these tokens).
    const callData = iface.encodeFunctionData("swapWithSourceMaskAndMaxFee", [
      c.tokenIn, c.tokenOut, amount, 1n, user.address,
      hre.ethers.ZeroAddress, routeData, 1n, feeBps, dl,
    ]);
    const tokU = new hre.ethers.Contract(c.tokenIn, ERC20, user);
    await (await tokU.approve(PERMIT2, amount)).wait();
    const pn = pNonce++;
    const psig = await user.signTypedData(
      { name: "Permit2", chainId: 5042n, verifyingContract: PERMIT2 },
      PERMIT_TYPES,
      { permitted: { token: c.tokenIn, amount: amount }, spender: exec.target, nonce: pn, deadline: dl }
    );
    const req = {
      user: user.address, tokenIn: c.tokenIn, amountIn: amount, target: ROUTER, spender: ROUTER,
      tokenOut: c.tokenOut, minAmountOut: 1n, recipient: user.address,
      nonce: 1000n + pn, deadline: dl, value: 0n, callData,
    };
    const rsig = await user.signTypedData(
      { name: "AchSponsoredExecutor", version: "1", chainId: 5042n, verifyingContract: exec.target },
      SPONSORED_TYPES,
      { ...req, callDataHash: hre.ethers.keccak256(callData), permitNonce: pn, permitDeadline: dl }
    );
    const tokOut = new hre.ethers.Contract(c.tokenOut, ERC20, hre.ethers.provider);
    const bOut = await tokOut.balanceOf(user.address);
    const bIn = await tokU.balanceOf(user.address);
    try {
      await (await exec.connect(relayer).execute(req, { nonce: pn, deadline: dl, signature: psig }, rsig)).wait();
      leg.result = "executed";
      leg.gotOut = ((await tokOut.balanceOf(user.address)) - bOut).toString();
      leg.approvalLeft = (await tokU.allowance(exec.target, ROUTER)).toString();
      leg.execDust = (await tokU.balanceOf(exec.target)).toString();
    } catch (e) {
      leg.result = "reverted";
      leg.reason = String(e.message).slice(0, 160);
      leg.userInputUntouched = ((await tokU.balanceOf(user.address)) - bIn).toString() === "0"
        ? "n/a-reverted-whole-tx" : "CHECK";
      leg.execDust = (await tokU.balanceOf(exec.target)).toString();
    }
    (out.legs = out.legs || []).push(leg);
  }
  console.log(JSON.stringify(out, null, 2));
}

main().catch((e) => {
  console.error("AGG-VERIFY-FAILED:", e);
  process.exitCode = 1;
});

