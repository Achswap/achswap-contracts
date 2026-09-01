# achswap-dex

Build and deployment harness for the AchSwap V2 and V3 forks in `../v2` and
`../v3`. It exists because those trees cannot be built as shipped:

- They import `@achswap/lib`, `@achswap/v2-core` and `@achswap/v3-core`, which
  are renamed forks of the `@uniswap/*` packages and are not published to npm.
- V2 core is solc `0.5.16`, V2 periphery `0.6.6`, V3 core and periphery `0.7.6`,
  each with different optimizer settings. The original projects use three
  separate toolchains (waffle for V2, Hardhat for V3).

Nothing in `../v2` or `../v3` is copied or rewritten. This project points at
those trees through directory junctions and reproduces each project's upstream
compiler settings, so the compiled contracts are the canonical Uniswap logic.

## Layout

`contracts/` and `node_modules/@achswap/` contain only junctions:

| Junction | Target | solc |
|---|---|---|
| `contracts/v2-core` | `../v2/contracts` | 0.5.16 |
| `contracts/v2-periphery` | `../v2/periphery/contracts` | 0.6.6 |
| `contracts/v3-core` | `../v3/contracts` | 0.7.6, `runs=800` |
| `contracts/v3-periphery` | `../v3/periphery/contracts` | 0.7.6, `runs=1000000` |
| `node_modules/@achswap/lib` | `node_modules/@uniswap/lib` | — |
| `node_modules/@achswap/v2-core` | `../v2` | — |
| `node_modules/@achswap/v3-core` | `../v3` | — |

Hardhat picks the compiler per file from its pragma; `overrides` in
`hardhat.config.js` restore the per-contract optimizer settings that the
upstream projects use.

### Recreating the junctions

`npm install` does not create them. From PowerShell:

```powershell
$repo = "C:\Users\Asif\achswap-contracts"
$nm   = "$repo\achswap-dex\node_modules"
$c    = "$repo\achswap-dex\contracts"
New-Item -ItemType Directory -Force -Path "$nm\@achswap" | Out-Null
New-Item -ItemType Junction -Path "$nm\@achswap\lib"     -Target "$nm\@uniswap\lib"
New-Item -ItemType Junction -Path "$nm\@achswap\v2-core" -Target "$repo\v2"
New-Item -ItemType Junction -Path "$nm\@achswap\v3-core" -Target "$repo\v3"
New-Item -ItemType Junction -Path "$c\v2-core"      -Target "$repo\v2\contracts"
New-Item -ItemType Junction -Path "$c\v2-periphery" -Target "$repo\v2\periphery\contracts"
New-Item -ItemType Junction -Path "$c\v3-core"      -Target "$repo\v3\contracts"
New-Item -ItemType Junction -Path "$c\v3-periphery" -Target "$repo\v3\periphery\contracts"
```

## Init code hashes

This is the part of a Uniswap fork that most often ships broken.

`AchSwapV2Library.pairFor` and `PoolAddress.POOL_INIT_CODE_HASH` embed the
creation-code hash of the pair and pool as compile-time constants and use them
for CREATE2 address derivation. Renaming the contracts changes those hashes, so
the stock Uniswap values do not apply to this fork. When a constant is stale
every router, quoter and position-manager lookup resolves to an address with no
code — the failure is silent at deploy time and total at swap time.

Current values for this build:

| Library | Constant |
|---|---|
| `AchSwapV2Library.pairFor` | `0xb91ebce8a4385505f5072c73d4254fa507da60cf1049e290fdd6c2ab72ad41a8` |
| `PoolAddress.POOL_INIT_CODE_HASH` | `0x86a79abdb3735ffdb1ded2e8eb23e704e9d72d535c11d5462cafaa7cb269cc85` |

After any change to fork sources or compiler settings:

```bash
npm run compile
npm run init-hash        # recompute and compare against the source constants
```

If `init-hash` reports a mismatch, update the constant in the named source file
and recompile. Then confirm against a live factory (costs nothing — it uses
`staticCall` on `createPair` / `createPool`):

```bash
npx hardhat run scripts/verify-create2.js --network arcMainnet
```

## Deploying

Credentials come from `../v4/.env` (`PRIVATE_KEY`, `ARC_RPC_URL`); an optional
local `.env` overrides them.

```bash
npm run deploy:v2:arcmain
npm run deploy:v3:arcmain
```

Both scripts write a record to `deployments/` containing every creation
transaction, block, gas figure, creation- and runtime-code hash, constructor
arguments and compiler settings, and both refuse to overwrite an existing record
unless `OVERWRITE_DEPLOYMENT=true`.

### Options

| Variable | Default | Effect |
|---|---|---|
| `ACHSWAP_V2_WETH` / `ACHSWAP_V3_WETH` | `0x8bcE...937f` | WETH address. Defaults to Uniswap's `UnsupportedProtocol`, which reverts on every call, so no `*ETH*` router path can be taken. |
| `ACHSWAP_V2_FEE_TO_SETTER` | deployer | V2 `feeToSetter`. |
| `ACHSWAP_V3_EXTRA_FEE_TIERS` | `100:1` | Extra `fee:tickSpacing` pairs enabled after deploy. The constructor already enables 500/3000/10000. |
| `DEPLOY_POSITION_DESCRIPTOR` | `false` | Deploy `NFTDescriptor` + `NonfungibleTokenPositionDescriptor`. Off by default: about 6.5M extra gas for `tokenURI` artwork only. |
| `ARC_GAS_PRICE_GWEI` | `20` | Arc's base fee floor. At the floor a legacy transaction pays no priority tip. |
| `OVERWRITE_DEPLOYMENT` | `false` | Allow replacing an existing deployment record. |

## Other scripts

- `scripts/compare-uniswap.js` — diffs the compiled artifacts against Uniswap's
  live Arc deployment. The forks match byte-for-byte in length and differ only
  in rebranded strings and the init-code constants, which is the expected
  signature of a rename-only fork.
- `scripts/init-code-hash.js` — recomputes both hashes and prints deployable
  contract sizes against the 24576-byte EIP-170 limit.
- `scripts/verify-create2.js` — proves deployed factories and periphery
  libraries derive the same addresses.

## Deployed on Arc Mainnet

See `deployments/arcMainnet-achswap-v2.json`,
`deployments/arcMainnet-achswap-v3.json`, and the Arc Mainnet section of
`../CONTEXT.md`.
