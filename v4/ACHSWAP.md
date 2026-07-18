# AchSwap v4 Deployment

This repo is a fork of `Uniswap/v4-core` with an added `AchSwapV4Router` for hook-aware pool initialization, single-pool swaps, and amount-based full/ranged liquidity adds.

## Contracts

- `src/PoolManager.sol`: forked Uniswap v4 singleton pool manager.
- `src/AchSwapV4Router.sol`: hook-aware router for arbitrary v4 `PoolKey`s.
- `src/AchSwapV4Hook.sol`: sample hook contract. Production pools may use any hook address with valid v4 permission bits.
- `scripts/deployPoolManager.js`: deploys the forked pool manager.
- `scripts/deployRouter.js`: deploys the AchSwap router for an existing pool manager.
- `scripts/deployHook.js`: deploys the sample hook through CREATE2.

## Deploy

Install dependencies:

```bash
npm install
```

Compile:

```bash
npm run compile
```

Set environment variables. ARC testnet RPC defaults to `https://rpc.testnet.arc.network`:

```bash
set PRIVATE_KEY=0xYOUR_PRIVATE_KEY
set ARC_TESTNET_RPC=https://rpc.testnet.arc.network
```

Deploy `PoolManager`:

```bash
npm run deploy:manager
```

Deploy router after setting the deployed pool manager address:

```bash
set POOL_MANAGER=0xPOOL_MANAGER_ADDRESS
npm run deploy:router
```

Optional env var:

- `PRIVATE_KEY`: deployer private key for ARC testnet.
- `ARC_TESTNET_RPC`: defaults to `https://rpc.testnet.arc.network`.
- `INITIAL_OWNER`: owner for protocol fee controls. Defaults to the deployer.
- `POOL_MANAGER`: required when deploying `AchSwapV4Router`.

## Router Scope

The current router intentionally stays focused:

- Single-pool exact-input swaps.
- Native token or ERC20 input settlement.
- Direct output transfer to `recipient`.
- `hookData` passthrough for v4 hooks.
- Slippage protection through `amountOutMinimum`.
- Deadline protection.
- Pool initialization for arbitrary valid `PoolKey`s.
- Amount-based liquidity adds that compute `liquidityDelta` from token amounts and current pool price.
- User-isolated router-owned positions through address-derived salts.

Next production additions are usually multi-hop paths, exact-output swaps, liquidity removal UI, Permit2 approvals, and audits/tests against each production hook contract.

## ARC Testnet Deployment

Current ARC testnet deployment details are stored in `deployments/arcTestnet.json`.

- `PoolManager`: `0xa45Cfe5eAc143De3Df3f028AA3799C2f24420619`
- `AchSwapV4Router`: `0x80E9cB575Ceb00081af61cCe40f09B8063f187f9`
- `Create2Factory`: `0x0B4b34Fe5cb304663e68B9eEEF7Ca9d12B77f0a0`
- `AchSwapV4Hook`: `0x8B8Cf6975F8DeBC9fb6b34eAE2a59EA65d4d40c0`

`npm run deploy:all` deploys this foundation and writes the record; `npm run smoke:deployment` verifies the deployed bytecode and immutable wiring. The current manager has no initialized/funded pools yet, so deploy pool keys and liquidity separately before expecting quotes or swaps.
