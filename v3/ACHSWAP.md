# AchSwap V3 Deployment

This folder is a fork of `AchSwap/v3-core` + `AchSwap/v3-periphery` for AchSwap on Arc Testnet (chain `5042002`). Core contracts remain under `contracts/` (Factory, Pool, PoolDeployer). Periphery contracts (SwapRouter, Quoter, NonfungiblePositionManager, etc.) are vendored under `periphery/contracts/`.

## Layout

- `contracts/` — V3 core (fork of `v3-core`)
  - `AchSwapV3Factory.sol` — `createPool(tokenA,tokenB,fee)` with `feeAmountTickSpacing[fee]`, `owner` / `setOwner`
  - `AchSwapV3Pool.sol` — concentrated-liquidity pool (`swap/mint/burn/collect/flash`)
  - `AchSwapV3PoolDeployer.sol` — CREATE2 deployer for pools
  - `interfaces/` — `IAchSwapV3Factory`, `IAchSwapV3Pool`, `IAchSwapV3PoolDeployer`, callbacks
  - `libraries/` — `Tick`, `TickBitmap`, `Position`, `Oracle`, `SwapMath`, `LiquidityMath`, etc.
  - `NoDelegateCall.sol` — pool security helper
- `periphery/` — V3 periphery (fork of `v3-periphery`, rebranded AchSwap)
  - `contracts/AchSwapV3Router.sol` (prev. `SwapRouter.sol`) — AchSwap V3 router, exact-input/output (legacy deadline-bearing, the model AchSwap uses)
  - `contracts/interfaces/IAchSwapV3Router.sol` (prev. `ISwapRouter`), `IAchSwapV3Quoter`, `IAchSwapV3QuoterV2`
  - `contracts/NonfungiblePositionManager.sol` — LP position NFT manager
  - `contracts/lens/` — `AchSwapV3Quoter.sol` (prev. `Quoter`), `AchSwapV3QuoterV2` (prev. `QuoterV2`), `TickLens`, `AchSwapInterfaceMulticall`
  - `contracts/libraries/` — `Path`, `PoolAddress`, `CallbackValidation`, `LiquidityAmounts`, etc.
  - `contracts/base/` — `PeripheryPayments`, `Multicall`, `SelfPermit`
  - `contracts/test/MockTimeAchSwapV3Router.sol` (prev. `MockTimeSwapRouter`)

Upstream remotes (for provenance, `.git` removed for monorepo tracking):
- core: `https://github.com/AchSwap/v3-core.git` (branch `main`, commit `d0831dc`)
- periphery: `https://github.com/AchSwap/v3-periphery.git` (commit `0682387`)

## Contracts / Roles (AchSwap-branded)

- `AchSwapV3Factory` (prev. `UniswapV3Factory`) — owner-controlled fee-tier registry (`100/500/3000/10000` + `100000` custom), pool deployer
- `AchSwapV3Pool` (prev. `UniswapV3Pool`) — concentrated `sqrtPriceX96` pool with ticks, oracles, flash loans
- `AchSwapV3PoolDeployer` (prev. `UniswapV3PoolDeployer`) — CREATE2 deployer
- `AchSwapV3Router` (prev. `SwapRouter`) — AchSwap Router V3, multicall router for `exactInputSingle` / `exactInput`; `AchV3Adapter` (legacy model) calls this
- `AchSwapV3Quoter` / `AchSwapV3QuoterV2` (prev. `Quoter` / `QuoterV2`) — off-chain quote helpers (reverts with quote)
- Callbacks: `IAchSwapV3SwapCallback` (prev. `IUniswapV3SwapCallback`), `IAchSwapV2Callee` uses `achSwapV2Call`

AchSwap adapters: `AchV3Adapter` (legacy deadline structs), `AchV3Router02Adapter` (SwapRouter02 no-deadline), and Arc-native variants. Live deployment uses `AchV3Adapter` with legacy model.

## ARC Testnet Deployment (from `achswap-agg/deployments/arcTestnet-aggregator-v3.json`)

- `V3 Factory` — `0x65fa500712D451b521bA114a4D3962565969F06a`
- `V3 Router (legacy deadline model)` — `0x8ceD4213F72dEB449a9e2D9855bDF4b9e2e913B6`
- `V3 Quoter` — `0xcC3d26f4811B6861cD8fD2BC547629D6701c6F5F`
- `WUSDC (wrapped native, 18 decimals)` — `0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA`
- `AchV3Adapter` — `0xAe58Fd3e5aC653d3634B961B8281144EB22FB40c` (in `achswap-agg`)
- Liquidity domain (quote engine) — `0x6132791d0ea7ef6c1a1c8a457b969638e95e1d658441a1c5d3cc004e33fffa40`
- Fee tiers active: `100, 500, 3000, 10000, 100000`
- Fee: 5 bps via `AchFeeController` (`0x83A818d52239F035fE1A0654b76440d74607227d`), max 15 bps

Arc canonical native interface `0x3600000000000000000000000000000000000000` (6 decimals) vs `WUSDC` 18 decimals is `1e12` scaled; Arc-native adapters are separate deployments.

## ARC Mainnet Deployment (chain `5042`)

Built and deployed from `achswap-dex/` (see `achswap-dex/README.md`), which
compiles this tree unchanged with its original compiler settings (core
`runs=800`, periphery `runs=1000000`, `bytecodeHash: none`, evm `istanbul`).

- `AchSwapV3Factory` — `0xc8a9285dcFfe2f2f9F29a1cEDC3DCc15091f9B60`
- `AchSwapV3Router` — `0x7c439b8Cc0C63b28Ab42DcA3c7899c004Ff5BC7f`
- `AchSwapV3QuoterV2` — `0x055Fd3fA7bcEdA2c2Ef237175E023bee0b3da5e9`
- `NonfungiblePositionManager` — `0x91C1F5b362B52352ef720F74a3CD21A4dff70a28`
- `WETH9` — `0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f` (Uniswap's `UnsupportedProtocol`)
- `AchV3NativeTokenAdapter` — `0x600e6fA2CC9367e1624203C488B00f6505E86fcF` (aggregator index 4, mask 16)
- Liquidity domain — see `achswap-dex/deployments/arcMainnet-achswap-v3.json`
- Fee tiers active: `100, 500, 3000, 10000` (`100` enabled post-deploy to match Uniswap on Arc)

This tree ships the legacy deadline-bearing `SwapRouter` (`AchSwapV3Router`),
not `SwapRouter02`, so the aggregator registers it with the `legacy` calldata
model. Uniswap's own Arc V3 router *is* SwapRouter02 and uses the `router02`
model; both models are supported by the adapter layer.

`NonfungiblePositionManager` was deployed with a zero token descriptor, which
leaves every function working except `tokenURI`. Redeploy with
`DEPLOY_POSITION_DESCRIPTOR=true` to include `NFTDescriptor` plus
`NonfungibleTokenPositionDescriptor` (about 6.5M additional gas).

### Pool init code hash (must stay in sync)

Renaming `UniswapV3Pool` to `AchSwapV3Pool` changes the pool creation bytecode,
so the stock Uniswap constant in `PoolAddress.POOL_INIT_CODE_HASH` was wrong for
this build. It is now:

```text
0x86a79abdb3735ffdb1ded2e8eb23e704e9d72d535c11d5462cafaa7cb269cc85
```

Every periphery contract — router, quoter and position manager — derives pool
addresses from this constant. If the core sources or compiler settings change,
regenerate it or all three break at once:

```bash
cd achswap-dex && npm run init-hash
```

`achswap-dex/scripts/verify-create2.js` proves the deployed factory agrees with
the library derivation across all four fee tiers, using `staticCall` only.

No liquidity has been added on mainnet yet, so the aggregator correctly quotes
zero from this source.

## Build / Test

Core (`v3-core`) uses Hardhat + `solc 0.7.6`:

```bash
cd v3
npm install
npm run compile   # hardhat compile
npm test
```

Periphery (`v3/periphery`) uses Hardhat as well:

```bash
cd v3/periphery
npm install
npm run compile
npm test
```

AchSwap aggregator consumes the deployed factory/router/quoter via `AchV3Adapter`. See `achswap-agg/src/AchV3Adapter.sol`, `AchV3Router02Adapter.sol` and `achswap-agg/scripts/`.

## License

- Core: `BUSL-1.1` (see `v3/LICENSE`)
- Periphery: `GPL-2.0-or-later` (see `v3/periphery/LICENSE`)
