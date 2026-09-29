# AchSponsoredExecutorV3 — one-signature gasless swaps

Status: built and tested, **not deployed**. v2 (`0x114FFB915eF00173D1c986c6FF5d445175622442`) stays live until the switch.

## What changes for users

| | v2 | v3 |
|---|---|---|
| One-time token → Permit2 approve (gas) | 1 per token | 1 per token (unchanged, same approval works) |
| Signatures per swap | 2 (Permit2 permit + SponsoredCall) | **1** (Permit2 witness) |
| Cancel a signed swap | not directly | `Permit2.invalidateUnorderedNonces` |

Users who already approved Permit2 for v2 do not need to approve again.

## How it works

The user signs one Permit2 `PermitWitnessTransferFrom`. The witness is the swap:

```
SponsoredSwap(address target,address spender,address tokenOut,uint256 minAmountOut,address recipient,uint256 value,bytes32 callDataHash)
```

Permit2 checks token, amount, spender (= executor), nonce, deadline, chain and the witness hash in that single signature. The executor recomputes the witness from the submitted order, so any changed field fails with `InvalidSigner`. Replay protection is Permit2's nonce (`InvalidNonce`). There is no separate executor nonce.

Removed compared to v2: the empty-signature (standing allowance) path, raw native input (`address(0)`), and `payable` on `execute`.
Added: an output token allowlist (`addOutputToken`).

## Frontend: exact signing shape

Domain (Permit2's, not the executor's):

```js
{ name: "Permit2", chainId: 5042, verifyingContract: "0x000000000022D473030F116dDEE9F6B43aC78BA3" }
```

Types:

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

Rules the frontend must follow:
- `nonce` is a Permit2 unordered nonce. Use a random 256-bit-safe value (the current `fetchNonce()` is fine). Never reuse one. If a nonce is rejected, ask the user to sign again. Never change it silently.
- **USDC as output**: the token list uses `0x3600`, which the contract rejects as output. Sign `tokenOut = 0x0000…0000` (native) and scale `minAmountOut` by `1e12` (18 decimals). The contract measures the recipient's native balance. v2 has the same rule, and today's frontend does not map it (gasless swaps *to* USDC fail on v2 for this reason).
- **USDC as input**: `tokenIn = 0x3600`, `amountIn` in 6 decimals.
  - Native-forward mode (AchSwap router): `spender = 0`, `value = amountIn * 1e12`.
  - Allowance mode (Kyber / LI.FI): `spender = router`, `value = 0`.
- Other inputs: `value = 0`, `spender` = the router that pulls by allowance.
- `executor.signingDigest(order)` returns the exact digest the wallet signs. Use it in tests and in the relay to cross-check.

## Relay changes needed

- Verify the single signature with the types above (`ethers.verifyTypedData`), expect `request.user`.
- New ABI: `execute((address,address,uint256,uint256,uint256,address,address,address,uint256,address,uint256,bytes),bytes)`.
- Keep the existing checks: recipient == user, deadline ≤ 3h, 65-byte signature, simulation must pass, gas cap, in-flight dedupe.
- Regenerate the revert-name table from the V3 artifact. Permit2 errors to map: `InvalidSigner()` `0x815e1d64`, `InvalidNonce()` `0x756688fe`, `SignatureExpired(uint256)`, `InvalidSignatureLength()`.

## Deploy day

1. Dry run: `npx hardhat run scripts/deploy-sponsored-executor-v3.js --network arcMainnet`
2. Live: `LIVE=YES [NEW_OWNER=<Safe>] npx hardhat run scripts/deploy-sponsored-executor-v3.js --network arcMainnet`
   Default config: inputs EURC, cirBTC, USDC(0x3600); outputs native(0x0), EURC, cirBTC, WETH, XAUM; targets/spenders Kyber, LI.FI, AchSwap router; relayers from v2. Override any list via env (see the script header).
3. One small live swap per route (Kyber, LI.FI, AchSwap) and per input (USDC, EURC, cirBTC). **The USDC (0x3600) leg can only be verified live**: it is an Arc precompile that a local fork does not emulate.
4. Switch frontend + relay to V3 (restart relay).
5. Pause v2 and v1 (`0x1bC5c96ce21bc721e97DcBeABe787B9d83Dc8b1d`) and remove their relayers.
6. New output tokens later: owner (Safe) calls `addOutputToken(token)`.

## Verification done

- `test/sponsored-executor-v3.test.js`: 27 tests against `MockPermit2Witness`, a faithful port of Permit2's witness hashing, nonce bitmap, deadline and signature checks. Covers: every field tampered, wrong signer, executor, chain or Permit2, replay, cancel, expiry, allowlists, relayer, not-payable, pause, hostile router, reentrant token, garbage return, refunds, USDC modes, native output, and a fuzz run. A mutation (dropping `recipient` from the witness hash) fails 10 of them.
- `scripts/verify-sponsored-v3-fork.js` on an Arc mainnet fork with the **real Permit2** and real EURC: digest and domain match, exact pull, no dust, approval reset, replay, tamper and cancel all rejected.
- `scripts/deploy-sponsored-executor-v3.js` rehearsed end to end on the fork (deploy ≈ 2.57M gas).
