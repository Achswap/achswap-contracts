# Infinity CL adapter 8 review

Scope: `AchInfinityCLAdapterV2`, its minimal interfaces, public-RPC test/deploy
configuration, deployment/registration helper and simulation fixtures. This is an
implementation review, not an independent external audit.

No blocker was found in the reviewed exact-input, hook-free ERC20 CL scope.

## Checks and evidence

- Full aggregator suite: **144 passing**, two optional fork tests skipped in the
  ordinary run. `reports/infinity-cl-full-tests-2026-11-07.log` retains the result.
- Ten new adapter tests cover both directions, protocol/partner fees, input sizes,
  strict keys/payloads, unauthorized callbacks, callback tampering/replay/omission,
  partial fills/wrong signs, vault-ledger mismatch, failed settlement, recipient
  slippage, invalid constructor configuration, taxed vault payments and repeated
  adapter use across two hops in the same transaction.
- The separate real-manager/vault/executor Arc fork test passed registration,
  early-activation rejection, activation after 172,800 seconds and both directions.
  Its native-token and blacklist fixtures are explicitly recorded. Hardhat's
  missing Arc precompiles were traced before adding those fixtures; the failed
  local trace is not a production failure or a full native-token acceptance test.
- The separate public Arc simulation passed at blocks **30,042,646** and
  **30,046,263**, with real USDC transfers, blacklist/compliance checks, WETH,
  manager/vault and executor code. Only simulation code, the pending registry
  entry and an ephemeral caller balance were overridden. A 0.1-USDC round trip
  returned 0.099482 USDC after both executor fees and pool trading costs.
- Runtime hash bound to those tests:
  `0xb28b3febd5074d7160ba41c761b4bb88061879d062f9796ce82d60147dc19eb1`.
  Deployment preflight independently executed constructor creation through public
  Arc `eth_call` and obtained the same runtime. Estimated creation gas: 1,025,988;
  capped estimated creation cost at the observed gas price: 0.030779625 USDC.

## Security boundaries

The immutable executor is the sole swap caller. The immutable vault is the sole
callback caller, and its exact context hash must match once. The context is cleared
before external interactions. The manager must be the one in the key and must
identify the same vault at construction. Keys cannot introduce hooks, arbitrary
calldata, native pool currencies, dynamic-fee flags or unsupported parameters.
The adapter requires full input, positive output, matching actual vault debt and
credit, an exact settlement amount and zero remaining deltas. Only the executor's
bounded per-step `pay` facility transfers input. Output always goes to the executor,
whose existing balance checks, fees and net minimum remain authoritative. The
adapter grants no approvals and has no sweep, owner-update or upgrade function.

The deployment helper verifies chain, owner, code hashes, vault relationship,
unused registry ID, tested runtime and cost limits before signing. It records
public intent hashes/nonces before broadcasting and refuses unresolved/conflicting
intents instead of creating duplicate deployments. Existing `.env` key material is
read only for explicit live mode, never printed or committed. The dedicated
configuration loads no environment files and has only the public Arc RPC URL.

## Remaining gates and limitations

Live deployment and scheduling were verified against actual receipts. The deployed
address is `0xFD12643beFdaec51f98A35fdf95920F63175b42D`, runtime hash unchanged.
The public post-deployment round trip used the real deployed adapter without
overriding its code. Read-only smoke checks proved early activation reverts and
adapters 2–7 are unchanged. The maintainer explicitly approved public source
publication. The Etherscan verifier returned `Pass - Verified`, and ArcScan's public
page reports `Source Code Verified — Exact Match`, including the three matching
constructor arguments. Only four required source files were published. A local
restricted-input rebuild matched the original creation/runtime bytecode exactly.
The deployment helper's initially unsupported provider wait method was replaced
with bounded receipt/head polling; persisted intent hashes recovered both already
submitted transactions without duplication. Only creation and scheduling were sent.
A pending adapter is not active; there is no timelock bypass. Activation and application
integration remain separate. Registry addition alone supplies no discovery,
hydration, pricing/math, route-encoding or automatic source toggle. Existing
production trading/indexing, the historical dataset provenance and the R2 storage
hold must remain untouched. Hooked pools, dynamic-fee keys, address-zero pool
currencies and Infinity Bin are intentionally outside this release.
