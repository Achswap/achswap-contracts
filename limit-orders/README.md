# AchSwap Limit Orders (`limit-orders`)

Non-custodial, permissionless limit order settlement for **Arc Mainnet (`5042`)** and **Base Mainnet (`8453`)**.

## Architecture

| Contract | Arc (`5042`) | Base (`8453`) | Notes |
|---|---|---|---|
| **Core Settlement (LOP v4)** | `AchLimitOrderProtocol` (`0x00000000889E547Cee4774354dF428D4eD9C2aeB`, CreateX guarded vanity deploy, block `36523413`) | Canonical audited 1inch LOP v4 (`0x111111125421cA6dc452d289314280a0f8842A65`) | Verbatim MIT `1inch/limit-order-protocol` v4.3.5 `OrderMixin`. EIP-712 domain on Arc: `"AchSwap Limit Orders"` v`"4"` (Base: `"1inch Aggregation Router"` v`"6"`). `owner = Safe 0x0dbd…BCf0` (`Ownable2Step`, `renounceOwnership` disabled). |
| **Fee Extension (Active V2)** | `AchFeeTakerV2` (`0x00000000c937a3d8ae5260F563C043f336612407`, CreateX CREATE3, block `37549655`) | `AchFeeTakerV2` (`0x00000000c937a3d8ae5260F563C043f336612407`, CreateX CREATE3, block `73388175`) | Inherits verbatim audited `FeeTaker.sol` v4.3.5 + `Ownable2Step`. Same `0x00000000…` address across Arc and Base. Starts at `0.01%` (`10 / 1e5`) to Safe `0x0dbd…BCf0` with immutable `0.50%` (`500 / 1e5`) cap (`0%`–`0.50%` range): instant deployer/Safe decreases, Safe-approved 48h timelock + release for increases. Preserves `0s` open public fills (`whitelist == 0x00`) and resting balance `== 0`. Supersedes V1 (`0xA197…2259` Arc, `0xD009…551d` Base). |
| **Fallback Keeper Helper** | `AchLimitFiller` (`0x9FD2abd409d4972E059a252f3d5B54F129B77596`, block `36523420`) | `AchLimitFiller` (`0x6E9FC8d50f6630DC037d2ab737BBBD9bca41458A`, block `70823333`) | Stateless, zero-custody, zero user approvals. Supports both EOA (`fillOrder`) and EIP-1271 smart-wallet (`fillContractOrder`) makers. Immutable 2-target swap allowlist: **ONLY `AchRouteExecutor` + `KyberSwap`** (`0x6131…37b5`). Enforces strict reserve preservation, FoT rejection, and `surplus >= minSurplus`, resetting all allowances to `0` (`resting balance == 0`). `owner = Safe` (`Ownable2Step`, additive `addKeeper`/`unpause`), containment `operator = 0x5820…DC11` (`removeKeeper`/`pause`), pre-wired with AchSwap relayers `0x8bbB…19cC` & `0x6e0d…5584`. |

## CreateX Front-Run-Protected Vanity Salts

### `AchLimitOrderProtocol` (Arc `5042`, `deployCreate2`)
- **CreateX:** `0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed`
- **Deployer:** `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`
- **InitCodeHash:** `0xfeaf2b173ac492a3f384db985bfff6c4c83d3c07d9c70ae8665cb6ff5a0d26b2`
- **Salt:** `0x5820cdcee868f395eb26fa9b00123f4b7530dc11000000ac42dc753401000000`
- **Guarded Salt (`keccak256(abi.encode(deployer, salt))`):** `0xcca900ddec11ed8400e54db0716b93b510462eb8944b2adfd8a530811a68ca90`
- **Predicted & Verified Address:** `0x00000000889E547Cee4774354dF428D4eD9C2aeB` (8 leading hex zeros)

### `AchFeeTakerV2` (Arc `5042` & Base `8453`, `deployCreate3`)
- **CreateX:** `0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed`
- **Deployer:** `0x5820cdcEE868F395eB26fA9b00123f4b7530DC11`
- **Salt:** `0x5820cdcee868f395eb26fa9b00123f4b7530dc1100ac0206d610fd288c8f6b00`
- **Predicted & Verified Address (both chains):** `0x00000000c937a3d8ae5260F563C043f336612407` (8 leading hex zeros)

## Commands

```bash
# Build & check EIP-170 runtime sizes
forge build --sizes

# Run unit + AchFeeTakerV2 governance tests
forge test --match-contract "AchFeeTakerV2Test|LimitOrdersUnitTest" -vv

# Run deep stateless fuzz (2,000 runs/test) + stateful invariant suites (256 runs × 500 depth)
forge test --match-path test/LimitOrdersFuzzAndInvariant.t.sol --fuzz-runs 2000 -vv

# Dry-run AchFeeTakerV2 CreateX CREATE3 deployment (no broadcast)
FEETAKER_V2_CREATEX_SALT=0x5820cdcee868f395eb26fa9b00123f4b7530dc1100ac0206d610fd288c8f6b00 \
  forge script script/DeployAchFeeTakerV2.s.sol --rpc-url https://rpc.mainnet.arc.io --chain-id 5042
```

## Security Testing Report (2026-12-22)

- **Unit & governance tests:** `24 / 24` passed (`AchFeeTakerV2Test` + `LimitOrdersUnitTest`).
- **Deep stateless fuzzing (`test/LimitOrdersFuzzAndInvariant.t.sol`):** `4 / 4` passed at `2,000` runs each (`8,000` runs total) — covering `isMakingAmount = false` across `[0..500]` fees + WETH unwrap, multi-step partial fills across live fee changes, whitelisted resolver-fee cap enforcement, and `AchLimitFiller` dust/surplus/leftover accounting.
- **Stateful invariant fuzzing (`StdInvariant`):**
  - `AchFeeTakerV2GovernanceInvariantTest`: **256 runs × 500 depth = 128,000 calls, 0 reverts** — verifies `<= 0.50%` cap, mandatory Safe approval + 48h timelock on every increase, wipe-on-decrease/overwrite, and role boundaries.
  - `LimitOrdersExecutionInvariantTest`: **256 runs × 500 depth = 128,000 calls, 0 reverts** — verifies zero residual approvals, strict dust preservation, zero resting `AchFeeTakerV2` balance, exact gross-taking conservation, maker signed-price protection, and operator/attacker containment.
- **Slither `0.11.6` (102 detectors):** 63 contracts analyzed, 51 raw alerts manually triaged — **0 Critical / High / Medium vulnerabilities** (see root [`../README.md`](../README.md) for triage notes).
