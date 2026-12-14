# Infinity CL adapter 8

Deployment: `0xFD12643beFdaec51f98A35fdf95920F63175b42D`. Registry status:
**scheduled, inactive**, earliest activation **10 November 2026 00:03:54
Asia/Dhaka** (9 November 18:03:54 UTC). After explicit publication approval,
[ArcScan reports verified source — Exact Match](https://arc.etherscan.io/address/0xFD12643beFdaec51f98A35fdf95920F63175b42D#code).
No direct application source is enabled.

`AchInfinityCLAdapterV2` implements exact-input Infinity CL swaps for the current
`AchRouteExecutorV2` on Arc (chain 5042). It does not change adapters 2–7, fees,
ownership, application routing or any production server process.

The reviewed manager is `0xa0ffb9c1ce1fe56963b0321b32e7a0302114058b` and its vault is
`0x238a358808379702088667322f80ac48bad5e6c4`. These addresses were identified through
Kyber's `pancake-infinity-cl` source and direct code/pool-state reads; this is not an
assertion of an independently verified official Arc deployment announcement.

## Supported pools and payload

Only ordered, nonzero ERC20 currencies, no hooks, fixed LP fees below 1,000,000 ppm,
and CL parameters containing only a tick spacing from 1 through 32,767 are accepted.
Hook registration bits and unused parameter bits must be zero. Native Arc USDC
requests work through the executor's existing `0x3600` alias; pools whose currency
is address zero, hooked pools, dynamic-fee keys and Infinity Bin are not supported.

The payload is exactly 224 bytes:

```solidity
abi.encode(InfinityCLPoolKey({
    currency0: token0, currency1: token1, hooks: address(0),
    poolManager: manager, fee: lpFeePpm,
    parameters: bytes32(uint256(uint24(tickSpacing)) << 16)
}), uint160(priceLimit))
```

Direction follows the input/output tokens. A zero price limit uses the normal CL
boundary. The adapter locks the immutable vault, authenticates a single callback
against its complete context hash, swaps through the immutable manager, requires
the entire input and positive output, compares the vault's actual debt/credit,
settles only the step's input through `executor.pay`, and takes output directly to
the executor. Both deltas must finish at zero. The executor measures actual output,
charges its existing fees and enforces the recipient's net minimum. No token
approvals, arbitrary targets, hook calldata or sweeping functions are exposed.

## Verification

Use Node 24 from this directory. The dedicated configuration never reads environment
files or private RPC settings; its only remote RPC is `https://rpc.mainnet.arc.io`.

```text
node node_modules/hardhat/internal/cli/cli.js --config hardhat.infinity.config.js test
FORK_INFINITY=1 node node_modules/hardhat/internal/cli/cli.js --config hardhat.infinity.config.js test test/infinity-cl-fork.test.js
node scripts/simulate-infinity-cl.js
DEPLOYED_INFINITY=YES node scripts/simulate-infinity-cl.js
node scripts/smoke-infinity-cl.js
```

Set environment variables using the equivalent syntax in your shell. The fork is
seeded at block 30,042,646 unless `INFINITY_FORK_BLOCK` selects another explicit
block. It uses the real manager, vault and executor and exercises deployment,
scheduling, early-activation rejection, activation after two days, and both swap
directions. Hardhat lacks Arc's native-transfer and blacklist precompiles, so the
fork uses an explicitly recorded USDC fixture; it is not a native-token proof.

The separate public-Arc `eth_call` round trip verifies both directions with the
real native-USDC and blacklist implementations. It temporarily supplies only the
new adapter/probe code, one registry slot and an artificial caller's gas balance.
It does not mock the executor code, Infinity contracts, tokens or compliance policy,
and signs/sends no transaction. It runs at the fork anchor and a fresh block with
64 confirmations. Exact code hashes and results are in `reports/infinity-cl-*`.
The deployed mode uses actual on-chain adapter bytecode and only temporarily
supplies its pending registry entry for `eth_call`; it does not activate the adapter.

## Deployment and registration

```text
node node_modules/hardhat/internal/cli/cli.js --config hardhat.infinity.config.js run scripts/deploy-infinity-cl-adapter.js --network arcMainnet
LIVE=YES node node_modules/hardhat/internal/cli/cli.js --config hardhat.infinity.config.js run scripts/deploy-infinity-cl-adapter.js --network arcMainnet
```

The first command only checks/estimates. The explicit live command reads the
existing local deployment key without logging it, verifies ownership, manager/vault
code, the tested runtime and the unused registry slot, deploys, verifies bytecode and
immutables, then schedules adapter **8**. It retains public transaction-intent
hashes/nonces before broadcast and refuses duplicate or conflicting intents.
The creation transaction is capped at two million gas and 0.1 native USDC; gas price
is capped at 30 gwei. Scheduling also has a gas/cost cap. No new environment secrets
or infrastructure configuration are required.

The record is `deployments/arcMainnet-infinity-cl-adapter.json`. Source verification
uses `scripts/prepare-infinity-verification.js`, which retains only the four exact
transitive source files and locally proves the same bytecode, followed by
`scripts/verify-infinity-cl.js` with `PUBLISH_APPROVED=YES` and a process-only
`ETHERSCAN_API_KEY`. Both the verifier result and the public Exact Match page were
checked. No environment files, unrelated test sources or keys were published. A scheduled
adapter is **not active**: the executor enforces its real 172,800-second timelock.
After its recorded `validAt`, the same deployment command with `ACTIVATE=YES LIVE=YES`
can activate that exact recorded adapter; it will never deploy a new contract in
activation mode or bypass the delay.

The first live run exposed an unsupported Hardhat provider receipt-wait method
after broadcast. Durable transaction intents allowed recovery without duplicate
deployment or scheduling: only two transactions, owner nonces 734 and 735, were
sent. The helper now polls supported public receipt/head methods with a timeout.
Read-only smoke evidence records both successful receipts and total gas paid:
**0.021525383925911931 native USDC**. The real on-chain runtime matches the
pre-deployment simulated hash. No real swap was broadcast.

Registry activation does not add an Infinity source to the application. Discovery,
state/math, fee handling, route encoding and execution simulation still need their
own application integration and release. Do not alter the running historical
sync's source identity or deploy/restart production trading as part of this release.
