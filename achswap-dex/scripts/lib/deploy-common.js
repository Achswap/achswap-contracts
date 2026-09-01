const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");
const hre = require("hardhat");

const DEPLOYMENT_SCHEMA_VERSION = 1;

/// Uniswap's Arc deployment points every router at UnsupportedProtocol as
/// WETH9, which reverts on any call. The AchSwap forks use the same address so
/// that no native-ETH router path can be taken by mistake; Arc native USDC is
/// handled entirely in the aggregator's adapter layer.
const UNSUPPORTED_WETH = "0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f";

function addressEnv(name, fallback) {
  const value = process.env[name] || fallback;
  if (!hre.ethers.isAddress(value) || value === hre.ethers.ZeroAddress) {
    throw new Error(`${name} must be a non-zero address`);
  }
  return hre.ethers.getAddress(value);
}

function boolEnv(name, fallback) {
  const raw = process.env[name];
  if (raw === undefined) return fallback;
  if (/^(1|true|yes)$/i.test(raw)) return true;
  if (/^(0|false|no)$/i.test(raw)) return false;
  throw new Error(`${name} must be true or false`);
}

function sourceRevision() {
  const cwd = path.join(__dirname, "..", "..", "..");
  try {
    const commit = execFileSync("git", ["rev-parse", "HEAD"], { cwd, encoding: "utf8" }).trim();
    const dirty = execFileSync("git", ["status", "--porcelain", "--untracked-files=normal"], {
      cwd, encoding: "utf8",
    }).trim().length > 0;
    return { commit, dirty };
  } catch {
    return { commit: null, dirty: null };
  }
}

function createRecorder() {
  const deploymentProofs = [];
  const configurationTransactions = [];

  async function deploy(name, args = [], options = {}) {
    const factory = await hre.ethers.getContractFactory(name, options);
    const contract = await factory.deploy(...args);
    await contract.waitForDeployment();
    const address = await contract.getAddress();
    const receipt = await contract.deploymentTransaction().wait();
    const runtimeCode = await hre.ethers.provider.getCode(address);
    deploymentProofs.push({
      contractName: name,
      address,
      constructorArgs: args.map((a) => String(a)),
      transactionHash: receipt.hash,
      blockNumber: receipt.blockNumber,
      gasUsed: receipt.gasUsed.toString(),
      creationBytecodeHash: hre.ethers.keccak256(factory.bytecode),
      runtimeCodeHash: hre.ethers.keccak256(runtimeCode),
      runtimeCodeBytes: (runtimeCode.length - 2) / 2,
    });
    console.log(`${name}: ${address}  (gas ${receipt.gasUsed})`);
    return contract;
  }

  async function waitTx(txPromise, label) {
    const receipt = await (await txPromise).wait();
    configurationTransactions.push({
      label,
      transactionHash: receipt.hash,
      blockNumber: receipt.blockNumber,
      gasUsed: receipt.gasUsed.toString(),
    });
    console.log(`${label}: ${receipt.hash}  (gas ${receipt.gasUsed})`);
    return receipt;
  }

  function gasSummary(gasPriceWei) {
    const deployGas = deploymentProofs.reduce((sum, p) => sum + BigInt(p.gasUsed), 0n);
    const configGas = configurationTransactions.reduce((sum, t) => sum + BigInt(t.gasUsed), 0n);
    const totalGas = deployGas + configGas;
    return {
      deploymentGas: deployGas.toString(),
      configurationGas: configGas.toString(),
      totalGas: totalGas.toString(),
      gasPriceWei: gasPriceWei ? gasPriceWei.toString() : null,
      // Arc's gas currency is USDC in 18-decimal EVM units.
      totalCostNative: gasPriceWei ? hre.ethers.formatEther(totalGas * gasPriceWei) : null,
    };
  }

  return { deploymentProofs, configurationTransactions, deploy, waitTx, gasSummary };
}

async function currentGasPrice() {
  const configured = hre.network.config.gasPrice;
  if (configured && configured !== "auto") return BigInt(configured);
  return (await hre.ethers.provider.getFeeData()).gasPrice;
}

function resolveOutputPath(defaultName) {
  if (hre.network.name === "hardhat") return null;
  const outputPath = process.env.DEPLOYMENT_FILE
    || path.join(__dirname, "..", "..", "deployments", defaultName);
  if (fs.existsSync(outputPath) && !boolEnv("OVERWRITE_DEPLOYMENT", false)) {
    throw new Error(`Refusing to overwrite existing deployment: ${outputPath}. Set OVERWRITE_DEPLOYMENT=true only after archiving it.`);
  }
  return outputPath;
}

function save(outputPath, deployment) {
  if (!outputPath) {
    console.log("Skipped saving deployment for in-memory Hardhat network");
    return;
  }
  fs.mkdirSync(path.dirname(outputPath), { recursive: true });
  fs.writeFileSync(outputPath, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(`Saved: ${outputPath}`);
}

function reportGas(gas) {
  console.log(`\nGas: ${gas.totalGas} total (${gas.deploymentGas} deploy + ${gas.configurationGas} config)`
    + `${gas.totalCostNative ? ` = ${gas.totalCostNative} USDC` : ""}`);
}

module.exports = {
  DEPLOYMENT_SCHEMA_VERSION,
  UNSUPPORTED_WETH,
  addressEnv,
  boolEnv,
  sourceRevision,
  createRecorder,
  currentGasPrice,
  resolveOutputPath,
  save,
  reportGas,
};
