# AchSwap Mainnet Contract Addresses

Network: **Arc Mainnet**, chain ID `5042`.
Deployer / admin / fee recipient: `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`.
Release: `2026-07-production-aggregator-v3` (aggregator schema `3`).
Deployment records: `achswap-agg/deployments/arcMainnet-aggregator-v3.json`,
`achswap-dex/deployments/arcMainnet-achswap-v2.json`,
`achswap-dex/deployments/arcMainnet-achswap-v3.json`.

Explorer links below point at the official explorer (`explorer.arc.io`).

## Verification status (2026-09-13)

The original 19 contracts show source + ABI on the explorer:
**13 full match**, **6 partial match**. The UnitFlow adapter deployed on
2026-09-13 is bytecode-hash verified and is awaiting explorer source publication.
The six partials are exactly the solc-`0.7.6` / `bytecodeHash:none` V3-fork
contracts (factory, router, quoter, position manager, TickLens, migrator).
Their submitted Standard JSON inputs reproduce the on-chain creation bytecode
byte-for-byte (verified locally), so the partial grade is an explorer-side
limitation in legacy-solc metadata handling, not a data problem.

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
| AchSwapGasless | not deployed | — |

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
| 10 | 1024 | UnitFlow V3 | AchV3LegacyQuoterNativeTokenAdapter | `0x93379541341480be03aE3E180B33cbF80E3453C3` | https://explorer.arc.io/address/0x93379541341480be03aE3E180B33cbF80E3453C3 |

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
- UnitFlow V3: `(0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6, 0xc9719bF56c4C22BaA1549885B03F38a04897ff10, 0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08, 0x3600...0000, 1000000000000)`, legacy router + legacy quoter model, tx `0xc9b624b1b88dbf6fabf21ec931e358093d14f44f1d7e3291f72ae914f61a3885` (`20521812`), registration tx `0x95833d8b9d013668602afe27ed8e9a98f552847f5432aeb187efe90a5f8d328a`.
Primary adapter deployment txs: V2 `0x4b1c7eb8b42f85dc97b167b3ca719f169efd3b46542b27b47847f5ab2cd68234` (`18670296`);
V3 `0x34b0eca6367aa40d750956d3ef7216f118d24b0d9c81e94a0a0233ded6f06083` (`18670301`);
V4 `0xa5e0ebe0afeadc6bc9a955e586a932c46936b6babb1a9103a58150fb8f3be2da` (`18670308`).

## External dependencies (not ours, for reference)

Uniswap V2 factory `0x89e5DB8B5aA49aA85AC63f691524311AEB649eba`, router `0x1f7d7550B1b028f7571E69A784071F0205FD2EfA`;
V3 factory `0xf0db7b58379503491d857dB50AC9ece64c653918`, SwapRouter02 `0x53BF6B0684Ec7eF91e1387Da3D1a1769bC5A6F77`,
QuoterV2 `0x7DfD4F31be6814D2906BDE155c3e1B146EAc1468`;
V4 PoolManager `0x8366a39CC670B4001A1121B8F6A443A643e40951`;
Permit2 `0x000000000022D473030F116dDEE9F6B43aC78BA3`;
WETH9 / UnsupportedProtocol `0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f`.

### UnitFlow Finance V3

| Contract | Address | Explorer |
|---|---|---|
| UnitFlowV3Factory | `0xc9719bF56c4C22BaA1549885B03F38a04897ff10` | https://explorer.arc.io/address/0xc9719bF56c4C22BaA1549885B03F38a04897ff10 |
| UnitFlowInterfaceMulticall | `0xD4BB7b3b1e4563480cEd52Bf5Ff0b8d0B5012FE9` | https://explorer.arc.io/address/0xD4BB7b3b1e4563480cEd52Bf5Ff0b8d0B5012FE9 |
| TickLens | `0x1c2eC90a61b238Dc5e0D79F1D737d735E795Df66` | https://explorer.arc.io/address/0x1c2eC90a61b238Dc5e0D79F1D737d735E795Df66 |
| NFTDescriptor | `0xd84Ce312Dc2C1C7bf447ED6ABc38558D7B90BD6b` | https://explorer.arc.io/address/0xd84Ce312Dc2C1C7bf447ED6ABc38558D7B90BD6b |
| NonfungibleTokenPositionDescriptor | `0xbD9B978993c4F48bdc49708e0bf1bAe12999aF06` | https://explorer.arc.io/address/0xbD9B978993c4F48bdc49708e0bf1bAe12999aF06 |
| UnitFlowV3PositionManager | `0x771AB382ca3770416D2C71E076fc6C3760Bb0ccf` | https://explorer.arc.io/address/0x771AB382ca3770416D2C71E076fc6C3760Bb0ccf |
| UnitFlowV3Router | `0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6` | https://explorer.arc.io/address/0xc53D630e43d565DA0D84b8D637982cA61dC3f4B6 |
| Quoter | `0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08` | https://explorer.arc.io/address/0x73D01db0dfA3C7E31F97cDDB73F8Bbf21cAFcB08 |
| V3Migrator | `0xdd3b7F43b1281A3CFea726C0F7F0051467b51A33` | https://explorer.arc.io/address/0xdd3b7F43b1281A3CFea726C0F7F0051467b51A33 |
