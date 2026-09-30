const hre = require("hardhat");

async function main() {
  const engine = await hre.ethers.getContractAt(
    "AchQuoteEngine",
    "0x07A2583092711D15dd9C854C7ec21f8fD5819285",
  );
  const NATIVE = hre.ethers.ZeroAddress;
  const amt = hre.ethers.parseEther(process.env.PROBE_AMOUNT || "0.01");
  const toks = [
    ["401K", "0xe60E2Bcd092b78092A4a4010DE1ccAadf5C03CCa"],
    ["pUSDC", "0x30B55a16093F6c75a2D998D226EF6CEEdc08344E"],
    ["KTEST", "0x7555A09d2a6798fd863C014d54226E15b45B5085"],
    ["EURC", "0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1"],
  ];
  for (const [s, t] of toks) {
    try {
      const [out, rd] = await engine.quoteWithOptions.staticCall(NATIVE, t, amt, 2048n, 1);
      console.log(`${s} out=${out.toString()} routeBytes=${(rd.length - 2) / 2}`);
    } catch (e) {
      console.log(`${s} REVERT ${(e.shortMessage || e.message).slice(0, 80)}`);
    }
  }
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
