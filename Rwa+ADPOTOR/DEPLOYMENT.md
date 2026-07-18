# RWA Arc Testnet Deployment

Deployed and smoke-tested on 2026-07-18 on Arc Testnet (`chainId 5042002`). The machine-readable source of truth is `../achswap-agg/deployments/arcTestnet-rwa.json`.

## Contracts

| Contract | Address |
| --- | --- |
| `AchRWAOracle` | `0xF7cbaB15393a6fBe98fb262549142162A17B1562` |
| `RWAVault` | `0x062cf7234D067Ff613Dd874755a359Da95c9A0BD` |
| Standalone `AchSwapAdapter` | `0x90e7aD49314e5dcF3529502FbDd0C4746c1B8DB3` |

## Pairs and synths

| Pair ID | Symbol | Synth |
| ---: | --- | --- |
| 1 | AAPL | `0x42AE925e4f9eC3fa70321B957c4a579b4897B572` |
| 2 | GOOGL | `0x4f1923010611Ec1D13983F29c11997D546FD7023` |
| 3 | WTI | `0x29F093c939bDAD2e944b446C826252aBF460346b` |
| 4 | GOLD | `0xA99CC04e4e7E8263D22196Ba72133d5aAB260Ee0` |
| 5 | SILVER | `0xf0C334D27f1a88B4aB5BA9DaBdDbF0FbDa90fB6f` |
| 6 | MSFT | `0x984dBB9476e77C856EE7dB234FED0358139EAF08` |
| 7 | TSLA | `0x104fe5ba2E582377240714e515c075b45187388B` |
| 8 | NATGAS | `0xf8c89601c2Ed1793629284e319A127B17871A28b` |
| 9 | NVDA | `0xc304EBe9a37f73d7A2090965b340d44D846F3c18` |
| 10 | GBPUSD | `0x12092B44C56a05a87Ef10A098e3FDE1FcE700B84` |

Each pair has a 45-second minimum update interval. The exact staleness and deviation limits are recorded in the deployment JSON.

## Deployment and verification

From `achswap-agg/`:

```powershell
npm run deploy:rwa:arc
npm run smoke:rwa:arc
npx hardhat --config hardhat.rwa.config.js test
```

The test harness uses the ignored `rwa-contracts-current` junction to compile this folder. All 15 RWA tests pass. The initial ten-price batch was accepted in transaction `0x55ae95620f30a543af41d4c60770d9f2752eab369866dd48b252749ec13d8421` at block `52469905`.

## Operations and risk

The keeper repository is `C:\Users\Asif\rwa-oracle` on branch `dev`. Its registry configuration points at the oracle above and supports `RUN_ONCE=true` for a one-cycle update. The local machine did not have `pm2`, so no long-running keeper/monitor process was restarted as part of deployment.

Before production operation, replace the backup signer with a genuinely independent key and make its configured address match the key-derived address. Never commit or paste private keys into this repository.

Deployment does not resolve the protocol's accepted economic risks: synth value is backed by an owner/user-funded shared reserve, oracle submitters remain trusted, and a profitable/insolvent cross-pair state is possible. Read `../security.md` before changing reserve, pricing, ownership, or submitter logic.
