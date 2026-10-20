# AchSwap contracts: security review scope

This branch contains only the contracts AchSwap wrote and runs on **Arc Mainnet (chain id 5042)**, with their tests,
deployment records and design notes. The Uniswap V2, V3 and V4 forks AchSwap deploys are not included (see
[Out of scope](#out-of-scope)).

Source: `achswap-contracts` `mainnet` at `fcd6ea2` (2026-10-20). File paths are the ones the contracts were compiled
and verified with, so a local build reproduces the deployed bytecode (see [Reproducing the deployed bytecode](#reproducing-the-deployed-bytecode)).

## In scope

About 1,230 lines of Solidity, excluding comments and blank lines (`src/interfaces/IShared.sol`, 152 lines of interfaces
and type definitions, is not counted).

| Contract | File | Lines | Address on Arc Mainnet |
| --- | --- | ---: | --- |
| AchRouteExecutorV2 | `src/v2/AchRouteExecutorV2.sol` | 298 | `0xF69036De0e32566CfF7C79c29229D441cdE3e48E` |
| RouteAdapterV2Base | `src/v2/RouteAdapterV2Base.sol` | 24 | (abstract base) |
| AchV2PairAdapterV2 (adapter 2) | `src/v2/AchV2PairAdapterV2.sol` | 57 | `0x7cd4a7379A818e7Cd3C1EBf268C61F2b1CB95036` |
| AchV3PoolAdapterV2 (adapter 3) | `src/v2/AchV3PoolAdapterV2.sol` | 93 | `0x0a32f1222B1142fEEBEda1AD3576F062f68b701c` |
| AchV4HookAdapterV2 (adapter 4) | `src/v2/AchV4HookAdapterV2.sol` | 88 | `0x3401A0c7E6F24fA48E8F531EB2172C08e4D7B89C` |
| AchLunyaPoolAdapterV2 (adapter 5) | `src/v2/AchLunyaPoolAdapterV2.sol` | 58 | `0xa358fcde6b34Bb3f3a35F4da3f74C9a096D171B9` |
| AchVirtualsBondingAdapterV2 (adapter 6) | `src/v2/AchVirtualsBondingAdapterV2.sol` | 55 | `0x20d8058bC76093582aAc7D0315381AEB5F6Fa3DE` |
| AchSponsoredExecutorV3 | `src/AchSponsoredExecutorV3.sol` | 310 | `0x5D5B486D032Da0B9d02651375CEe1107D40bef0b` |
| AchArcNativeUsdcAdapter | `src/periphery/AchArcNativeUsdcAdapter.sol` | 247 | `0x097d6546db9fba2F908A88eE30FC870eb55fde90` |

Constructor arguments, deployment transactions and configuration transactions are in `deployments/`. Every contract
above is source-verified on [arc.etherscan.io](https://arc.etherscan.io).

### What each contract does

- **AchRouteExecutorV2** executes every swap AchSwap's router plans: an exact-input route of up to 8 branches and
  32 steps, decoded from a packed byte string. It pulls the input once per branch, pays pools from its own balance
  only when the adapter running the current step asks it to (`pay`), takes a 25 bps protocol fee from the output,
  enforces the caller's minimum output and sends the rest to the recipient. It holds nothing between transactions.
  Adapters are added through a two-day timelock; the owner can pause, disable an adapter, lower the fee at once and
  raise it or change the fee recipient only through a timelock. Ownership cannot be renounced.
- **Adapters 2 to 6** each swap one hop on one kind of pool: V2-style pairs, concentrated-liquidity pools (Uniswap
  V3, Slipstream and forks, with per-factory callback selectors), Uniswap V4 pools with hooks (through the
  PoolManager's unlock callback, with an owner-managed list of denied hooks), Lunya pools, and Virtuals bonding
  curves. They only ever spend through the executor's `pay`, scoped to the token and amount of the current step.
- **AchSponsoredExecutorV3** runs gasless swaps: the user signs one Permit2 witness transfer covering the input and
  the order (target, spender, output token, minimum output, recipient, deadline); a relayer submits it and pays the
  gas. It calls only allowlisted targets (KyberSwap, LI.FI, AchRouteExecutorV2), measures the output by balance
  difference, and refunds unused input.
- **AchArcNativeUsdcAdapter** lets a wallet pay V2 and V3 router calls and liquidity from Arc's native USDC balance.

### Arc specifics to keep in mind

- **Native USDC is also an ERC-20.** On Arc, the native gas token (18 decimals) and the ERC-20 at
  `0x3600000000000000000000000000000000000000` (6 decimals) are one balance: 1 ERC-20 unit = 10^12 native units.
  Moving one moves the other. The contracts treat them as one asset; the 10^12 scaling is intentional.
- Contracts use transient storage (EIP-1153), `evmVersion: cancun`.

## Out of scope

- The Uniswap V2, V3 and V4 contracts AchSwap deploys (AchSwap V2/V3/V4 factories, routers, position managers,
  PoolManager), which are forks of the Uniswap code, and the third-party pools and venues the adapters call
  (Slipstream, Lunya, Virtuals, KyberSwap, LI.FI). Their behaviour is an input to the review, not its subject.
- The previous route executor, AchRouteExecutor `0x1B844738455b8060D12839331b35893526E9d314`, and its adapters,
  which AchSwap stopped routing through on 2026-10-20 and will retire.
- Mocks and test harnesses in `src/mocks/` (they exist only for the tests).
- The off-chain router, relayer and frontend.

## Build and test

Node 20 or later.

```bash
npm ci
npx hardhat compile
npx hardhat test
```

95 tests: `test/route-executor-v2.test.js`, `test/route-v2-adapters.test.js`, `test/sponsored-executor-v3.test.js`,
`test/arc-native-adapter.test.js`. No network access or keys are needed.

Compiler: solc 0.8.24, optimizer on (200 runs), via-IR, EVM `cancun`. Dependency: OpenZeppelin Contracts 5.6.1.

## Reproducing the deployed bytecode

```bash
npx hardhat compile
node scripts/check-deployed-bytecode.js
```

The script reads each in-scope contract's code from Arc Mainnet and compares it with the local build, with immutable
slots zeroed on both sides. Result on 2026-10-20: all eight match exactly, metadata hash included.

The metadata hash covers each source file byte for byte, line endings included, and the contracts were built from
a mix of CRLF and LF files. `.gitattributes` therefore stores `src/` exactly as committed (`-text`): do not
reformat or re-save these files, or the local build stops matching the chain.

## Layout

```
src/                 in-scope contracts (paths as compiled and verified)
src/mocks/           test-only mocks
test/                Hardhat tests
deployments/         Arc Mainnet deployment and configuration records
docs/                design notes: aggregator.md (route executor and adapters), sponsored-executor-v3.md (gasless)
scripts/             check-deployed-bytecode.js
```
