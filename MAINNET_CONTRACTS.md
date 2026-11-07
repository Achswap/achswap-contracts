# AchSwap contracts on Arc Mainnet

Network: **Arc Mainnet**, chain ID `5042`. Explorer: https://arc.etherscan.io (source) and
https://explorer.arc.io.

- Owner / administrator of the contracts below: `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`.
- Fee recipient (treasury Safe, 2-of-3): `0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0`.

Previously active contracts below are source-verified on arc.etherscan.io. Newly
scheduled adapter 8 is deployed but awaits approval for public source publication
and is not active. Retired contracts are listed at the end; nothing in the application uses them.

## Aggregator — AchRouteExecutorV2 (2026-10-20)

The aggregator is **AchRouteExecutorV2** and its five adapters, which replaced AchRouteExecutor (below) for every AchSwap
swap on 2026-10-20: the same sources, fee (**0.25%** of the output, paid on every swap directly to the Safe), limits,
administration and `Executed` event, ~22% less gas on the same routes with identical output (77 production plans run
through both: `achswap-agg/reports/gas/route-executor-v2-before-after.md`). All adapters were registered before activation
(no timelock wait); later additions go through the executor's two-day delay. Native USDC needs no adapter: it is the
0x3600 ERC20's balance. Design, interfaces and operations: `achswap-agg/docs/aggregator.md`. Record:
`achswap-agg/deployments/arcMainnet-route-executor-v2.json`.

| Contract | Adapter id | Address | Deployment tx (block) |
| --- | ---: | --- | --- |
| AchRouteExecutorV2 | — | `0xF69036De0e32566CfF7C79c29229D441cdE3e48E` | `0x22d59c12754de3c06f7869ff28d9d67c636fcb7ceb805ee3b2bde9c76a5e559f` (26934048) |
| AchV2PairAdapterV2 | 2 | `0x7cd4a7379A818e7Cd3C1EBf268C61F2b1CB95036` | `0xfb72d7927d5a44a5b1d5db99499251c9f96b77d1d2511357aa2a1f1ab9f22983` (26934052) |
| AchV3PoolAdapterV2 | 3 | `0x0a32f1222B1142fEEBEda1AD3576F062f68b701c` | `0x13db63b95e9403dd007c27824a2425146f0e1e0f9f0aa04aef0c4a8b65a5d3cb` (26934055) |
| AchV4HookAdapterV2 | 4 | `0x3401A0c7E6F24fA48E8F531EB2172C08e4D7B89C` | `0x4b1eef2490b383eb4f53a1d43165240c672eb90def95bce4c1bd0aaed18538a5` (26934058) |
| AchLunyaPoolAdapterV2 | 5 | `0xa358fcde6b34Bb3f3a35F4da3f74C9a096D171B9` | `0xf3f80bd4099181ef8ca4af677c604fc342bdfcc5cffe0361be30a5dc031a1322` (26934061) |
| AchVirtualsBondingAdapterV2 | 6 | `0x20d8058bC76093582aAc7D0315381AEB5F6Fa3DE` | `0x50f4291bcc5b2b72f2ed7a0240a397fef955fb85ce82f821c15b8bf9fc3b0370` (26934064) |
| AchV3PoolAdapterV2 (adapter 3's factories + Aero CL 2026-10) | 7 | `0x8e8F69dd49FcA98fc11EA9fE0c49618a6c04eB34` | `0x7160476971846aa02fc9b8b5eccba048b5e56f8df070276384261b7ea04e7442` (28525086) |
| AchInfinityCLAdapterV2 (**scheduled, inactive**) | 8 | `0xFD12643beFdaec51f98A35fdf95920F63175b42D` | `0xd5671aeeb8e4dd4cb4ee19fd423b7d2dd182d79c10110ff96944ae336b719f80` (30047382) |

Adapter 8 was scheduled by transaction
`0x7ce808f51cf67152d1a15b67662b32af3184013852a881be2d04b5bf70799889`
(block 30047492). Earliest activation: **2026-11-09 18:03:54 UTC / 10 November
00:03:54 Asia/Dhaka**. The on-chain pending entry and early-activation rejection
were verified; adapters 2–7 remain unchanged. This adapter supports hook-free,
fixed-fee Infinity CL ERC20 pools under one immutable manager/vault. Runtime hash
matches the tested build. Source verification is pending explicit public-source
publication approval; it must not be described as verified. No application source
was enabled. Record: `achswap-agg/deployments/arcMainnet-infinity-cl-adapter.json`;
scope and operations: `achswap-agg/docs/infinity-cl-adapter.md`.

Adapter 7 (added 2026-10-30): the same contract and runtime bytecode as adapter 3, with Aerodrome's (Dromos) newer CL
factory `0x7f83235643181e440433400a027618cd50879751` added to its thirteen factories; Aerodrome moved its main Arc pools
there on 2026-10-21. Scheduled `0x78f355a7a2dfd43919623a405e79042825fe7bee4393c672ec1060842d9733d9` (block 28525091),
activatable from 2026-10-31 19:21:47 UTC (`activateAdapter(7)`, any key). Record
`achswap-agg/deployments/arcMainnet-aero-cl-adapter.json`; review
`achswap-agg/reports/security-review/ADAPTER-7-SECURITY-REVIEW-2026-10-30.md`.

Activation `0x5cdd639e012b30265273c91763e010b7056ab3dbe6610245928d0151856c67f7` (block 26934087). Registrations: 2 `0x9509fff2c8c62d6bdf9bb394987dfa82391690a403bcce9099b97f953b3271d9`, 3 `0x026a869770134ad867d6739c957adb9c389b2ecd16dbbf85113336097a5ec016`, 4 `0xbe9963a2deeb9af3c118cbe7b323092b91ae6ef98b18fd5c9351099584fbc335`, 5 `0x2c8ee8f071a1a63659e640ca2d4aa6f2bfb7991b1119e33c763ad5a25023bf61`, 6 `0xc01eb1d0f7ab2ffece06f4a461103b41e42c1455842ec9a240e918ccb6ce8596`.
Constructor arguments: executor `(Safe, 25, 0x3600…0000, 10^12)`; V2 pairs `(executor, 5 factories, 997/1000 each)`;
concentrated pools `(executor, 12 factories, key modes, callback selectors)`; V4 `(executor, PoolManager, 0x3600…0000,
10^12, owner)`; Lunya `(executor, factory, 0xd9c40d3a)`; Virtuals `(executor, Bonding, FRouter, FFactory, VIRTUAL)`. Each
adapter's configuration was proven equal to the AchRouteExecutor adapter it replaces before deployment. Compiler: solc
`0.8.24`, optimizer `200`, evmVersion `cancun`, via-IR. Runtime bytecode of all six equals this checkout's build with
immutables masked (checked by the deploy script). Gasless: added as execution target (`0x1f3e45016a1c48f075206eb2c39f71fbd6c2082e13c722e4e20ff67110af9aab`)
and approval spender (`0xa6f40ad3b4754257e8438ae61ada0ad4e77474f861448b0422197226bac59002`) of AchSponsoredExecutorV3.

## Aggregator — release 2026-10 (AchRouteExecutor, replaced 2026-10-20)

Still unpaused, until nothing uses it; the app no longer routes through it.

The aggregator is **AchRouteExecutor** and its five adapters. Protocol fee **0.25%** of the output,
paid on every swap directly to the Safe. All adapters were registered before activation (no
timelock wait); later additions go through the executor's two-day delay. Design, interfaces and
operations: `achswap-agg/docs/aggregator.md`. Security review:
`achswap-agg/reports/security-review/SECURITY-REVIEW-2026-10.md`. Record:
`achswap-agg/deployments/arcMainnet-aggregator.json`.

| Contract | Adapter id | Address | Deployment tx (block) |
| --- | ---: | --- | --- |
| AchRouteExecutor | — | `0x1B844738455b8060D12839331b35893526E9d314` | `0x63913865c8174ddfbdfcd59fd3efcd43b83fc360e5d0d67c2734996a687a0bf0` (23596879) |
| AchNativeAliasAdapter | 1 | `0x42fc88372cf10aec294Cc5B18B4E8dfE992E9621` | `0x94ef2d0bb6ad6e8ade0ab60c4bc9bee0986e179d2f947f8f3f321dcc737c3196` (23596885) |
| AchV2PairExecutionAdapter | 2 | `0x5Bb3251A2d803751d179f717e2df1739a3e01fD1` | `0x233a1dba1bcf4d5638f4c490f3e73debe4be3f75ef9686d50d9039e22eafc135` (23596891) |
| AchV3PoolExecutionAdapter | 3 | `0xb9b9Ab2daee19b4DD2aB3194ae578605A5F4bffD` | `0x904ddcf03dc012b85d6c39eeda47533afd56c90a7f4439b8ea4ac269aa13b1be` (23596896) |
| AchV4HookExecutionAdapter | 4 | `0x74A60d5aAA7515b199Ce4aAd4E6D2eB7f25F0E16` | `0x58d0b0ed683eec2923e58212e803b5bd6206521439f9931a4280646e5b917cba` (23596902) |
| AchLunyaPoolExecutionAdapter | 5 | `0x4383d30E2EFb44aDB8Af8f05754963df93388c88` | `0x3163201b699bd39b10f0f3cb18c9cc8310b062fd37064355deae87d5dc14d924` (23596908) |

Adapter 6, **AchVirtualsBondingAdapter** (Virtuals launch curves), deployed and scheduled on 2026-10-03:

| Contract | Adapter id | Address | Deployment tx (block) |
| --- | ---: | --- | --- |
| AchVirtualsBondingAdapter | 6 (pending) | `0x416660F95772Eb502E1B3E18025477EAF551c106` | `0x89b9479e7f4d1efef7a26a5d882fe23c5fd3bee3d1c347b6d0d545b4dce38936` (23997536) |

Scheduled by `0x59618ab6d9b6275ce47699cb67593d5ff52ea82f3e255cf6afbc83a9207b096b` (block 23997539); it can
be activated from 2026-10-05 05:06:45 UTC (`activateAdapter(6)`, any key). Constructor
`(executor, Bonding 0xe026…ecafa, FRouter 0xb0ca…5c1c89, FFactory 0x7841…2a955e, VIRTUAL 0x8c42…f842b7)`; runtime
bytecode equals this checkout's build with immutables masked. Record:
`achswap-agg/deployments/arcMainnet-virtuals-adapter.json`.

Activation `0x26001dac844c56eb59fba7b21ae46fa02d99c5779a1e66a99a3ca509a9f5d427` (block 23596946).
Constructor arguments: executor `(Safe, 25, 0x3600…0000, 10^12)`; alias `(executor, 0x3600…0000,
10^12)`; V2 pairs `(executor, 5 factories, 997/1000 each)`; concentrated pools `(executor, 12
factories, key modes, callback selectors)`; V4 `(executor, PoolManager, owner)`; Lunya `(executor,
factory, 0xd9c40d3a)`. Compiler: solc `0.8.24`, optimizer `200`, evmVersion `cancun`, via-IR.
Runtime bytecode of all six equals this checkout's build with immutables masked
(`achswap-agg/scripts/check-aggregator-bytecode.js`).

## Gasless: AchSponsoredExecutorV3

| Contract | Address |
| --- | --- |
| AchSponsoredExecutorV3 | `0x5D5B486D032Da0B9d02651375CEe1107D40bef0b` |

One-signature gasless swaps: the user signs one Permit2 `PermitWitnessTransferFrom` (spender = the
executor, witness = the swap) and an allowlisted relayer submits and pays the gas. Inputs: USDC,
EURC, cirBTC. Execution targets and approval spenders: KyberSwap router
`0x6131B5fae19EA4f9D964eAc0408E4408b66337b5`, LI.FI `0xA4072583658Fae592A3506A42431cb6316a8d40b`
and AchRouteExecutor `0x1B844738455b8060D12839331b35893526E9d314` (added 2026-10-01: txs
`0xfd8ae0a855770c0b4cf787070f3ebe1ae91c0e5a300cb55313d6af2dec698dfd`,
`0x5b86485070a62513f0b8ddee984d3ae2c0d2c2780b9a958f958dd55bb0f7b009`). The previous route executor
and the legacy execution router stay allowlisted until the retirement step
(`STEP=RETIRE` in `achswap-agg/scripts/configure-aggregator.js`). Relayers:
`0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC`, `0x6e0df2d65d309b55B217B5237657302386E75584`.
Constructor: `(permit2 0x000000000022D473030F116dDEE9F6B43aC78BA3)`; deployment
`0xbfb020e4a99a2bf7d27ce7bf965486344b978e83cb96ef4f561180ebfabfde26` (block 23434238). Design:
`achswap-agg/docs/sponsored-executor-v3.md`.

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

## Periphery

| Contract | Address |
| --- | --- |
| AchArcNativeUsdcAdapter | `0x097d6546db9fba2F908A88eE30FC870eb55fde90` |

Adds liquidity (V2 `addLiquidityV2`, V3 `mintV3`) and swaps on AchSwap's own routers with USDC paid
from the native balance, so no approval is needed. Its `swapAggregator` entry point forwards to the
retired execution router and is not used. Constructor: `(0x3600…0000, V2 router, V3 router, V3
position manager, retired execution router)`; deployment
`0x02112c13d7878582fe311f404e92b00016239c94587608751d5428da25c5698b` (block 18781997).

## Retired

Not used by the application. They hold no user funds; the swap contracts among them are paused
once the application runs on the 2026-10 release (`STEP=RETIRE` in
`achswap-agg/scripts/configure-aggregator.js`). Sources, tests and scripts: `achswap-agg/archive/`.
Full historical details (constructor arguments, transactions): `achswap-agg/archive/docs/MAINNET_CONTRACTS-2026-09.md`.

| Contract | Address | Role |
| --- | --- | --- |
| AchRouteExecutor (first) | `0xcD1bc4f6A4448FeA4DE51410D3b571732FE55Af8` | Previous executor; adapters 1, 3, 4, 8, 9, 10, 12, 13 (router-based) and 14–17 (scheduled, never activated) |
| AchExecutionRouter | `0xb1C3B6B8B371aFd9c938AC064f7aeD33d6BC26cA` | Aggregator v3 execution entry point |
| AchQuoteEngine | `0x07A2583092711D15dd9C854C7ec21f8fD5819285` | Aggregator v3 on-chain quoting |
| AchFeeController | `0x98a90461f0D4E442914A0848faC7c1fd1630D189` | Aggregator v3 fee settings |
| AchVault | `0x4b31cf5a5Ce8cC3C7fB3DcCA244eeE5F6Bd72CAa` | Aggregator v3 fee vault |
| AchExactOutputQuoter | `0x099163157daFdC4a7819F04442A5Ae686801214d` | Aggregator v3 exact-output quoting |
| AchMultiHopRouter | `0xbc66DbbD4f0753850f5401C3ca12B7AE021A17E6` | Chained aggregator v3 swaps |
| Aggregator v3 adapters | slots 0, 2, 3, 7, 8, 9, 11 (and retired slots 1, 4, 5, 6, 10) | Router adapters of the quote engine |
| AchSponsoredExecutor v2 | `0x114FFB915eF00173D1c986c6FF5d445175622442` | Two-signature gasless executor |
| AchSponsoredExecutor v1 | `0x1bC5c96ce21bc721e97DcBeABe787B9d83Dc8b1d` | First gasless executor |

## External dependencies (not AchSwap's)

Uniswap V2 factory `0x89e5DB8B5aA49aA85AC63f691524311AEB649eba`, router `0x1f7d7550B1b028f7571E69A784071F0205FD2EfA`;
Uniswap V3 factory `0xf0db7b58379503491d857dB50AC9ece64c653918`, SwapRouter02 `0x53BF6B0684Ec7eF91e1387Da3D1a1769bC5A6F77`,
QuoterV2 `0x7DfD4F31be6814D2906BDE155c3e1B146EAc1468`; Uniswap V4 PoolManager `0x8366a39CC670B4001A1121B8F6A443A643e40951`;
Lunya factory `0x711492DF23F320745de6fD7f0ab9564FDBfeA016`; Aero CL (Slipstream) factory `0xb89df768af2cfe637ceb352c587fe8edaf491d03`;
UnitFlow V3 factory `0x5bfBCeb73d39F722B1cB83fD2F11736b28c1Be6d`; Synthra V3 factories `0x6307fc239C7964942c1BfFE51930E55606619c74`,
`0x84169f9adf4f5f0e483bfc350498a85b1d7ec638`; Permit2 `0x000000000022D473030F116dDEE9F6B43aC78BA3`;
WETH9 / UnsupportedProtocol `0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f`. The full factory list used by the
aggregator is `achswap-agg/scripts/direct-adapter-config.js`.
