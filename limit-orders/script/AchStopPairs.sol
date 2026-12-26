// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {AchStopPrice} from "../src/AchStopPrice.sol";

/// @notice The constructor arguments of `AchStopPrice` on each chain: one place for the deployment and its fork tests.
library AchStopPairs {
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant DEPLOYER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;
    /// @dev Not a secret: only `DEPLOYER` can use it, and it gives the same address on every chain.
    bytes32 internal constant SALT = 0x5820cdcee868f395eb26fa9b00123f4b7530dc1100011cb4d018782cbb3dcada;
    address internal constant EXPECTED = 0x000000000db0F062aC0C35c13FFE7556D84a9a6a;

    uint32 internal constant DAILY = 90_000; // a feed that updates at least once a day, plus an hour
    uint32 internal constant FAST = 1_800; // a feed that updates at least every 20 minutes
    /// @dev Both USDC feeds stop at 1.05 USD, so an answer there may be wrong.
    uint96 internal constant USDC_CAP = 105_000_000;

    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_USDC_FEED = 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
    address internal constant BASE_SEQUENCER = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;

    address internal constant ARC_USDC = 0x3600000000000000000000000000000000000000;
    address internal constant ARC_USDC_FEED = 0x84EA90AC252Dc437031461836DB5164219147905;

    function forChain(uint256 chainId)
        internal
        pure
        returns (address sequencer, uint256 wait, AchStopPrice.Pair[] memory pairs)
    {
        if (chainId == 8453) return (BASE_SEQUENCER, 3_600, _base());
        if (chainId == 5042) return (address(0), 0, _arc());
        revert("Unsupported chainId: expected 5042 (Arc) or 8453 (Base)");
    }

    function _base() private pure returns (AchStopPrice.Pair[] memory p) {
        p = new AchStopPrice.Pair[](11);
        // WETH, ETH/USD
        p[0] = _onBase(0x4200000000000000000000000000000000000006, 0x50015f8b17fb2C290Dde41fDc246ed0dcEE93a8b, FAST);
        // cbBTC
        p[1] = _onBase(0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf, 0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D, FAST);
        // WBTC
        p[2] = _onBase(0x0555E30da8f98308EdB960aa94C0Db47230d2B9c, 0xCCADC697c55bbB68dc5bCdf8d3CBe83CdD4E071E, FAST);
        // cbETH
        p[3] = _onBase(0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22, 0xd7818272B9e248357d13057AAb0B417aF31E817d, FAST);
        // tBTC
        p[4] = _onBase(0x236aa50979D5f3De3Bd1Eeb40E81137F22ab794b, 0x6D75BFB5A5885f841b132198C9f0bE8c872057BF, DAILY);
        // AERO
        p[5] = _onBase(0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee, 0x4EC5970fC728C5f65ba413992CD5fF6FD70fcfF0, DAILY);
        // MORPHO
        p[6] = _onBase(0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842, 0xe95e258bb6615d47515Fc849f8542dA651f12bF6, DAILY);
        // VIRTUAL
        p[7] = _onBase(0x0b3e328455c4059EEb9e3f84b5543F74E24e7E1b, 0xEaf310161c9eF7c813A14f8FEF6Fb271434019F7, DAILY);
        // AAVE
        p[8] = _onBase(0x63706e401c06ac8513145b7687A14804d17f814b, 0x3d6774EF702A10b20FCa8Ed40FC022f7E4938e07, DAILY);
        // LINK
        p[9] = _onBase(0x88Fb150BDc53A65fe94Dea0c9BA0a6dAf8C6e196, 0x17CAb8FE31E32f08326e5E27412894e49B0f9D65, DAILY);
        // PAXG
        p[10] = _onBase(0xe904AEA5E1b110c9174728fA2efFc8aeD19E98Ef, 0xd49c546D32D5472a7F7704EC183128512a1B2fcb, DAILY);
    }

    function _arc() private pure returns (AchStopPrice.Pair[] memory p) {
        p = new AchStopPrice.Pair[](2);
        // cirBTC, BTC/USD
        p[0] = AchStopPrice.Pair(
            0x171A4217b86A807A64eB94757Db6849fb4bDbAA0,
            0xa109B535C70C8Be9995be64Bb6751AcDB27e03De,
            DAILY,
            ARC_USDC,
            ARC_USDC_FEED,
            DAILY,
            USDC_CAP
        );
        // WETH, ETH/USD
        p[1] = AchStopPrice.Pair(
            0x128cC466B61f542da60c70e3aA11c10e19B84EDB,
            0x50FCDD99D6762D1C170DC6A9111db944AEE6D364,
            DAILY,
            ARC_USDC,
            ARC_USDC_FEED,
            DAILY,
            USDC_CAP
        );
    }

    function _onBase(address token, address feed, uint32 maxAge) private pure returns (AchStopPrice.Pair memory) {
        return AchStopPrice.Pair(token, feed, maxAge, BASE_USDC, BASE_USDC_FEED, DAILY, USDC_CAP);
    }
}
