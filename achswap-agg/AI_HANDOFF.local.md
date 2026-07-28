# AchSwap Local AI Handoff

The current workspace context is maintained in [`../CONTEXT.md`](../CONTEXT.md). Read it before changing contracts, scripts, deployments, frontend ABIs, gasless signatures, or router registrations.

Current aggregator release:

- release: `2026-07-production-aggregator-v3`
- deployment schema: `3`
- deployment record: `deployments/arcTestnet-aggregator-v3.json`
- fee: 5 bps initially, immutable maximum 15 bps, two-day increase delay
- EIP-712 gasless domain version: `2`
- tests: 37 passing

Do not use older addresses or schema-2 records from historical notes. Do not use the `0xffff...fffe` Arc native transfer-event sentinel as a token. Do not touch Heroku as part of contract work.

Before handing off a change:

1. Run `npm test`.
2. Run JavaScript syntax checks for changed scripts.
3. Run `npm run smoke:arc` after any live deployment/configuration change.
4. Preserve liquidity-domain identity for adapters sharing pools.
5. Record real deployment transactions and runtime code hashes; never invent or reuse addresses.
6. Update `../CONTEXT.md` and the schema-3 deployment JSON.
