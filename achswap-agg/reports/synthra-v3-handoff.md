# Synthra V3 — Arc mainnet

Completed 2026-09-09. Frontend integration is intentionally deferred at the user's request.

## Adapter and registration

| Field | Value |
| --- | --- |
| Chain ID | 5042 |
| Contract | AchV3Router02NativeTokenAdapter |
| Adapter | `0x90A2A4fe619aC2aF9440f4566fF4F178e637F139` |
| Source ID | `SYNTHRA_V3` |
| Registry index / mask | `5` / `32` |
| Existing quote engine | `0x07A2583092711D15dd9C854C7ec21f8fD5819285` |
| Existing execution router | `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA` |
| Factory | `0x6307fc239C7964942c1BfFE51930E55606619c74` |
| SwapRouter02 | `0xa50eDe66a573eE5bB37E28AF5789B76aE5FEb828` |
| QuoterV2 | `0x9c179A7335B3fc841F59Aa6a62daf6d5c61b65D7` |
| Native asset / scale | `0x3600000000000000000000000000000000000000` / `1000000000000` |
| Fee tiers | 100, 500, 3000, 10000 |

Only this adapter was deployed. The existing aggregator, fee controller, vault, adapters, routers and periphery addresses are unchanged. Registration transaction: `0x454c62c98efa79691b54dc7e9980aa3c643a713942305602d8d4111edbae1429`.

## Funded pool and validation

- Pool: `0x7Eb79EdB12953Eda674D0B66Ecd97CC1a4036B6C`, USDC/EURC, 0.3% tier.
- Deposited 0.024999 USDC and 0.005152 EURC, within the authorized 0.025 USDC cap.
- Position NFT #1 belongs to `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11` at Synthra position manager `0x2743b771659fD9CE13970d7367e7e84AF6a31049`.
- Seed transaction: `0x9d2491c13a74ce7e69e7890a17181838195d2ceed609fdbf100df68dffad743f`.
- Direct Router02 `exactInputSingle` and `exactInput` both passed in one transaction: `0xacf87305d123b282fc4b44c1dd22d84a4c50a17a770ea1eb558cbf1ef756fed2`.
- The existing aggregator, restricted to source mask 32, successfully swapped 0.0001 EURC for 0.000182451 native USDC after protocol fees: `0x489ecabbffb5e7956cf40dfdb04fa13766c27f4fd7a125fb8410e5a08f35c6a8`.
- Native-input aggregator simulation also passed: 0.0001 native USDC produced 0.000053 EURC. This additional check was an `eth_call`, not a broadcast swap.
- Runtime hash, immutable dependencies, executor, registration metadata and exact native conversion were verified.
- All 16 task transactions succeeded. Total transaction gas cost: **0.21225664 USDC**, separate from pool funding and swap inputs.

This is a tiny test position. Another trader exhausted its EURC side immediately after creation, so the direct test sold EURC first and then bought it in the same transaction. Quotes and active liquidity can change materially with very small trades; these results validate execution, not capacity for large swaps.

The historical `synthra-v3-predeployment.json` records the earlier empty-factory check. Current receipts and assertions are in `synthra-v3-seed-and-swaps.json`, `synthra-v3-adapter-verification.json`, and `../deployments/arcMainnet-aggregator-v3.json`.

## Later frontend integration

After the team update, add the verified source address, ID, index and mask to the frontend's `aggregatorSources` manifest. The expected V3 mask with all three V3 sources enabled is 50; all six registered sources together use mask 63. Do not replace the direct AchSwap legacy V3 router addresses with Synthra Router02. No frontend files were edited during this deployment.
