# AchSwap Mainnet Contract Addresses

Network: **Arc Mainnet**, chain ID `5042`.
Deployer / admin / fee recipient: `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`.
Release: `2026-07-production-aggregator-v3` (aggregator schema `3`).
Deployment records: `achswap-agg/deployments/arcMainnet-aggregator-v3.json`,
`achswap-dex/deployments/arcMainnet-achswap-v2.json`,
`achswap-dex/deployments/arcMainnet-achswap-v3.json`.

Explorer links below point at the official explorer (`explorer.arc.io`).

## Verification status (2026-09-30)

All 38 AchSwap contract addresses on Arc Mainnet (including the direct-pool adapters 14/15/16 and the Lunya adapter 17) are source-verified on
https://arc.etherscan.io. That covers the V2/V3 forks, the aggregator core, the active
adapters, the periphery, the route executor and its adapters, and all three sponsored
executors. The check was a live Etherscan `getsourcecode` for every address; results
are in `achswap-agg/reports/etherscan-verification-2026-09-30.json`.
The 2026-09-30 additions were AchSponsoredExecutorV3, AchMultiHopRouter and the
retired v2/v1 sponsored executors. Each input was first compiled and matched against
its deployment transaction byte for byte. The multi-hop router and v2 executor
were compiled from LF sources, while this checkout is CRLF; the v1 source was never
committed. Their exact inputs are in `achswap-agg/reports/verification-inputs/`.

### Earlier status (2026-09-17)

The original 19 contracts show source + ABI on the explorer:
**13 full match**, **6 partial match**.
The six partials are exactly the solc-`0.7.6` / `bytecodeHash:none` V3-fork
contracts (factory, router, quoter, position manager, TickLens, migrator).
Their submitted Standard JSON inputs reproduce the on-chain creation bytecode
byte-for-byte (verified locally), so the partial grade is an explorer-side
limitation in legacy-solc metadata handling, not a data problem.

On 2026-09-17 UnitFlow V3 was redeployed and the aggregator migrated from slot 10
(`0x93379541341480be03aE3E180B33cbF80E3453C3`) to slot 11
(`0xa780116bF3De4F4894A3b925bA0DC39201DEf391`); the new adapter is bytecode-hash
recorded in `achswap-agg/deployments/arcMainnet-unitflow_v3-factory-migration.json`
and is now source-verified (see above).

## AchSwap V2 fork

| Contract | Address | Explorer |
|---|---|---|
| AchSwapV2Factory | `0xb0C2B0acb9c13079dDd871eDaF43Aabf6e88C530` | https://explorer.arc.io/address/0xb0C2B0acb9c13079dDd871eDaF43Aabf6e88C530 |
| AchSwapV2Router02 | `0x52FE40c00530db2e43d01652f903870571A14AFD` | https://explorer.arc.io/address/0x52FE40c00530db2e43d01652f903870571A14AFD |

Constructor args: factory → `feeToSetter = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`;
router → `(factory 0xb0C2B0acb9c13079dDd871eDaF43Aabf6e88C530, WETH 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f)`.
Compiler: core solc `0.5.16`, periphery solc `0.6.6`, optimizer enabled runs `999999`, evmVersion `istanbul`.
Deployment txs: factory `0x4fc486a3c79b8c787b9ce8fe5759e076fd04e898d9d8aca8ca0bd83e7a47c5e2` (block `18669693`);
router `0x20fbd300d947fc67dcfce1acf3b697cf42fe44780f375e26d47798429ebec972` (block `18669701`).
`pairInitCodeHash`: `0x52bc3a9ede21654ca0b4595b6a2a4d0a825464a29dd5ec4a065bed4d6a82a5b0`.

## AchSwap V3 fork (`legacy` router model)

| Contract | Address | Explorer |
|---|---|---|
| AchSwapV3Factory | `0xaE54BF4C8078BaAAf7e17f8e01659Ea470a989FC` | https://explorer.arc.io/address/0xaE54BF4C8078BaAAf7e17f8e01659Ea470a989FC |
| AchSwapV3Router | `0xEA0129203FBB99ebEea3f78B2d05b924f17FB556` | https://explorer.arc.io/address/0xEA0129203FBB99ebEea3f78B2d05b924f17FB556 |
| AchSwapV3QuoterV2 | `0x659Da32F3F10566bDB6B55Ad84c182f1D00Ba058` | https://explorer.arc.io/address/0x659Da32F3F10566bDB6B55Ad84c182f1D00Ba058 |
| NonfungiblePositionManager | `0x96366824D9240209cD236F5396054255ad1f5AA2` | https://explorer.arc.io/address/0x96366824D9240209cD236F5396054255ad1f5AA2 |
| TickLens | `0x0e981987Aca4ed06A256F1fC7A2c98DDAcc52E69` | https://explorer.arc.io/address/0x0e981987Aca4ed06A256F1fC7A2c98DDAcc52E69 |
| V3Migrator | `0xE6395F899564D7D39Fe81D1EDa8b1680E5E396fa` | https://explorer.arc.io/address/0xE6395F899564D7D39Fe81D1EDa8b1680E5E396fa |

Constructor args: factory → none; router / quoter → `(factory 0xaE54BF4C8078BaAAf7e17f8e01659Ea470a989FC, WETH9 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f)`;
position manager → `(factory, WETH9, tokenDescriptor 0x0000000000000000000000000000000000000000)`;
TickLens → none; migrator → `(factory, WETH9, positionManager 0x96366824D9240209cD236F5396054255ad1f5AA2)`.
Compiler: core solc `0.7.6` optimizer runs `800`; periphery default runs `1000000`;
position manager runs `2000`; evmVersion `istanbul`, metadata `bytecodeHash: none` throughout.
Fee tiers enabled: `100 / 500 / 3000 / 10000`.
`tokenDescriptor` is `null` (zero address) — every function works except `tokenURI`.
`poolInitCodeHash`: `0x86a79abdb3735ffdb1ded2e8eb23e704e9d72d535c11d5462cafaa7cb269cc85`.
Deployment txs: factory `0x37c95a6e267e0c572177f9ab0313f2b8e8b24b1410800d5dcbf61ae21fcbaa13` (`18669886`);
router `0x9b622d2c2b222c4836816d53db9ea6eee562e9f3b42b1d953aa81483a2fa38a8` (`18669896`);
quoter `0xa825fdbcd51615e067cd188ad51133cf5fa8132f47b6b3309d0e3e437f40b894` (`18669903`);
position manager `0x0c7cd85cde14d1fa91b2cbe8ea31b11da1bcd9e3611db43bd98b2c98cbe6e219` (`18669909`);
TickLens `0xac8323561b525f4f097de0e0f8fa865b2cb9da50e535ff1cd57bef5aa7fa6d89` (`18670020`);
migrator `0x4b5ab5ef370bf17fde3d109d65e81093eec5d8fe5fa645447acc25e918219a14` (`18670026`).

## Aggregator core (solc `0.8.24`, optimizer `200`, evmVersion `cancun`, via-IR)

| Contract | Address | Explorer |
|---|---|---|
| AchFeeController | `0x98a90461f0D4E442914A0848faC7c1fd1630D189` | https://explorer.arc.io/address/0x98a90461f0D4E442914A0848faC7c1fd1630D189 |
| AchVault | `0x4b31cf5a5Ce8cC3C7fB3DcCA244eeE5F6Bd72CAa` | https://explorer.arc.io/address/0x4b31cf5a5Ce8cC3C7fB3DcCA244eeE5F6Bd72CAa |
| AchQuoteEngine | `0x07A2583092711D15dd9C854C7ec21f8fD5819285` | https://explorer.arc.io/address/0x07A2583092711D15dd9C854C7ec21f8fD5819285 |
| AchExecutionRouter | `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA` | https://explorer.arc.io/address/0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA |
| AchSwapGasless (legacy direct-pool gasless) | not deployed; gasless runs through AchSponsoredExecutorV3 below | — |

Constructor args: fee controller → `(initialFeeRecipient 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11)`;
vault → none; quote engine → `(feeController 0x98a90461f0D4E442914A0848faC7c1fd1630D189)`;
execution router → `(quoteEngine 0x07A2583092711D15dd9C854C7ec21f8fD5819285, vault 0x4b31cf5a5Ce8cC3C7fB3DcCA244eeE5F6Bd72CAa, feeController 0x98a90461f0D4E442914A0848faC7c1fd1630D189)`.
Deployment txs: fee controller `0x8c57f41bf03a54e8e380845d6bdf00abc83d2da1bbf439e7b06fe3863969fae0` (`18670285`);
vault `0x3b319e45307e67b77a212e1cebc2ca07fac6a8be97a768cbeea4c561cf1007f3` (`18670290`);
quote engine `0xe504752d8eb417e486b37c636d81085887e1b6cd4a2eb850b89098a839251918` (`18670314`);
execution router `0x5fe442a286aa30004cab8c4a96a8fc84d5d2c6489d255585a246442fb423a839` (`18670332`).
Fee: 5 bps initial, 15 bps immutable max. `AchSwapGasless` intentionally not deployed on mainnet.

## Adapters (all `arc-native`, native asset `0x3600000000000000000000000000000000000000`, scale `1e12`)

| Idx | Mask | Source | Adapter contract | Address | Explorer |
|---|---|---|---|---|---|
| 0 | 1 | Uniswap V2 | AchV2NativeTokenAdapter | `0xe44Af61361C865F57d8dD01e23F4A1345e4D8295` | https://explorer.arc.io/address/0xe44Af61361C865F57d8dD01e23F4A1345e4D8295 |
| 7 | 128 | Uniswap V3 | AchV3Router02NativeTokenAdapter | `0x0b5e9c5c603b310563AD6f91A2817f49148221fe` | https://explorer.arc.io/address/0x0b5e9c5c603b310563AD6f91A2817f49148221fe |
| 2 | 4 | Uniswap V4 | AchV4Adapter | `0xB131a72daa17c072Ea7819E60991F22b4B8D7063` | https://explorer.arc.io/address/0xB131a72daa17c072Ea7819E60991F22b4B8D7063 |
| 3 | 8 | AchSwap V2 | AchV2NativeTokenAdapter | `0x4d6F3B4F9d458D721545b2B870C59A7649304d6b` | https://explorer.arc.io/address/0x4d6F3B4F9d458D721545b2B870C59A7649304d6b |
| 8 | 256 | AchSwap V3 | AchV3NativeTokenAdapter | `0x121091C3748AD9e14d8d60c69e8943fE7d1f27Fd` | https://explorer.arc.io/address/0x121091C3748AD9e14d8d60c69e8943fE7d1f27Fd |
| 9 | 512 | Synthra V3 | AchV3Router02NativeTokenAdapter | `0x573d00726A0d1308fEf99d330acC6152a17B1a11` | https://explorer.arc.io/address/0x573d00726A0d1308fEf99d330acC6152a17B1a11 |
| 11 | 2048 | UnitFlow V3 | AchV3LegacyQuoterNativeTokenAdapter | `0xa780116bF3De4F4894A3b925bA0DC39201DEf391` | https://explorer.arc.io/address/0xa780116bF3De4F4894A3b925bA0DC39201DEf391 |

Standalone (separate deployment record `achswap-agg/deployments/arcMainnet-arc-native-adapter.json`,
`AchArcNativeUsdcAdapter`, full match ✅):

| Contract | Address | Explorer |
|---|---|---|
| AchArcNativeUsdcAdapter | `0x097d6546db9fba2F908A88eE30FC870eb55fde90` | https://explorer.arc.io/address/0x097d6546db9fba2F908A88eE30FC870eb55fde90 |

Constructor args: `(usdc 0x3600...0000, v2Router 0x52FE40c00530db2e43d01652f903870571A14AFD, v3SwapRouter 0xEA0129203FBB99ebEea3f78B2d05b924f17FB556, v3PositionManager 0x96366824D9240209cD236F5396054255ad1f5AA2, aggregator 0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA)`.
Compiler: solc `0.8.24`, optimizer `200`, evmVersion `cancun`, via-IR.
Deployment tx `0x02112c13d7878582fe311f404e92b00016239c94587608751d5428da25c5698b` (block `18781997`).

Constructor args (router, factory, [quoter,] native asset, scale):
- Uniswap V2: `(0x1f7d7550B1b028f7571E69A784071F0205FD2EfA, 0x89e5DB8B5aA49aA85AC63f691524311AEB649eba, 0x3600...0000, 1000000000000)`, fee-on-transfer model.
- Uniswap V3: `(0x53BF6B0684Ec7eF91e1387Da3D1a1769bC5A6F77, 0xf0db7b58379503491d857dB50AC9ece64c653918, 0x7DfD4F31be6814D2906BDE155c3e1B146EAc1468, 0x3600...0000, 1000000000000)`, router02 model.
- Uniswap V4: `(poolManager 0x8366a39CC670B4001A1121B8F6A443A643e40951)`.
- AchSwap V2: `(0x52FE40c00530db2e43d01652f903870571A14AFD, 0xb0C2B0acb9c13079dDd871eDaF43Aabf6e88C530, 0x3600...0000, 1000000000000)`, fee-on-transfer model, tx `0x2221f0d8bd17647a79cd407668446b97a9efb7aa40ca494c6b2901044cb50ede` (`18670461`).
- AchSwap V3: `(0xEA0129203FBB99ebEea3f78B2d05b924f17FB556, 0xaE54BF4C8078BaAAf7e17f8e01659Ea470a989FC, 0x659Da32F3F10566bDB6B55Ad84c182f1D00Ba058, 0x3600...0000, 1000000000000)`, legacy model, tx `0xdffd5ee08b0af9227a9dd8e21005713b796858b94b9c057c14f2def8f613b948` (`18670537`).
- Synthra V3: `(0xa50eDe66a573eE5bB37E28AF5789B76aE5FEb828, 0x6307fc239C7964942c1BfFE51930E55606619c74, 0x9c179A7335B3fc841F59Aa6a62daf6d5c61b65D7, 0x3600...0000, 1000000000000)`, router02 model, tx `0x96f2482b9325996970fd68509c95dcc0a09e439c13e2b9070a849fc37cab0794` (`19940191`).
- UnitFlow V3: `(0x6fD8351b9596C1F0b2f2479BfA6A171cb3d0f410, 0x5bfBCeb73d39F722B1cB83fD2F11736b28c1Be6d, 0x5AF6E89F0960Ff375AF84d9911D8153ef6240E34, 0x3600...0000, 1000000000000)`, legacy router + legacy quoter model, adapter deploy tx `0xcba7f1c1174e1ca48a2a6cb765a906f7723419af98d1bedcb366b70520ffb3ea` (`21331568`), registration tx `0x96e7fadf233117142a40499b83a53b685e7bec7d5a293a549a4ad0c0a5ea5234`, old slot 10 deactivation tx `0x8ca696c024efd4c64abfd9c69cd65e5e848d431ce9c5f23fe21a5b57a010b675`. Prior deployment (slot 10) used router `0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6`, factory `0xc9719bF56c4C22BaA1549885B03F38a04897ff10`, quoter `0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08`.
Primary adapter deployment txs: V2 `0x4b1c7eb8b42f85dc97b167b3ca719f169efd3b46542b27b47847f5ab2cd68234` (`18670296`);
V3 `0x34b0eca6367aa40d750956d3ef7216f118d24b0d9c81e94a0a0233ded6f06083` (`18670301`);
V4 `0xa5e0ebe0afeadc6bc9a955e586a932c46936b6babb1a9103a58150fb8f3be2da` (`18670308`).

## Route executor and indexed router (solc `0.8.24`, optimizer `200`, evmVersion `cancun`, via-IR)

`AchRouteExecutor` executes plans built by the off-chain indexed router (`achswapv3-sponsored/router/`):
independent branches of typed steps (splits and multi-hop across sources), one protocol fee on the
measured final output, the user's net minimum enforced on chain.

| Contract | Address | Notes |
|---|---|---|
| AchRouteExecutor | `0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8` | 25 bps protocol fee to Safe `0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0`, fee config v1 |

| Adapter id | Contract | Address | Status |
|---:|---|---|---|
| 1 | Uniswap V2 router adapter | `0x6E09bA0f592B5b5FCf68345543fC14493D248006` | active |
| 3 | Uniswap V4 adapter (allowlisted hooks) | `0xC3d0C39A45db9f5Cae45015d290533Ddbbf9E4d5` | active |
| 4 | AchSwap V2 router adapter | `0x50aE6e6D358167b252186d400f0449f6823A7144` | active |
| 8 | Uniswap V3 router adapter | `0x87B23C9160F919ef5AcCB156740bB2d33Cb44F35` | active |
| 9 | AchSwap V3 router adapter | `0x536598BA24D45597c36E0D93D37E3220258fe1BB` | active |
| 10 | Synthra V3 router adapter | `0x377e0233C3279812C29eDCef086664cc210269B5` | active |
| 12 | UnitFlow V3 router adapter | `0xf808A11DFa2D9488f815Fe1Da64e274aba053B6D` | active |
| 13 | Arc native/USDC alias | `0x4c736E45d92b49Bc998D5407B63F4cd818809460` | active |
| 14 | AchV2PairExecutionAdapter (direct V2 pairs) | `0x2D3C6053E69c130a868e82Dbf3833fBeF9fE7C63` | scheduled, activatable after 2026-10-02 08:56 UTC |
| 15 | AchV3PoolExecutionAdapter (direct V3 + Slipstream pools) | `0x62a4dcb6D7cbD6eC0d43565dBfd18D4431c3a58f` | scheduled, activatable after 2026-10-02 08:56 UTC |
| 16 | AchV4HookExecutionAdapter (V4, any hook, owner deny-list) | `0x04732F7ACED4ddb0dfa4e10Af02356b8a2b17f61` | scheduled, activatable after 2026-10-02 08:56 UTC |
| 17 | AchLunyaPoolExecutionAdapter (direct Lunya pools) | `0xEB4b84fFa5943b3b9904a4c78fC712f476C52b36` | scheduled, activatable after 2026-10-02 16:01 UTC |

Direct-pool adapters (2026-09-30): deploy txs `0x90ab58ca9b0c9f7ca38661512c5aed23b6597fdbf907278022a0c0e4a1911f05` (14, block 23513909),
`0x32cb45539cd8ea9dd10de39dc70409d028560698a023dba04356e9c189ff76a3` (15, block 23513914),
`0x2c369a7f393a07695385e085deaf7a5ad875a2de93656c62fda5d1735b13d710` (16, block 23513918);
schedule txs `0x9c5daee630165be09f7e8e5bdd1f3b18e9b614de66eb082ceafbb12af56737d1`, `0x96b1b2ec32d2cf555f873d21d5c68515af806696b79e1a73ba7cbb4ad6874209`,
`0xead095f34ce155640c32e1e43c8674c68cbcd6a1a2e0654893d13919131c6b06`. Runtime bytecode equals the artifact (immutables masked).
Factories, fees and callback selectors (fingerprinted on live pools) are in `achswap-agg/scripts/direct-adapter-config.js`;
the record is `achswap-agg/deployments/arcMainnet-direct-adapters.json`; design in `achswap-agg/docs/direct-pool-adapters.md`.
Activation is permissionless once the delay has passed:
`ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-direct-adapters.js --network arcMainnet`.

Lunya adapter (2026-09-30): deploy tx `0x54a7a31a95d852d873a2ca229af780ed17bf7b38cb8a792742a1fc5b4ffe4019` (block 23564104),
schedule tx `0x9a106b0cc90e8032458ec3c237d59968d818c2668d4534f22fa2b71380703425` (block 23564110). Constructor args
`(executor, Lunya factory 0x711492DF23F320745de6fD7f0ab9564FDBfeA016, callback selector 0xd9c40d3a)`; runtime bytecode equals
the artifact (immutables masked) and `executor()`, `factory()`, `callbackSelector()` read back as configured.
Record `achswap-agg/deployments/arcMainnet-lunya-adapter.json`. Activation, permissionless after 2026-10-02 16:01 UTC:
`ACTIVATE=YES LIVE=YES npx hardhat run scripts/deploy-lunya-adapter.js --network arcMainnet`.

Release configuration (2026-09-30, `achswap-agg/deployments/arcMainnet-router-release-config.json`):
- AchSponsoredExecutorV3 `addTarget(AchRouteExecutor)` `0x4f0e8dbf18997f2933841e47e772f59bcd0fd9227e14b170ba1ba2c18716057e` and
  `addApprovalTarget(AchRouteExecutor)` `0x822d083c40d42f0b17e7f0681eb9bc871dda527fdf0bb252a293e74cf3f17bf6`: router plans are gasless-capable.
- AchFeeController `transferFeeRecipient(Safe 0x0dbd…BCf0)` `0xf4285ec7c200a051b89ba7c5012fe11eebfc25e5ab55cd225e7feeb59003edc3`.
  **Pending:** the Safe must call `acceptFeeRecipient()` on `0x98a90461f0D4E442914A0848faC7c1fd1630D189` to finish the move.

## Gasless: AchSponsoredExecutorV3 (solc `0.8.24`, optimizer `200`, evmVersion `cancun`, via-IR)

| Contract | Address | Explorer |
|---|---|---|
| AchSponsoredExecutorV3 | `0x5D5B486D032Da0B9d02651375CEe1107D40bef0b` | https://explorer.arc.io/address/0x5D5B486D032Da0B9d02651375CEe1107D40bef0b |

One-signature gasless swaps: the user signs a single Permit2 `PermitWitnessTransferFrom` (spender = executor, witness = the swap); an allowlisted relayer submits and pays gas.
Constructor args: `(permit2 0x000000000022D473030F116dDEE9F6B43aC78BA3)`. Owner: `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`.
Deployment tx `0xbfb020e4a99a2bf7d27ce7bf965486344b978e83cb96ef4f561180ebfabfde26` (block `23434238`, gas `2410437`).
Inputs: EURC, cirBTC, USDC `0x3600`. Outputs: not allowlisted (USDC output is `address(0)`).
Targets and approval spenders: KyberSwap `0x6131B5fae19EA4f9D964eAc0408E4408b66337b5`, LI.FI `0xA4072583658Fae592A3506A42431cb6316a8d40b`, AchSwap execution router `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA`.
Relayers: `0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC`, `0x6e0df2d65d309b55B217B5237657302386E75584`.
Bytecode: creation input and runtime match this checkout's artifact exactly (runtime hash `0x105b9382ca96cddf71c425ede9436a695987dc2a6ca92db621fe91d5d626e0b3`). Source verified on arc.etherscan.io ("Pass - Verified").
All 11 configuration transactions are in `achswap-agg/deployments/arcMainnet-sponsored-executor-v3.json`; design and signing shape in `achswap-agg/docs/sponsored-executor-v3.md`.
Superseded (unused by the app): v2 `0x114FFB915eF00173D1c986c6FF5d445175622442`, v1 `0x1bC5c96ce21bc721e97DcBeABe787B9d83Dc8b1d`.

## External dependencies (not ours, for reference)

Uniswap V2 factory `0x89e5DB8B5aA49aA85AC63f691524311AEB649eba`, router `0x1f7d7550B1b028f7571E69A784071F0205FD2EfA`;
V3 factory `0xf0db7b58379503491d857dB50AC9ece64c653918`, SwapRouter02 `0x53BF6B0684Ec7eF91e1387Da3D1a1769bC5A6F77`,
QuoterV2 `0x7DfD4F31be6814D2906BDE155c3e1B146EAc1468`;
V4 PoolManager `0x8366a39CC670B4001A1121B8F6A443A643e40951`;
Lunya factory `0x711492DF23F320745de6fD7f0ab9564FDBfeA016`;
Permit2 `0x000000000022D473030F116dDEE9F6B43aC78BA3`;
WETH9 / UnsupportedProtocol `0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f`.

### UnitFlow Finance V3 (current redeployment; aggregator slot 11)

| Contract | Address | Explorer |
|---|---|---|
| UnitFlowV3Factory | `0x5bfBCeb73d39F722B1cB83fD2F11736b28c1Be6d` | https://explorer.arc.io/address/0x5bfBCeb73d39F722B1cB83fD2F11736b28c1Be6d |
| UnitFlowInterfaceMulticall | `0xc9E1780bA34698C1067EA6B2fcF78f111a5F110b` | https://explorer.arc.io/address/0xc9E1780bA34698C1067EA6B2fcF78f111a5F110b |
| TickLens | `0x20Df732207340234E490a1e686A3A8055AF59b4e` | https://explorer.arc.io/address/0x20Df732207340234E490a1e686A3A8055AF59b4e |
| NFTDescriptor | `0x9Ca8e324380Aa2E80011A16C4d684366E47d4Ab4` | https://explorer.arc.io/address/0x9Ca8e324380Aa2E80011A16C4d684366E47d4Ab4 |
| NonfungibleTokenPositionDescriptor | `0x5Bc0735F5D806C184EDE0A7731632F7c491B3B02` | https://explorer.arc.io/address/0x5Bc0735F5D806C184EDE0A7731632F7c491B3B02 |
| UnitFlowV3PositionManager | `0x300F5f2861eF0d9D3c6B812797C0A4c8b15C86a8` | https://explorer.arc.io/address/0x300F5f2861eF0d9D3c6B812797C0A4c8b15C86a8 |
| UnitFlowV3Router | `0x6fD8351b9596C1F0b2f2479BfA6A171cb3d0f410` | https://explorer.arc.io/address/0x6fD8351b9596C1F0b2f2479BfA6A171cb3d0f410 |
| Quoter | `0x5AF6E89F0960Ff375AF84d9911D8153ef6240E34` | https://explorer.arc.io/address/0x5AF6E89F0960Ff375AF84d9911D8153ef6240E34 |
| V3Migrator | `0x36E9b24b9CF39c4C7069B75f01FA0419547F977a` | https://explorer.arc.io/address/0x36E9b24b9CF39c4C7069B75f01FA0419547F977a |

Previous UnitFlow deployment (factory `0xc9719bF56c4C22BaA1549885B03F38a04897ff10`, router `0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6`, quoter `0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08`, multicall `0xD4BB7b3b1e4563480cEd52Bf5Ff0b8d0B5012FE9`, TickLens `0x1c2eC90a61b238Dc5e0D79F1D737d735E795Df66`, position manager `0x771AB382ca3770416D2C71E076fc6C3760Bb0ccf`, migrator `0xdd3b7F43b1281A3CFea726C0F7F0051467b51A33`) is retired from the aggregator (slot 10 deactivated).
