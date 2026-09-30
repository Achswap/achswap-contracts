# Direct-pool execution adapters (route executor ids 14, 15, 16, 17)

Deployed on Arc mainnet 2026-09-30 and scheduled on `AchRouteExecutor`
`0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8`. Activatable once the executor's `CONFIG_DELAY`
has passed: 14-16 after **2026-10-02 08:56 UTC**, 17 after **2026-10-02 16:01 UTC**.
Activation is permissionless:

```
ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-direct-adapters.js --network arcMainnet   # 14-16
ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-lunya-adapter.js --network arcMainnet     # 17
```

| Id | Contract | Address | Covers |
|---:|---|---|---|
| 14 | `AchV2PairExecutionAdapter` | `0x2D3C6053E69c130a868e82Dbf3833fBeF9fE7C63` | Uniswap V2, AchSwap V2, V2 forks 0x942b / 0x96e4 / 0x3648 (all 0.3%) |
| 15 | `AchV3PoolExecutionAdapter` | `0x62a4dcb6D7cbD6eC0d43565dBfd18D4431c3a58f` | Uniswap V3, AchSwap V3, Synthra V3 (2 factories), UnitFlow V3, V3 forks 0x3890 / 0x7282 / 0xb09f, Slipstream 0xb89d / 0xc481 / 0xaa58 / 0x0462 |
| 16 | `AchV4HookExecutionAdapter` | `0x04732F7ACED4ddb0dfa4e10Af02356b8a2b17f61` | Uniswap V4 pools with or without hooks |
| 17 | `AchLunyaPoolExecutionAdapter` | `0xEB4b84fFa5943b3b9904a4c78fC712f476C52b36` | Lunya pools (factory `0x711492DF23F320745de6fD7f0ab9564FDBfeA016`) |

Records: `deployments/arcMainnet-direct-adapters.json` (14-16), `deployments/arcMainnet-lunya-adapter.json` (17).
Config: `scripts/direct-adapter-config.js`.

## Why

The router-based adapters (1, 4, 8, 9, 10, 12) execute through each DEX's router, one router
per adapter. Most of Arc's non-Uniswap liquidity sits in pools whose routers are unknown or
nonstandard (Slipstream, V3/V2 forks), and V4 launchpad pools each have their own hook. The
direct adapters swap on the pools themselves, which covers every fork of a family with one
contract and saves the router hop and approval.

## Design and trust boundaries

Common to all four (from `ExecutionAdapterBase`): only the executor calls them, the recipient
is always the executor, the input must be prefunded and consumed exactly, and the output is
measured at the executor.

**14, V2 pairs.** Payload `abi.encode(address factory)`. The pair is the factory's own
`getPair`; the output uses the factory's fixed fee in the same integer form as its library
(`in·m·rOut / (rIn·d + in·m)`), so an understated fee can only make the pair revert. The
transfer into the pair must be exact (taxed tokens revert). Factories and fees are fixed at
construction.

**15, concentrated pools.** Payload `abi.encode(address factory, int24 key)`, where the key is
the fee (fee-keyed factories) or the tick spacing (Slipstream). The pool is the factory's own
`getPool` for the sorted pair and key. Forks rename the swap callback (AchSwap V3
`AchSwapV3SwapCallback` `0x0e380b8a`, Synthra `0x13abb0ca`, UnitFlow `0x82800e84`, Uniswap V3
and Slipstream `uniswapV3SwapCallback` `0xfa461e33`); the adapter accepts exactly the factory's
selector, only from the pool being swapped, only once, only during that swap (transient
context), and pays exactly the input only when the pool consumed all of it and paid out.

**16, V4 with hooks.** Same exact-input, settlement and measured-output rules as the existing
V4 adapter (id 3); the difference is the hook policy: any hook may execute unless the owner
denies it (`setHookDenied`, immediate). A hook that changes the specified amount reverts the
swap; one that takes a cut of the output reduces the measured output, which the executor's
net minimum bounds. Which hooks the router actually quotes is decided off chain (exact models
only). Owner: `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`; renunciation disabled.

**17, Lunya pools.** Payload `abi.encode(address factory, uint8 poolType)`. The pool is the
configured factory's own `getPool(token0, token1, poolType)` (0 concentrated, 1 constant
product, 2 stable); any other factory or a higher type resolves to nothing. Lunya's swap has
Uniswap V3's shape under its own callback (`0xd9c40d3a`), and the callback defences are those
of 15: that selector only, only from the pool being swapped, only once, only during that swap,
and the input is paid only when the pool asks for all of it and paid out. Factory and selector
are immutables. Lunya charges its fee in one configured token (`feeToken`: the input, token0
or token1), so on some pools the fee comes off each step's output; the router models that per
tick step and does not quote stable pools.

What a malicious factory could do if it were ever configured: fake state to attract routes,
then deliver too little, which the executor's net minimum reverts. It cannot take funds beyond
the step being executed, and the listed factories were each fingerprinted before inclusion.

## Evidence

- Unit tests: `test/direct-pool-adapters.test.js` (13): exact input, both directions, repeated
  steps in one transaction, fee-keyed and spacing-keyed factories, every callback defence
  (partial fill, missing, replayed, wrong selector, wrong sender, sign flip), unconfigured
  factories, taxed hops, fee bounds, hook denial, and a full split/multi-hop route through the
  executor with one fee.
- Live, pre-deployment: `LiveAdapterHarness` deployed the adapters inside `eth_call` against
  mainnet pools. Every output equalled the pool's own exact quote (QuoterV2 / lens pool
  simulation / V2 formula) on Uniswap V3, Slipstream 0xb89d and 0xc481, UnitFlow, AchSwap V3,
  Synthra, Uniswap V2, the 0x942b fork, and eight V4 pools (hookless, launchpad hooks with
  output cuts, a dynamic-fee hooked pool with native USDC input).
- Fork rehearsal of deploy + schedule; on mainnet the runtime bytecode equals the artifact with
  immutables masked; `executor()` and `poolManager()` read back as configured.
- Preview simulations (router routes with 14-16 injected into the real executor via state
  overrides) reproduced the quoted output to the unit and beat or matched KyberSwap on 6 of 9
  test trades (the rest within 0.1 bp).
- Lunya (17): `test/lunya-adapter.test.js` (5): exact input on both pool types, both
  directions and repeated swaps; rejected callers, recipients, factories, pool types, payloads
  and value; every callback defence (wrong sender, a pool calling outside its swap, wrong or
  another fork's selector, replay, partial fill, sign flip, missing callback); configuration
  checks; and a split route through Lunya and a V3 pool on the executor with one fee. Live,
  pre-deployment: `LiveLunyaHarness` created the adapter inside `eth_call` against both live
  Lunya pools (USDC/EURC, cirBTC/USDC): 16 of 16 swaps, both directions, paid exactly the
  pool's own quote. The router's Lunya model matched the pools on 89 of 89 live samples.
- Source verified on arc.etherscan.io (all four).
