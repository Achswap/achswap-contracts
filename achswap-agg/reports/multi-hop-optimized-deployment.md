# Optimized multi-hop router deployment

Deployed on Arc mainnet (chain 5042), September 10, 2026.

- New AchMultiHopRouter: `0xbc66DbbD4f0753850f5401C3ca12B7AE021A17E6`
- Existing execution router: `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA`
- Previous multi-hop router: `0x733d5B3f696F678C6582af4Cc564d31255a964b0`
- Transaction: `0xe8a6e45a4a61e062b021d74beced1535e26bac64a11dc9e280129563cf61fef7`
- Block: 20,133,017
- Gas used: 695,022; gas price: 20 gwei; deployment cost: 0.01390044 native USDC.

Only the multi-hop periphery was deployed. Core contracts, adapters, registry,
and frontend configuration were not changed. The frontend still points to the
previous multi-hop router; adopting this deployment requires a later address update.

The receipt succeeded. Creation calldata exactly matches the local compiled
artifact and constructor argument. Runtime bytecode exactly matches the artifact
after applying its execution-router immutable. Onchain executionRouter() and
MAX_LEGS() read back the expected values (existing core and three legs).
This is bytecode verification, not explorer source publication.

The deployed source is the previously tested optimization: intermediate amounts
reuse the immutable core's measured recipient balance delta. The 109-test contract
suite passed before deployment; three Arc fork tests remain pending due to the
local VM's canonical-USDC limitation. No live swap was sent in this deployment.

Full machine-readable provenance is in
`../deployments/arcMainnet-multi-hop-router.json`. The previous deployment record
is preserved in Git history.
