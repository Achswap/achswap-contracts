# AchSwap V2 Deployment

This folder is a fork of `AchSwap/v2-core` + `AchSwap/v2-periphery` for AchSwap on Arc Testnet (chain `5042002`). Core contracts remain under `contracts/` (Factory, Pair, ERC20). Periphery contracts (Router02, Router01, WETH9, Migrator, libraries) are vendored under `periphery/contracts/`.

## Layout

- `contracts/` — V2 core (fork of `v2-core`)
  - `AchSwapV2Factory.sol` — CREATE2 factory, `feeTo` / `feeToSetter`
  - `AchSwapV2Pair.sol` — pair with `mint/burn/swap/skim/sync`, `MINIMUM_LIQUIDITY = 1000`
  - `AchSwapV2ERC20.sol` — LP share with EIP-712 `permit`
  - `interfaces/` — `IAchSwapV2Factory`, `IAchSwapV2Pair`, `IAchSwapV2ERC20`, `IAchSwapV2Callee`
  - `libraries/` — `UQ112x112`, `Math`
  - `test/` — test helpers
- `periphery/` — V2 periphery (fork of `v2-periphery`)
  - `contracts/AchSwapV2Router02.sol` — fee-on-transfer-aware router (the model AchSwap aggregator uses)
  - `contracts/AchSwapV2Router01.sol` — legacy router
  - `contracts/interfaces/` — `IAchSwapV2Router02`, `IWETH`, etc.
  - `contracts/libraries/` — `AchSwapV2Library`, `SafeMath`, `TransferHelper`
  - `contracts/test/` — `WETH9.sol`, `ERC20.sol`

Upstream remotes (for provenance, `.git` removed for monorepo tracking):
- core: `https://github.com/AchSwap/v2-core.git` (branch `master`, commit `6a9e7c9`)
- periphery: `https://github.com/AchSwap/v2-periphery.git` (commit `ed24991`)

## Contracts / Roles

- `AchSwapV2Factory` — deploys pairs via `createPair(tokenA,tokenB)`, tracks `getPair` / `allPairs`
- `AchSwapV2Pair` — AMM `x*y=k` with `0.3%` fee (`feeTo` split), `swap` callback support
- `AchSwapV2Router02` — stateless router that quotes and routes through factory pairs; used by `AchV2Adapter` / `AchV2NativeTokenAdapter` in `achswap-agg`

## ARC Testnet Deployment (from `achswap-agg/deployments/arcTestnet-aggregator-v3.json`)

- `V2 Factory` — `0x7cC023C7184810B84657D55c1943eBfF8603B72B`
- `V2 Router (fee-on-transfer model)` — `0xB92428D440c335546b69138F7fAF689F5ba8D436`
- `WUSDC (wrapped native, 18 decimals)` — `0xDe5DB9049a8dd344dC1B7Bbb098f9da60930A6dA`
- `AchV2Adapter` — `0xE7f8FB2A0A41b13d5e5D7358a5Ba9aC3B1064f64` (in `achswap-agg`)
- Liquidity domain (quote engine) — `0xf705f3156c0a30b622b9589cfe2d393535599a5ec278ef78fd2c0cdaeb8aec52`
- Fee: 5 bps via `AchFeeController` (`0x83A818d52239F035fE1A0654b76440d74607227d`), max 15 bps

Native Arc USDC is the gas token (18-decimal EVM value, 6-decimal canonical interface `0x3600...`). `periphery/contracts/test/WETH9.sol` is *not* used on Arc; `WUSDC` above is the wrapped native.

## ARC Mainnet Deployment (chain `5042`)

Built and deployed from `achswap-dex/` (see `achswap-dex/README.md`), which
compiles this tree unchanged with its original compiler settings.

- `AchSwapV2Factory` — `0x7306Ce4B90E950cA699B298cc0a98465a16b03B2`
- `AchSwapV2Router02` — `0x688f261FEFD08E223Acdc1FbDA128B97A86C9435`
- `WETH` — `0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f` (Uniswap's `UnsupportedProtocol`)
- `AchV2NativeTokenAdapter` — `0xe3d1a9Bb357b9bF240030be6A099d1fD462aF411` (aggregator index 3, mask 8)
- Liquidity domain — `0xcfc341e7bae7a13e9e6c8b9e5fee138c208e1e9ccc20d01cb24362622395a790`
- Record — `achswap-dex/deployments/arcMainnet-achswap-v2.json`

`WETH` is deliberately `UnsupportedProtocol`, matching Uniswap's own Arc
deployment: every `*ETH*` router entry point reverts. Arc native USDC is
normalised by `AchV2NativeTokenAdapter` against the canonical `0x3600...`
interface at a fixed `1e12` scale, so no wrapper is deployed or needed.

### Pair init code hash (must stay in sync)

Renaming `UniswapV2Pair` to `AchSwapV2Pair` changes the pair creation bytecode,
so the stock Uniswap constant in `AchSwapV2Library.pairFor` was wrong for this
build. It is now:

```text
0xb91ebce8a4385505f5072c73d4254fa507da60cf1049e290fdd6c2ab72ad41a8
```

If the core sources or compiler settings change, this constant must be
regenerated or every router call will target an address with no code:

```bash
cd achswap-dex && npm run init-hash
```

`achswap-dex/scripts/verify-create2.js` proves the deployed factory agrees with
the library derivation. It uses `staticCall`, so it costs nothing to run.

No liquidity has been added on mainnet yet, so the aggregator correctly quotes
zero from this source.

## Build / Test

Core (`v2-core`) originally uses `waffle` + `solc 0.5.16` (`.waffle.json`):

```bash
cd v2
npm install
npm run compile   # waffle .waffle.json
npm test
```

Periphery (`v2/periphery`) uses `solc 0.6.6`:

```bash
cd v2/periphery
npm install
npm run compile
npm test
```

AchSwap aggregator consumes the deployed factory/router via `AchV2Adapter`. See `achswap-agg/src/AchV2Adapter.sol` and `achswap-agg/scripts/`.

## License

Core and periphery are `GPL-3.0-or-later` per upstream `LICENSE` files (`v2/LICENSE`, `v2/periphery/LICENSE`).
