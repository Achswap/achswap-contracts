/**
 * AchVirtualsBondingAdapter: deploy it and schedule it as AchRouteExecutor adapter 6.
 *
 *   Dry run (reads only):          npx hardhat run scripts/deploy-virtuals-adapter.js --network arcMainnet
 *   Rehearsal on a fork:           FORK_ARC=1 ARC_RPC_URL=… npx hardhat run scripts/deploy-virtuals-adapter.js
 *   Live (owner key, two txs):     LIVE=YES npx hardhat run scripts/deploy-virtuals-adapter.js --network arcMainnet
 *   After the two-day delay:       ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-virtuals-adapter.js --network arcMainnet
 *     (activateAdapter is not owner-only: any key can send it once the delay has passed)
 *
 * PRIVATE_KEY must be the executor owner's key for the schedule (0x5820…DC11). Preflight checks that
 * the Virtuals contracts on Arc are wired to each other as the adapter assumes (Bonding → FRouter →
 * FFactory, asset VIRTUAL) and that slot 6 is empty. The record goes to
 * deployments/arcMainnet-virtuals-adapter.json. Source verification:
 *   RECORD=deployments/arcMainnet-virtuals-adapter.json ETHERSCAN_API_KEY=<key> node scripts/verify-aggregator.js
 * The app (achswapv3-sponsored) lists the adapter in shared/deployment-config.js
 * (routeExecutor.adapters[6], 6 in adapterIds) since 2026-10-03; its router routes an adapter only
 * while it is active on chain with that implementation, so Virtuals routes start within a minute of
 * the activation, with no release.
 */

const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const { ethers } = hre;
const EXECUTOR = ethers.getAddress("0x1B844738455b8060D12839331b35893526E9d314");
const OWNER = ethers.getAddress("0x5820cdcEE868F395eB26fA9b00123f4b7530DC11");
const BONDING = ethers.getAddress("0xe026b7f0fac92f611495fc482c6493b9955ecafa");
const FROUTER = ethers.getAddress("0xb0cae8fe86ad8b852bf93825bb878ea5c5af1c89");
const FFACTORY = ethers.getAddress("0x7841c01489be445dc038201f8d5d21b6052a955e");
const VIRTUAL = ethers.getAddress("0x8c4252c87081c88c6ad57d6dd97e1cafebf842b7");
const ADAPTER_ID = 6;
const NAME = "AchVirtualsBondingAdapter";
const GAS_PRICE_CAP = 50_000_000_000n;
const RECORD = path.join(__dirname, "..", "deployments", "arcMainnet-virtuals-adapter.json");

const EXECUTOR_ABI = [
  "function owner() view returns (address)",
  "function adapters(uint16) view returns (address implementation, bool active)",
  "function scheduleAdapter(uint16 id, address implementation)",
  "function activateAdapter(uint16 id)",
  "function pendingAdapters(uint16) view returns (address implementation, uint48 validAt)",
];
const jsonable = (value) => JSON.parse(JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v)));

async function runtimeMatches(address) {
  const fqn = (await hre.artifacts.getAllFullyQualifiedNames()).find((n) => n.endsWith(`:${NAME}`));
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  const [source] = fqn.split(":");
  const evm = buildInfo.output.contracts[source][NAME].evm;
  const expected = Buffer.from(evm.deployedBytecode.object, "hex");
  const actual = Buffer.from((await ethers.provider.getCode(address)).slice(2), "hex");
  if (expected.length !== actual.length) return { ok: false, fqn };
  for (const refs of Object.values(evm.deployedBytecode.immutableReferences || {})) {
    for (const { start, length } of refs) actual.fill(0, start, start + length);
  }
  return { ok: expected.equals(actual), fqn, solc: buildInfo.solcLongVersion };
}

async function preflight({ scheduling }) {
  const provider = ethers.provider;
  if ((await provider.getNetwork()).chainId !== 5042n) throw new Error("expected Arc mainnet (5042) or an Arc fork");
  for (const [label, address] of [["Bonding", BONDING], ["FRouter", FROUTER], ["FFactory", FFACTORY], ["VIRTUAL", VIRTUAL], ["executor", EXECUTOR]]) {
    if ((await provider.getCode(address)) === "0x") throw new Error(`${label} ${address} has no code`);
  }
  const read = (address, sig) => new ethers.Contract(address, [sig], provider);
  const bondingRouter = await read(BONDING, "function router() view returns (address)").router();
  const bondingFactory = await read(BONDING, "function factory() view returns (address)").factory();
  const routerFactory = await read(FROUTER, "function factory() view returns (address)").factory();
  const routerAsset = await read(FROUTER, "function assetToken() view returns (address)").assetToken();
  const factoryRouter = await read(FFACTORY, "function router() view returns (address)").router();
  if (bondingRouter !== FROUTER || factoryRouter !== FROUTER) throw new Error(`router mismatch: Bonding ${bondingRouter}, FFactory ${factoryRouter}`);
  if (bondingFactory !== FFACTORY || routerFactory !== FFACTORY) throw new Error(`factory mismatch: Bonding ${bondingFactory}, FRouter ${routerFactory}`);
  if (routerAsset !== VIRTUAL) throw new Error(`asset mismatch: FRouter ${routerAsset}`);
  const executor = new ethers.Contract(EXECUTOR, EXECUTOR_ABI, provider);
  // Scheduling needs the owner; activation does not (it may come after ownership moved to the Safe).
  if (scheduling && (await executor.owner()) !== OWNER) throw new Error("executor owner changed: review before scheduling");
  const price = (await provider.getFeeData()).gasPrice ?? 0n;
  if (price > GAS_PRICE_CAP) throw new Error(`gas price ${price} above the cap`);
  console.log(`preflight ok: Bonding -> FRouter -> FFactory wired, asset VIRTUAL; gas price ${ethers.formatUnits(price, "gwei")} gwei`);
  return executor;
}

async function main() {
  const live = process.env.LIVE === "YES";
  const activate = process.env.ACTIVATE === "YES";
  const isFork = hre.network.name === "hardhat";
  let [signer] = await ethers.getSigners();
  if (isFork) {
    await hre.network.provider.send("evm_mine", []);
    await hre.network.provider.send("hardhat_impersonateAccount", [OWNER]);
    await hre.network.provider.send("hardhat_setBalance", [OWNER, "0x3635C9ADC5DEA00000"]);
    signer = await ethers.getSigner(OWNER);
  }
  if (!signer) throw new Error("no signer (PRIVATE_KEY)");
  const executor = (await preflight({ scheduling: !activate })).connect(signer);
  const [current, active] = await executor.adapters(ADAPTER_ID);
  const record = fs.existsSync(RECORD) && !isFork ? JSON.parse(fs.readFileSync(RECORD, "utf8")) : null;

  if (activate) {
    const address = record?.contract?.address;
    if (!address) throw new Error(`no deployment record at ${RECORD}`);
    if (current === address && active) { console.log(`adapter ${ADAPTER_ID} is already active: ${address}`); return; }
    if (!live) { console.log(`DRY RUN: would activate adapter ${ADAPTER_ID} (${address}). Set LIVE=YES.`); return; }
    const receipt = await (await executor.activateAdapter(ADAPTER_ID)).wait();
    record.activation = { transactionHash: receipt.hash, blockNumber: receipt.blockNumber };
    fs.writeFileSync(RECORD, JSON.stringify(jsonable(record), null, 2) + "\n");
    console.log(`adapter ${ADAPTER_ID} active (tx ${receipt.hash}). The app lists ${address} as adapter 6: its router routes Virtuals within a minute.`);
    return;
  }

  if (current !== ethers.ZeroAddress) throw new Error(`adapter slot ${ADAPTER_ID} is taken by ${current}: slots are never reused`);
  if (!isFork && signer.address !== OWNER) throw new Error(`signer ${signer.address} is not the executor owner ${OWNER}`);
  const factory = await ethers.getContractFactory(NAME, signer);
  const args = [EXECUTOR, BONDING, FROUTER, FFACTORY, VIRTUAL];
  const gas = await ethers.provider.estimateGas({ ...(await factory.getDeployTransaction(...args)), from: signer.address });
  console.log(`deploy estimate ${gas} gas; signer ${signer.address} holds ${ethers.formatUnits(await ethers.provider.getBalance(signer.address), 18)} USDC`);
  if (!live && !isFork) { console.log("DRY RUN: set LIVE=YES to deploy and schedule. Nothing sent."); return; }

  const contract = await factory.deploy(...args);
  await contract.waitForDeployment();
  const receipt = await contract.deploymentTransaction().wait();
  const check = await runtimeMatches(contract.target);
  if (!check.ok) throw new Error("runtime bytecode differs from the artifact");
  console.log(`${NAME} -> ${contract.target} (tx ${receipt.hash}, gas ${receipt.gasUsed})`);
  const scheduled = await (await executor.scheduleAdapter(ADAPTER_ID, contract.target)).wait();
  const pending = await executor.pendingAdapters(ADAPTER_ID).catch(() => null);
  const out = {
    schemaVersion: 1,
    release: "virtuals-adapter-v1",
    chainId: 5042,
    executor: EXECUTOR,
    adapterId: ADAPTER_ID,
    virtuals: { bonding: BONDING, fRouter: FROUTER, fFactory: FFACTORY, asset: VIRTUAL },
    contract: {
      contractName: NAME, fullyQualifiedName: check.fqn, address: contract.target, args,
      transactionHash: receipt.hash, blockNumber: receipt.blockNumber, gasUsed: receipt.gasUsed,
      runtimeCodeHash: ethers.keccak256(await ethers.provider.getCode(contract.target)), runtimeMatchesArtifact: true, solcLongVersion: check.solc,
    },
    schedule: { transactionHash: scheduled.hash, blockNumber: scheduled.blockNumber, validAt: pending?.validAt ?? null },
  };
  if (!isFork) fs.writeFileSync(RECORD, JSON.stringify(jsonable(out), null, 2) + "\n");
  console.log(`scheduled as adapter ${ADAPTER_ID} (tx ${scheduled.hash}); activate after ${pending?.validAt ? new Date(Number(pending.validAt) * 1000).toISOString() : "two days"} with ACTIVATE=YES LIVE=YES`);
  if (!isFork) console.log("verify the source: RECORD=deployments/arcMainnet-virtuals-adapter.json ETHERSCAN_API_KEY=<key> node scripts/verify-aggregator.js");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
