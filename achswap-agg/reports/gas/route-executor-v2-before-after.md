# Route executor gas: before and after (2026-10-20)

Every row is a real plan from the production router, executed through the live `AchRouteExecutor` (before) and through
`AchRouteExecutorV2` and its five adapters (after), in one `eth_simulateV1` on Arc mainnet state at block 26921197:
the new contracts are deployed inside the simulation (constructors on chain state, configured exactly like the live
adapters), both swaps run in the same simulated block (same number and time), from the same wallet, funds and approval
supplied by state overrides. Nothing was broadcast. USDC is native on the USDC side, as on the swap page.

- **77 of 77 plans: identical output, to the last unit.** Gas: median plan **860,879 → 646,474**; the median plan saves 21.9%, and every plan saves 12-35%.
- KyberSwap column: its own transaction for the same trade (its route, USDC as the 0x3600 ERC20), simulated the same way
  (the benchmark's method). Its routes often use fewer pools, so the column compares what each aggregator burns for the
  trade, not the executor alone. "–": no KyberSwap route.
- Cost at Arc's 20 gwei floor (gas is paid in USDC).

| trade | branches / pools | adapters | before | after | saved | after, cost | KyberSwap real |
|---|---|---|---:|---:|---:|---:|---:|
| buy WETH $100 | 1 / 1 | V3/Slipstream | 520,604 | 420,338 | 19% | $0.0084 | 618,645 |
| sell WETH $100 | 1 / 2 | V3/Slipstream | 882,654 | 757,516 | 14% | $0.0152 | 353,529 |
| buy WETH $1,000 | 1 / 1 | V3/Slipstream | 525,429 | 425,163 | 19% | $0.0085 | 811,409 |
| sell WETH $1,000 | 1 / 2 | V3/Slipstream | 891,326 | 766,188 | 14% | $0.0153 | 653,046 |
| buy WETH $10,000 | 3 / 4 | V3/Slipstream | 1,333,789 | 1,063,768 | 20% | $0.0213 | 1,168,586 |
| sell WETH $10,000 | 5 / 8 | V3/Slipstream, V4 | 2,094,391 | 1,711,354 | 18% | $0.0342 | 1,533,081 |
| buy WETH $100,000 | 8 / 11 | V3/Slipstream, V4 | 2,855,357 | 2,202,423 | 23% | $0.0440 | 1,962,529 |
| sell WETH $100,000 | 8 / 11 | V3/Slipstream, V4 | 3,184,872 | 2,644,095 | 17% | $0.0529 | 2,001,078 |
| buy cirBTC $100 | 1 / 1 | V3/Slipstream | 283,583 | 199,010 | 30% | $0.0040 | 253,094 |
| sell cirBTC $100 | 1 / 1 | V3/Slipstream | 499,192 | 426,836 | 14% | $0.0085 | 338,475 |
| buy cirBTC $1,000 | 2 / 3 | V3/Slipstream | 1,012,116 | 809,528 | 20% | $0.0162 | 261,788 |
| sell cirBTC $1,000 | 1 / 1 | V3/Slipstream | 503,029 | 430,673 | 14% | $0.0086 | 716,190 |
| buy cirBTC $10,000 | 5 / 6 | V3/Slipstream | 1,900,120 | 1,508,254 | 21% | $0.0302 | 751,424 |
| sell cirBTC $10,000 | 5 / 5 | V3/Slipstream, V4, Lunya | 1,352,700 | 1,090,001 | 19% | $0.0218 | 1,386,399 |
| buy cirBTC $100,000 | 8 / 10 | V3/Slipstream, Lunya, V4 | 2,917,224 | 2,278,867 | 22% | $0.0456 | 1,546,357 |
| sell cirBTC $100,000 | 8 / 10 | V3/Slipstream, V4 | 3,176,957 | 2,676,012 | 16% | $0.0535 | 2,168,510 |
| buy EURC $100 | 1 / 1 | V4 | 288,401 | 202,329 | 30% | $0.0040 | 431,814 |
| sell EURC $100 | 1 / 1 | V3/Slipstream | 379,800 | 307,444 | 19% | $0.0061 | 343,263 |
| buy EURC $1,000 | 3 / 3 | V4, V3/Slipstream | 860,879 | 646,474 | 25% | $0.0129 | 479,378 |
| sell EURC $1,000 | 3 / 3 | V3/Slipstream | 1,062,990 | 898,062 | 16% | $0.0180 | 601,563 |
| buy EURC $10,000 | 4 / 4 | V3/Slipstream, V4 | 1,280,119 | 995,753 | 22% | $0.0199 | 633,154 |
| sell EURC $10,000 | 3 / 3 | V3/Slipstream | 1,248,899 | 1,083,971 | 13% | $0.0217 | 602,635 |
| buy EURC $100,000 | 7 / 7 | V3/Slipstream, V4 | 2,198,084 | 1,725,138 | 22% | $0.0345 | 2,571,448 |
| sell EURC $100,000 | 6 / 6 | V3/Slipstream, V4 | 2,628,249 | 2,321,406 | 12% | $0.0464 | 3,219,174 |
| buy CRCL $100 | 1 / 1 | V4 | 288,885 | 207,479 | 28% | $0.0041 | 259,583 |
| sell CRCL $100 | 2 / 2 | V3/Slipstream | 398,290 | 287,828 | 28% | $0.0058 | 221,941 |
| buy CRCL $1,000 | 4 / 6 | V4, V3/Slipstream | 1,078,867 | 752,617 | 30% | $0.0151 | 371,207 |
| sell CRCL $1,000 | 5 / 7 | V3/Slipstream, V4, Lunya | 1,153,575 | 854,309 | 26% | $0.0171 | 405,879 |
| buy CRCL $10,000 | 7 / 10 | V4, V3/Slipstream | 1,630,655 | 1,097,014 | 33% | $0.0219 | 1,553,782 |
| sell CRCL $10,000 | 8 / 13 | V3/Slipstream, V4 | 2,360,421 | 1,861,057 | 21% | $0.0372 | 1,282,805 |
| buy CRCL $100,000 | 8 / 11 | V4, V3/Slipstream | 5,089,269 | 4,487,580 | 12% | $0.0898 | 3,614,023 |
| sell CRCL $100,000 | 8 / 9 | V3/Slipstream, V4 | 2,405,424 | 2,000,778 | 17% | $0.0400 | 1,683,894 |
| buy syrupUSDC $100 | 1 / 1 | V4 | 285,421 | 204,351 | 28% | $0.0041 | 256,580 |
| sell syrupUSDC $100 | 1 / 1 | V4 | 256,713 | 189,751 | 26% | $0.0038 | 233,531 |
| buy syrupUSDC $1,000 | 1 / 1 | V4 | 285,421 | 204,351 | 28% | $0.0041 | 256,652 |
| sell syrupUSDC $1,000 | 1 / 1 | V4 | 256,713 | 189,751 | 26% | $0.0038 | 233,591 |
| buy syrupUSDC $10,000 | 1 / 1 | V4 | 285,449 | 204,379 | 28% | $0.0041 | 256,836 |
| sell syrupUSDC $10,000 | 1 / 1 | V4 | 256,710 | 189,747 | 26% | $0.0038 | 233,755 |
| buy syrupUSDC $100,000 | 1 / 1 | V4 | 285,417 | 204,347 | 28% | $0.0041 | 256,864 |
| sell syrupUSDC $100,000 | 1 / 1 | V4 | 256,707 | 189,743 | 26% | $0.0038 | 233,823 |
| buy ARGUS $100 | 3 / 5 | V4, V3/Slipstream | 1,078,705 | 780,423 | 28% | $0.0156 | 281,241 |
| sell ARGUS $100 | 2 / 3 | V4, V3/Slipstream | 549,844 | 398,335 | 28% | $0.0080 | 561,699 |
| buy ARGUS $1,000 | 3 / 5 | V4, V3/Slipstream | 1,082,462 | 784,120 | 28% | $0.0157 | 383,682 |
| sell ARGUS $1,000 | 4 / 6 | V4, V3/Slipstream | 1,331,625 | 1,037,354 | 22% | $0.0207 | – |
| buy ARGUS $10,000 | 5 / 7 | V4, V3/Slipstream | 1,374,124 | 951,579 | 31% | $0.0190 | 706,601 |
| sell ARGUS $10,000 | 4 / 7 | V4, V3/Slipstream | 1,620,606 | 1,304,067 | 20% | $0.0261 | 856,959 |
| buy ARGUS $100,000 | 7 / 11 | V4, V3/Slipstream | 3,138,236 | 2,523,140 | 20% | $0.0505 | 1,795,582 |
| sell ARGUS $100,000 | 6 / 9 | V4, V3/Slipstream | 2,706,527 | 2,301,489 | 15% | $0.0460 | – |
| buy XAUM $100 | 1 / 1 | V3/Slipstream | 286,432 | 203,403 | 29% | $0.0041 | 256,061 |
| sell XAUM $100 | 1 / 1 | V3/Slipstream | 275,025 | 203,527 | 26% | $0.0041 | 234,029 |
| buy XAUM $1,000 | 2 / 3 | V3/Slipstream, V4 | 575,665 | 391,386 | 32% | $0.0078 | 697,803 |
| sell XAUM $1,000 | 3 / 4 | V3/Slipstream, V4 | 799,194 | 603,171 | 25% | $0.0121 | 547,973 |
| buy XAUM $10,000 | 5 / 8 | V3/Slipstream, V4 | 1,427,187 | 1,004,838 | 30% | $0.0201 | 799,544 |
| sell XAUM $10,000 | 3 / 4 | V3/Slipstream, V4 | 829,150 | 633,127 | 24% | $0.0127 | 577,199 |
| buy XAUM $100,000 | 2 / 3 | V3/Slipstream, V4 | 873,577 | 690,747 | 21% | $0.0138 | 334,199 |
| sell XAUM $100,000 | 8 / 13 | V3/Slipstream, V4 | 2,507,384 | 1,924,788 | 23% | $0.0385 | 951,534 |
| buy VIRTUAL $100 | 1 / 1 | V2 pair | 274,431 | 191,552 | 30% | $0.0038 | 203,879 |
| sell VIRTUAL $100 | 1 / 1 | V2 pair | 243,613 | 176,314 | 28% | $0.0035 | 179,568 |
| buy VIRTUAL $1,000 | 1 / 1 | V2 pair | 274,431 | 191,552 | 30% | $0.0038 | 203,939 |
| sell VIRTUAL $1,000 | 1 / 1 | V2 pair | 243,613 | 176,314 | 28% | $0.0035 | 179,592 |
| buy VIRTUAL $10,000 | 2 / 2 | V2 pair, V4 | 442,627 | 287,432 | 35% | $0.0057 | 391,421 |
| sell VIRTUAL $10,000 | 2 / 2 | V2 pair, V4 | 393,164 | 278,367 | 29% | $0.0056 | 342,664 |
| buy VIRTUAL $100,000 | 2 / 2 | V2 pair, V4 | 481,024 | 325,817 | 32% | $0.0065 | 366,514 |
| sell VIRTUAL $100,000 | 2 / 2 | V2 pair, V4 | 393,036 | 278,239 | 29% | $0.0056 | 302,458 |
| buy PAD $100 | 1 / 2 | V2 pair, Virtuals | 562,921 | 487,708 | 13% | $0.0098 | – |
| buy PAD $1,000 | 1 / 2 | V2 pair, Virtuals | 562,921 | 487,708 | 13% | $0.0098 | – |
| buy PAD $10,000 | 2 / 4 | V2 pair, Virtuals, V4 | 888,452 | 740,270 | 17% | $0.0148 | – |
| buy PAD $100,000 | 4 / 9 | V3/Slipstream, V4, Virtuals, V2 pair | 1,719,105 | 1,384,153 | 19% | $0.0277 | – |
| buy SARCASM $100 | 1 / 2 | V2 pair, Virtuals | 558,276 | 483,063 | 13% | $0.0097 | – |
| buy SARCASM $1,000 | 1 / 2 | V2 pair, Virtuals | 558,276 | 483,063 | 13% | $0.0097 | – |
| buy SARCASM $10,000 | 2 / 4 | V2 pair, Virtuals, V4 | 880,761 | 732,579 | 17% | $0.0147 | – |
| buy SARCASM $100,000 | 3 / 6 | V4, Virtuals, V2 pair | 1,235,488 | 1,012,023 | 18% | $0.0202 | – |
| buy PARC $100 | 1 / 2 | V2 pair, Virtuals | 560,459 | 485,246 | 13% | $0.0097 | – |
| sell PARC $100 | 1 / 2 | Virtuals, V2 pair | 541,328 | 462,659 | 15% | $0.0093 | – |
| buy PARC $1,000 | 1 / 2 | V2 pair, Virtuals | 560,459 | 485,246 | 13% | $0.0097 | – |
| buy PARC $10,000 | 2 / 4 | V2 pair, Virtuals, V4 | 885,916 | 737,734 | 17% | $0.0148 | – |
| buy PARC $100,000 | 3 / 6 | V4, Virtuals, V2 pair | 1,243,553 | 1,020,127 | 18% | $0.0204 | – |
