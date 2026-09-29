/**
 * Live experiments that pin down how Arc's native/ERC-20 USDC duality interacts
 * with a Uniswap-V2-style pair. Deploys a *scratch* factory + scratch token on the
 * network and never touches production pairs.
 *
 *   ARC_RPC_URL=https://rpc.mainnet.arc.io \
 *   FACTORY_ARTIFACT=AchSwapV2Factory OUT=reports/arc-experiments-baseline.json \
 *   npx hardhat run scripts/security-review/arc-dual-interface-experiments.js --network arcMainnet
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");
const { ethers } = hre;

const USDC = "0x3600000000000000000000000000000000000000";
const SCALE = 10n ** 12n;
const FACTORY_ARTIFACT = process.env.FACTORY_ARTIFACT || "AchSwapV2Factory";
const OUT = path.resolve(__dirname, "..", "..", process.env.OUT || "reports/arc-experiments.json");
const log = { factoryArtifact: FACTORY_ARTIFACT, steps: [] };
const ser = (d) => JSON.parse(JSON.stringify(d, (_, v) => (typeof v === "bigint" ? v.toString() : v)));
const step = (name, data) => { const s = ser(data); console.log(`\n# ${name}`, JSON.stringify(s)); log.steps.push({ name, ...s }); };

async function tryCall(fn) {
  try { return { ok: true, value: await fn() }; } catch (e) { return { ok: false, error: (e.shortMessage || e.message || "").slice(0, 160) }; }
}

async function main() {
  const [me] = await ethers.getSigners();
  const p = ethers.provider;
  const usdc = new ethers.Contract(USDC, ["function balanceOf(address) view returns(uint256)", "function transfer(address,uint256) returns(bool)"], me);
  const erc20 = await ethers.getContractFactory("contracts/v2-core/test/ERC20.sol:ERC20");
  const forceSend = await ethers.getContractFactory("ArcForceSend");
  const view = async (pair) => {
    const [r0, r1] = await pair.getReserves();
    const a = await pair.getAddress();
    return { reserve0: r0, reserve1: r1, nativeBal: await p.getBalance(a), usdcBalanceOf: await usdc.balanceOf(a) };
  };

  const Factory = await ethers.getContractFactory(FACTORY_ARTIFACT);
  const factory = await Factory.deploy(me.address); await factory.waitForDeployment();
  log.factory = await factory.getAddress();
  log.factoryDeployTx = factory.deploymentTransaction().hash;
  const tt = await erc20.deploy(ethers.parseUnits("1000000", 18)); await tt.waitForDeployment();
  log.token = await tt.getAddress();
  step("deploy", { factory: log.factory, factoryTx: log.factoryDeployTx, token: log.token });

  const pairAbi = [
    "function token0() view returns(address)", "function token1() view returns(address)",
    "function getReserves() view returns(uint112,uint112,uint32)", "function mint(address) returns(uint)",
    "function burn(address) returns(uint,uint)", "function swap(uint,uint,address,bytes)",
    "function skim(address)", "function sync()", "function totalSupply() view returns(uint)",
    "function transfer(address,uint) returns(bool)"];
  const createPair = async (tokenB) => {
    await (await factory.createPair(USDC, tokenB)).wait();
    return new ethers.Contract(await factory.getPair(USDC, tokenB), pairAbi, me);
  };

  // ---- pair A: seeded with 0.02 USDC / 10 TT ----
  const pair = await createPair(log.token);
  const pairAddr = await pair.getAddress();
  const usdcIs0 = (await pair.token0()).toLowerCase() === USDC.toLowerCase();
  await (await usdc.transfer(pairAddr, 20000n)).wait();
  await (await tt.transfer(pairAddr, ethers.parseUnits("10", 18))).wait();
  await (await pair.mint(me.address)).wait();
  step("A0 seeded pair", { pair: pairAddr, usdcIs0, ...(await view(pair)) });

  // ---- E1: plain native send to a deployed (non-payable) pair ----
  const e1 = await tryCall(() => p.estimateGas({ from: me.address, to: pairAddr, value: SCALE }));
  step("E1 plain native send to deployed pair", { succeeds: e1.ok, error: e1.error });

  // ---- E2: SELFDESTRUCT force-send of 1000 USDC-units of native value ----
  const before = await view(pair);
  const fsc = await forceSend.deploy(pairAddr, { value: 1000n * SCALE }); await fsc.waitForDeployment();
  step("E2 selfdestruct force-send 0.001 USDC", { before, after: await view(pair), forceSendTx: fsc.deploymentTransaction().hash });

  // ---- E3: dust below 1e12 wei is invisible to balanceOf ----
  const d1 = await forceSend.deploy(pairAddr, { value: 600000000000n }); await d1.waitForDeployment();
  const afterDust1 = await view(pair);
  const d2 = await forceSend.deploy(pairAddr, { value: 600000000000n }); await d2.waitForDeployment();
  step("E3 sub-unit dust (0.6e12 wei twice)", { afterDust1, afterDust2: await view(pair) });

  // ---- E4: who can claim the excess? skim vs swap vs sync ----
  const stranger = ethers.Wallet.createRandom().address;
  const gain0 = await usdc.balanceOf(stranger);
  await (await pair.skim(stranger)).wait();
  step("E4a skim() pays the excess to an arbitrary recipient", { recipientUsdcGain: (await usdc.balanceOf(stranger)) - gain0, after: await view(pair) });

  const fs2 = await forceSend.deploy(pairAddr, { value: 1000n * SCALE }); await fs2.waitForDeployment();
  const v = await view(pair);
  const rU = usdcIs0 ? v.reserve0 : v.reserve1, rT = usdcIs0 ? v.reserve1 : v.reserve0;
  const amountIn = v.usdcBalanceOf - rU;
  const out = (amountIn * 997n * rT) / (rU * 1000n + amountIn * 997n);
  const tokBefore = await tt.balanceOf(stranger);
  await (await pair.swap(usdcIs0 ? 0n : out, usdcIs0 ? out : 0n, stranger, "0x")).wait();
  step("E4b swap() captures the same excess with skim not involved", { excessUsdcUnits: amountIn, tokenOut: out, tokenGained: (await tt.balanceOf(stranger)) - tokBefore, after: await view(pair) });

  const fs3 = await forceSend.deploy(pairAddr, { value: 500n * SCALE }); await fs3.waitForDeployment();
  await (await pair.sync()).wait();
  step("E4c sync() absorbs the excess into reserves", await view(pair));

  // ---- E5: zero-excess skim (0x3600 transfer of 0) ----
  const z = await tryCall(async () => (await pair.skim(stranger)).wait());
  step("E5 skim with zero excess", { succeeds: z.ok, error: z.error });

  // ---- E6: pre-creation funding of a predicted pair address ----
  const tt2 = await erc20.deploy(ethers.parseUnits("1000000", 18)); await tt2.waitForDeployment();
  const tt2a = await tt2.getAddress();
  const [t0, t1] = USDC.toLowerCase() < tt2a.toLowerCase() ? [USDC, tt2a] : [tt2a, USDC];
  const initHash = ethers.keccak256((await hre.artifacts.readArtifact("AchSwapV2Pair")).bytecode);
  const predicted = ethers.getCreate2Address(log.factory, ethers.keccak256(ethers.solidityPacked(["address", "address"], [t0, t1])), initHash);
  const pre = await tryCall(() => p.estimateGas({ from: me.address, to: predicted, value: 700n * SCALE }));
  if (pre.ok) await (await me.sendTransaction({ to: predicted, value: 700n * SCALE })).wait();
  const pair2 = await createPair(tt2a);
  step("E6 native send to a not-yet-created pair address", { predicted, sendAllowed: pre.ok, pairAtPredicted: (await pair2.getAddress()).toLowerCase() === predicted.toLowerCase(), afterCreate: await view(pair2) });
  await (await tt2.transfer(await pair2.getAddress(), ethers.parseUnits("5", 18))).wait();
  const mintTry = await tryCall(async () => (await pair2.mint(me.address)).wait());
  step("E6b first mint credits the pre-funded native USDC to the minter", { mintOk: mintTry.ok, error: mintTry.error, after: await view(pair2), lp: await pair2.totalSupply() });

  step("final deployer", { native: await p.getBalance(me.address) });
  fs.mkdirSync(path.dirname(OUT), { recursive: true });
  fs.writeFileSync(OUT, JSON.stringify(log, null, 2));
  console.log("\nwrote", OUT);
}
main().catch((e) => {
  console.error(e);
  try { fs.mkdirSync(path.dirname(OUT), { recursive: true }); fs.writeFileSync(OUT + ".partial", JSON.stringify(log, null, 2)); } catch {}
  process.exitCode = 1;
});
