const assert = require("node:assert/strict");
const { ethers, network } = require("hardhat");

/**
 * Why there is no fork test for anything that touches USDC.
 *
 * The obvious way to prove AchMultiHopRouter really routes EURC to 401K would be to
 * fork Arc and run it against the deployed adapters and the real pools. Arc serves
 * historical state, so that ought to work. It does not, and the reason is worth
 * recording rather than rediscovering:
 *
 *   EURC, an ordinary ERC20   transfers on a fork
 *   USDC at 0x3600            reverts with `invalid opcode`
 *
 * The 0x3600 contract is where Arc's native currency and its 6-decimal ERC20 interface
 * meet, and its bytecode uses an instruction no standard EVM implements. Copying its
 * code to a local chain copies something unrunnable. USDC is the hub of essentially
 * every route here, so forking cannot cover the aggregator at all — a fork run does not
 * fail with "no liquidity", it fails inside the token.
 *
 * That is what leaves the coverage where it is:
 *
 *   - unit tests deploy the real AchExecutionRouter, AchQuoteEngine, AchFeeController
 *     and AchVault, and mock only the adapters, because a local chain has no Uniswap;
 *   - anything beyond that has to be a small real transaction on Arc.
 *
 * These assertions exist so the day Arc changes that — or the day someone adds a fork
 * test and cannot understand why it reverts — the answer is already written down.
 * Skipped unless FORK_ARC=1:  FORK_ARC=1 npx hardhat test test/arc-fork-limits.test.js
 */

const USDC = "0x3600000000000000000000000000000000000000";
const EURC = "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1";
const HOLDER = "0x5820cdcEE868F395eB26fA9b00123f4b7530DC11";

const ERC20_ABI = [
  "function balanceOf(address) view returns (uint256)",
  "function transfer(address,uint256) returns (bool)",
];

const forked = process.env.FORK_ARC === "1";

(forked ? describe : describe.skip)("what a fork of Arc can and cannot run", function () {
  this.timeout(300000);

  let holder, other;

  before(async function () {
    await network.provider.request({ method: "hardhat_impersonateAccount", params: [HOLDER] });
    await network.provider.request({
      method: "hardhat_setBalance",
      params: [HOLDER, "0x" + ethers.parseEther("1000").toString(16)],
    });
    holder = await ethers.getSigner(HOLDER);
    [other] = await ethers.getSigners();

    // Mine one local block first. Hardhat treats a call at the fork block itself as
    // historical and refuses it without a hardfork history for chain 5042, which it
    // has none of; a block above the fork point runs under the configured rules.
    await network.provider.send("evm_mine", []);
  });

  after(async function () {
    await network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [HOLDER] });
  });

  it("really is a fork: the deployed aggregator's code is here", async function () {
    const router = "0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA";
    assert.notEqual(await ethers.provider.getCode(router), "0x");
  });

  it("runs an ordinary Arc ERC20 — the control", async function () {
    const eurc = new ethers.Contract(EURC, ERC20_ABI, holder);
    assert.ok((await eurc.balanceOf(HOLDER)) > 0n, "the impersonated account has no EURC");
    await (await eurc.transfer(other.address, 1n)).wait();
  });

  it("cannot run 0x3600 USDC, which is why the aggregator cannot be fork-tested", async function () {
    const usdc = new ethers.Contract(USDC, ERC20_ABI, holder);
    let failed = false;
    try {
      await (await usdc.transfer(other.address, 1n)).wait();
    } catch (error) {
      failed = true;
      assert.match(
        String(error.shortMessage ?? error.message),
        /invalid opcode/,
        "USDC failed on a fork for a different reason than the one documented here",
      );
    }
    assert.ok(failed, "0x3600 now runs on a fork — fork coverage of the aggregator is possible again");
  });
});
