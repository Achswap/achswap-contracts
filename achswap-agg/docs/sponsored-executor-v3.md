# AchSponsoredExecutorV3 — one-signature gasless swaps

Status: **live on Arc Mainnet** (chain 5042) since 2026-09-30.

| | |
|---|---|
| Executor | `0x5D5B486D032Da0B9d02651375CEe1107D40bef0b` |
| Deploy tx | `0xbfb020e4a99a2bf7d27ce7bf965486344b978e83cb96ef4f561180ebfabfde26` (block 23434238) |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` (canonical) |
| Owner | `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11` (deployer; `transferOwnership` to a Safe is available) |
| Record | `deployments/arcMainnet-sponsored-executor-v3.json` (all config txs + bytecode verification) |

The two-signature v2 executor `0x114FFB915eF00173D1c986c6FF5d445175622442` is no longer used by the app.

## What changes for users

| | v2 | v3 |
|---|---|---|
| One-time token → Permit2 approve (gas) | 1 per token | 1 per token (unchanged, same approval works) |
| Signatures per swap | 2 (Permit2 permit + SponsoredCall) | **1** (Permit2 witness) |
| Output tokens | any | any (not allowlisted) |
| Cancel a signed swap | not directly | `Permit2.invalidateUnorderedNonces` |

Users who already approved Permit2 for v2 do not need to approve again.

## How it works

The user signs one Permit2 `PermitWitnessTransferFrom`. The witness is the swap:

```
SponsoredSwap(address target,address spender,address tokenOut,uint256 minAmountOut,address recipient,uint256 value,bytes32 callDataHash)
```

Permit2 checks token, amount, spender (= executor), nonce, deadline, chain and the witness hash in that single signature. The executor recomputes the witness from the submitted order, so any changed field fails with `InvalidSigner`. Replay protection is Permit2's nonce (`InvalidNonce`). There is no separate executor nonce.

Execution: pull exactly `amountIn` through Permit2 → exact-amount approval to the allowlisted spender (none in USDC native-forward mode) → one plain call to the allowlisted target with the signed calldata → reset the approval → refund unused input to the user → forward any output left on the executor → require the recipient's actual balance increase ≥ `minAmountOut`.

Allowlists (owner-curated): input tokens, execution targets, approval spenders, relayers. **Output is not allowlisted**: `tokenOut` is part of the signed witness, so only the user picks it and a relayer cannot swap it for another, and the executor holds no funds between transactions. The one output rule is an encoding rule: USDC output is `address(0)` (measured natively, 18 decimals); `0x3600` as output reverts `InvalidOutputToken()`.

Removed compared to v2: the empty-signature (standing allowance) path, raw native input (`address(0)`), and `payable` on `execute`.

## Live configuration

| List | Entries |
|---|---|
| Inputs | EURC `0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1`, cirBTC `0x171A4217b86A807A64eB94757Db6849fb4bDbAA0`, USDC `0x3600000000000000000000000000000000000000` |
| Targets = spenders | KyberSwap router `0x6131B5fae19EA4f9D964eAc0408E4408b66337b5`, LI.FI diamond `0xA4072583658Fae592A3506A42431cb6316a8d40b`, AchRouteExecutor `0x1B844738455b8060D12839331b35893526E9d314` (added 2026-10-01). The previous route executor `0xcD1b…5Af8` and the retired execution router `0xb1C3…26cA` are removed by `STEP=RETIRE` in `scripts/configure-aggregator.js`. |
| Relayers | `0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC` (sponsor wallet), `0x6e0df2d65d309b55B217B5237657302386E75584` (relay service key) |
| Relayer enforcement | on |

## Frontend: exact signing shape

Domain (Permit2's, not the executor's):

```js
{ name: "Permit2", chainId: 5042, verifyingContract: "0x000000000022D473030F116dDEE9F6B43aC78BA3" }
```

Types (the app's single definition is `SPONSORED_PERMIT_WITNESS_TYPES` in `shared/deployment-config.js`):

```js
{
  PermitWitnessTransferFrom: [
    { name: "permitted", type: "TokenPermissions" },
    { name: "spender", type: "address" },     // = V3 executor address
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
    { name: "witness", type: "SponsoredSwap" },
  ],
  TokenPermissions: [
    { name: "token", type: "address" },
    { name: "amount", type: "uint256" },
  ],
  SponsoredSwap: [
    { name: "target", type: "address" },
    { name: "spender", type: "address" },
    { name: "tokenOut", type: "address" },
    { name: "minAmountOut", type: "uint256" },
    { name: "recipient", type: "address" },
    { name: "value", type: "uint256" },
    { name: "callDataHash", type: "bytes32" },  // keccak256(callData)
  ],
}
```

Submit: `execute(order, signature)` where `order` is
`(user, tokenIn, amountIn, nonce, deadline, target, spender, tokenOut, minAmountOut, recipient, value, callData)`.

Rules the frontend follows:
- `nonce` is a Permit2 unordered nonce. Use a random 256-bit-safe value (`fetchNonce()`). Never reuse one. If a nonce is rejected, ask the user to sign again. Never change it silently.
- **USDC as output**: sign `tokenOut = 0x0000…0000` (native) and scale `minAmountOut` by `1e12` (`sponsoredMeasuredOutput`). Router calldata still names `0x3600`.
- **USDC as input**: `tokenIn = 0x3600`, `amountIn` in 6 decimals.
  - Native-forward mode (AchSwap router): `spender = 0`, `value = amountIn * 1e12`.
  - Allowance mode (Kyber / LI.FI): `spender = router`, `value = 0`.
- Other inputs: `value = 0`, `spender` = the router that pulls by allowance.
- `user` and `recipient` are always the connected wallet.
- `executor.signingDigest(order)` returns the exact digest the wallet signs.

## Relay (`achswapv3-sponsored/api/relay.js`, mode `sponsored`)

Body `{ mode: "sponsored", order, signature }`. Before simulating it checks: input/target/spender allowlists, recipient == user, USDC output encoding and wei minimum, deadline live and ≤ 3h, value per input mode, 65-byte signature recovering to `order.user` under the types above, the operator USD floor, and in-flight dedupe per `user:nonce`. It then encodes `execute(order, signature)` with zero value, refuses a simulation above the gas cap, and broadcasts. The revert-name table is generated from the V3 artifact plus Permit2's errors.

## Deploying again

1. Dry run: `ARC_RPC_URL=https://rpc.mainnet.arc.io npx hardhat run scripts/deploy-sponsored-executor-v3.js --network arcMainnet`
2. Fork rehearsal: `FORK_ARC=1 ARC_RPC_URL=https://rpc.mainnet.arc.io LIVE=YES npx hardhat run scripts/deploy-sponsored-executor-v3.js`
3. Live: `LIVE=YES [NEW_OWNER=<Safe>] ... --network arcMainnet` (defaults above; override lists via `INPUTS`, `TARGETS`, `SPENDERS`, `RELAYERS`).
4. Prove the bytecode and record it: `npx hardhat run scripts/verify-sponsored-v3-deployment.js --network arcMainnet`.
5. Point `shared/deployment-config.js` at the new executor, restart the relay, run `npm run gasless:check` in the app.

## Verification done

- `test/sponsored-executor-v3.test.js`: 27 tests against `MockPermit2Witness`, a faithful port of Permit2's witness hashing, nonce bitmap, deadline and signature checks. Covers: every field tampered, wrong signer, executor, chain or Permit2, replay, cancel, expiry, allowlists, unlisted output settling, `0x3600` output refused, relayer, not-payable, pause, hostile router, reentrant token, garbage return, refunds, USDC modes, native output, and a fuzz run. The full contracts suite passes (202 passing, 3 pending).
- `scripts/verify-sponsored-v3-fork.js` on an Arc mainnet fork with the **real Permit2** and real EURC: digest and domain match, exact pull, no dust, approval reset, replay, tamper and cancel all rejected.
- Deploy rehearsed on a fork, then deployed (2,410,437 gas).
- `scripts/verify-sponsored-v3-deployment.js`: the deploy transaction's input equals the artifact's creation bytecode plus the Permit2 argument byte for byte, and the live runtime equals the artifact's runtime with the Permit2 immutable filled (runtime hash `0x105b9382ca96cddf71c425ede9436a695987dc2a6ca92db621fe91d5d626e0b3`, solc 0.8.24, via-IR, optimizer 200, cancun).
- Source verified on https://arc.etherscan.io/address/0x5D5B486D032Da0B9d02651375CEe1107D40bef0b ("Pass - Verified", Standard JSON from this checkout's build). The retired v2 and v1 executors are verified too.
- App side, read-only against the live executor (`npm run gasless:check`): the executor's lists equal the app config, the wallet digest equals `signingDigest`, a correctly signed order clears the executor and Permit2's signature check, and tampering, a non-relayer and `0x3600` output are refused, while an unlisted output token is accepted.

## Still to do

- One small live gasless swap per route (Kyber, LI.FI, AchSwap) and per input (USDC, EURC, cirBTC). **The USDC (`0x3600`) leg can only be proven live**: it is an Arc precompile that a local fork does not emulate.
- Owner actions: pause the unused v2 executor and remove its relayers; optionally transfer V3 ownership to the Safe.
