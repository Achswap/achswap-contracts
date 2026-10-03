// Arc mainnet fork: AchVirtualsBondingAdapter against the live Virtuals contracts and the live
// AchRouteExecutor. Runs only with FORK_ARC=1 and ARC_RPC_URL (an Arc mainnet RPC):
//   FORK_ARC=1 ARC_RPC_URL=https://rpc.mainnet.arc.io npx hardhat test test/virtuals-fork.test.js
// Nothing is sent to the real chain: the fork impersonates the executor's owner to schedule and
// activate the adapter (after the two-day delay, skipped on the fork) and funds a test wallet
// with VIRTUAL from the VIRTUAL/USDC Uniswap V2 pair.
const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");

const FORK = process.env.FORK_ARC === "1";
const abi = ethers.AbiCoder.defaultAbiCoder();
const ZERO = ethers.ZeroAddress;
const BRANCH = "tuple(uint256 amountIn,tuple(uint16 adapterId,address tokenOut,bytes data)[] steps)[]";
const E18 = 10n ** 18n;

const EXECUTOR = "0x1B844738455b8060D12839331b35893526E9d314";
const OWNER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";
const BONDING = "0xe026b7f0fac92f611495fc482c6493b9955ecafa";
const FROUTER = "0xb0cae8fe86ad8b852bf93825bb878ea5c5af1c89";
const FFACTORY = "0x7841c01489be445dc038201f8d5d21b6052a955e";
const VIRTUAL = "0x8c4252c87081c88c6ad57d6dd97e1cafebf842b7";
const VIRTUAL_USDC_V2 = "0x174bedc31936e3b0fe3e810e6e04ccda3189a6a9";
// Virtuals launches on Arc, tried in order: the first that trades without an anti-sniper tax.
const LAUNCHES = [
  "0xdc65c3a4642984d81529daea207821d8fc22eefa", // PAD
  "0xab8c8edec24d561b15a4f473265f6a6cdec4e5c8", // SARCASM
  "0x9b49f7c081bd5647ce4a081b336cd28e1661a8bd", // PARC
];
const ADAPTER_ID = 6;
const ERC20_ABI = ["function balanceOf(address) view returns (uint256)", "function transfer(address, uint256) returns (bool)", "function approve(address, uint256) returns (bool)"];

const PAIR_ABI = ["function getReserves() view returns (uint256, uint256)", "function kLast() view returns (uint256)", "function assetBalance() view returns (uint256)"];
const FACTORY_ABI = ["function getPair(address, address) view returns (address)", "function buyTax() view returns (uint256)", "function sellTax() view returns (uint256)"];
const ROUTER_ABI = ["function hasAntiSniperTax(address) view returns (bool)"];
const EXECUTOR_ABI = [
  "function scheduleAdapter(uint16 id, address implementation)",
  "function activateAdapter(uint16 id)",
  "function adapters(uint16) view returns (address implementation, bool active)",
  "function feeConfig() view returns (address protocolFeeRecipient, uint16 protocolFeeBps, uint64 version)",
  "function execute((address tokenIn,address tokenOut,address recipient,uint256 amountIn,uint256 minNetAmountOut,uint256 deadline,uint64 feeConfigVersion) request,(address recipient,uint16 bps) partner,bytes route) payable returns (uint256 netAmountOut)",
];

async function impersonate(address) {
  await network.provider.send("hardhat_impersonateAccount", [address]);
  await network.provider.send("hardhat_setBalance", [address, "0x3635C9ADC5DEA00000"]);
  return ethers.getSigner(address);
}

(FORK ? describe : describe.skip)("AchVirtualsBondingAdapter on an Arc mainnet fork", function () {
  this.timeout(600_000);

  it("buys a live launch token with VIRTUAL and sells it back through the live executor, exactly as the curve says", async function () {
    // One block past the fork point: Hardhat cannot execute at the forked block itself on Arc's chain id.
    await network.provider.send("evm_mine", []);
    const [user] = await ethers.getSigners();
    const factory = new ethers.Contract(FFACTORY, FACTORY_ABI, ethers.provider);
    const router = new ethers.Contract(FROUTER, ROUTER_ABI, ethers.provider);
    let token = null;
    let pairAddress = null;
    for (const candidate of LAUNCHES) {
      const pair = await factory.getPair(candidate, VIRTUAL);
      if (pair !== ZERO && !(await router.hasAntiSniperTax(pair))) { token = candidate; pairAddress = pair; break; }
    }
    assert.ok(token, "no live launch without an anti-sniper tax to test with");

    const adapter = await (await ethers.getContractFactory("AchVirtualsBondingAdapter"))
      .deploy(EXECUTOR, BONDING, FROUTER, FFACTORY, VIRTUAL);
    await adapter.waitForDeployment();
    const owner = await impersonate(OWNER);
    const executor = new ethers.Contract(EXECUTOR, EXECUTOR_ABI, owner);
    await executor.scheduleAdapter(ADAPTER_ID, adapter.target);
    await network.provider.send("evm_increaseTime", [2 * 86_400 + 1]);
    await network.provider.send("evm_mine", []);
    await executor.activateAdapter(ADAPTER_ID);
    const [implementation, active] = await executor.adapters(ADAPTER_ID);
    assert.equal(implementation, adapter.target);
    assert.equal(active, true);

    const virtual = new ethers.Contract(VIRTUAL, ERC20_ABI, user);
    const launch = new ethers.Contract(token, ERC20_ABI, user);
    const funder = await impersonate(VIRTUAL_USDC_V2);
    await virtual.connect(funder).transfer(user.address, 50n * E18);
    await virtual.connect(user).approve(EXECUTOR, ethers.MaxUint256);
    const { protocolFeeBps, version } = await executor.feeConfig();

    // Buy: the input less the 1% tax goes into the curve; out = reserveA - k / (reserveB + amount).
    const pair = new ethers.Contract(pairAddress, PAIR_ABI, ethers.provider);
    const [reserveA, reserveB] = await pair.getReserves();
    const k = await pair.kLast();
    const buyTax = await factory.buyTax();
    const amountIn = 10n * E18;
    const amount = amountIn - (buyTax * amountIn) / 100n;
    const grossBuy = reserveA - k / (reserveB + amount);
    const netBuy = grossBuy - (grossBuy * BigInt(protocolFeeBps)) / 10000n;
    const buyRoute = abi.encode(["uint8", BRANCH], [1, [[amountIn, [[ADAPTER_ID, token, abi.encode(["address"], [BONDING])]]]]]);
    const deadline = BigInt((await ethers.provider.getBlock("latest")).timestamp + 600);
    await executor.connect(user).execute([VIRTUAL, token, user.address, amountIn, netBuy, deadline, version], [ZERO, 0], buyRoute);
    assert.equal(await launch.balanceOf(user.address), netBuy, "the buy paid exactly the curve's output less the protocol fee");

    // Sell it back: out = reserveB - k / (reserveA + amountIn), less the 1% sell tax.
    const [reserveA2, reserveB2] = await pair.getReserves();
    const sellTax = await factory.sellTax();
    const assetBefore = await pair.assetBalance();
    const sellIn = netBuy;
    const grossCurve = reserveB2 - k / (reserveA2 + sellIn);
    assert.ok(grossCurve <= assetBefore, "a sell is paid from the asset really deposited");
    const grossSell = grossCurve - (sellTax * grossCurve) / 100n;
    const netSell = grossSell - (grossSell * BigInt(protocolFeeBps)) / 10000n;
    await launch.connect(user).approve(EXECUTOR, ethers.MaxUint256);
    const virtualBefore = await virtual.balanceOf(user.address);
    const sellRoute = abi.encode(["uint8", BRANCH], [1, [[sellIn, [[ADAPTER_ID, VIRTUAL, abi.encode(["address"], [BONDING])]]]]]);
    await executor.connect(user).execute([token, VIRTUAL, user.address, sellIn, netSell, deadline + 600n, version], [ZERO, 0], sellRoute);
    assert.equal((await virtual.balanceOf(user.address)) - virtualBefore, netSell, "the sell paid exactly the curve's output less both taxes");
    for (const t of [virtual, launch]) {
      assert.equal(await t.balanceOf(adapter.target), 0n);
      assert.equal(await t.balanceOf(EXECUTOR), 0n);
    }
  });
});
