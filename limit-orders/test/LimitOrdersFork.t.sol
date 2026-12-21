// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {IWETH} from "@1inch/solidity-utils/contracts/interfaces/IWETH.sol";

import {AchLimitOrderProtocol} from "../src/AchLimitOrderProtocol.sol";
import {AchFeeTaker} from "../src/AchFeeTaker.sol";
import {AchLimitFiller} from "../src/AchLimitFiller.sol";
import {IOrderMixin} from "../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {TakerTraits} from "../src/vendor/1inch/libraries/TakerTraitsLib.sol";
import {OrderLib} from "../src/vendor/1inch/OrderLib.sol";
import {LimitOrderTestHelper} from "./helpers/LimitOrderTestHelper.sol";

interface ICreateX {
    function deployCreate2(bytes32 salt, bytes memory initCode) external payable returns (address newContract);
    function computeCreate2Address(bytes32 salt, bytes32 initCodeHash) external view returns (address computedAddress);
}

interface IAchRouteExecutor {
    struct FeeConfig {
        address protocolFeeRecipient;
        uint16 protocolFeeBps;
        uint64 version;
        bool paused;
        bool initialized;
    }

    struct SwapRequest {
        address tokenIn;
        address tokenOut;
        address recipient;
        uint256 amountIn;
        uint256 minNetAmountOut;
        uint256 deadline;
        uint64 feeConfigVersion;
    }

    struct PartnerFeeConfig {
        address recipient;
        uint16 bps;
    }

    function feeConfig() external view returns (address protocolFeeRecipient, uint16 protocolFeeBps, uint64 version);
    function execute(SwapRequest calldata request, PartnerFeeConfig calldata partner, bytes calldata route)
        external
        payable
        returns (uint256 netAmountOut);
}

interface IV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface ISlipstreamFactory {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface IV3PoolLike {
    function liquidity() external view returns (uint128);
}

interface ICanonicalLOPv4 is IOrderMixin {
    function increaseEpoch(uint96 series) external;
    function epoch(address maker, uint96 series) external view returns (uint256);
    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        );
}

contract LimitOrdersForkTest is LimitOrderTestHelper {
    // ── Shared AchSwap Governance & Infrastructure ───────────────────────────
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant DEPLOYER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;
    address internal constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;
    address internal constant KYBER_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;

    // ── Arc Mainnet (5042) Live Addresses ────────────────────────────────────
    address internal constant ARC_EXECUTOR_V3 = 0xC78789b1c32DF7Dc2d92CE5795777AC5F3E0c1Cb;
    address internal constant ARC_UNSUPPORTED_WETH = 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f;
    address internal constant ARC_USDC = 0x3600000000000000000000000000000000000000;
    address internal constant ARC_EURC = 0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1;
    address internal constant ARC_CIRBTC = 0x171A4217b86A807A64eB94757Db6849fb4bDbAA0;
    address internal constant ARC_WETH = 0x128cC466B61f542da60c70e3aA11c10e19B84EDB;
    address internal constant ARC_AERO_CL_FACTORY = 0x7F83235643181E440433400a027618Cd50879751;
    address internal constant ARC_AERO_CL_LEGACY = 0xb89Df768aF2CFE637ceB352c587Fe8edAf491d03;
    address internal constant ARC_UNIV3_FACTORY = 0xf0db7b58379503491d857dB50AC9ece64c653918;
    address internal constant ARC_TOPAZ_FACTORY = 0xaa5865dC3A60b25D305226d66fd573021f0D8fFB;

    // ── Base Mainnet (8453) Live Addresses ───────────────────────────────────
    address internal constant BASE_CANONICAL_LOP_V4 = 0x111111125421cA6dc452d289314280a0f8842A65;
    address internal constant BASE_EXECUTOR = 0x57F8C5C1950E70162778EE9643A9455D830407e1;
    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_UNIV3_FACTORY = 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;

    uint256 internal constant MAKER_PK = 0xB0B1;
    bytes32 internal constant PERMIT_TYPEHASH = keccak256(
        "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
    );

    function _buildEip2612MakerPermit(
        address token,
        uint256 ownerPk,
        address spender,
        uint256 value,
        uint256 deadline
    ) internal view returns (bytes memory) {
        address owner = vm.addr(ownerPk);
        uint256 nonce = IERC20Permit(token).nonces(owner);
        bytes32 domainSep = IERC20Permit(token).DOMAIN_SEPARATOR();
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSep, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerPk, digest);
        // 20-byte token + 224-byte ABI-encoded IERC20Permit params (matches SafeERC20.tryPermit case 224).
        return abi.encodePacked(token, abi.encode(owner, spender, value, deadline, v, r, s));
    }

    function _encodeSingleHopV3Route(
        uint128 amountIn,
        address tokenOut,
        address factory,
        int24 key
    ) internal pure returns (bytes memory) {
        bytes memory stepData = abi.encodePacked(factory, key);
        // v3 linear | FLAG_SINGLE_PULL (1) | 1 branch | uint128 amountIn | 1 step | adapterId 3 | tokenOut | dataLen 23 | stepData
        return abi.encodePacked(
            uint8(3),
            uint8(1),
            uint8(1),
            amountIn,
            uint8(1),
            uint16(3),
            tokenOut,
            uint16(stepData.length),
            stepData
        );
    }

    function _findLiveArcPairPool(address tokenA, address tokenB) internal view returns (address factory, int24 key) {
        int24[6] memory spacings = [int24(1), int24(10), int24(50), int24(100), int24(200), int24(2000)];
        address[3] memory slipFactories = [ARC_AERO_CL_FACTORY, ARC_AERO_CL_LEGACY, ARC_TOPAZ_FACTORY];
        for (uint256 f = 0; f < slipFactories.length; f++) {
            for (uint256 i = 0; i < spacings.length; i++) {
                address p = ISlipstreamFactory(slipFactories[f]).getPool(tokenA, tokenB, spacings[i]);
                if (p != address(0) && IV3PoolLike(p).liquidity() > 0) return (slipFactories[f], spacings[i]);
            }
        }
        uint24[4] memory fees = [uint24(100), uint24(500), uint24(3000), uint24(10000)];
        for (uint256 i = 0; i < fees.length; i++) {
            address p = IV3Factory(ARC_UNIV3_FACTORY).getPool(tokenA, tokenB, fees[i]);
            if (p != address(0) && IV3PoolLike(p).liquidity() > 0) return (ARC_UNIV3_FACTORY, int24(fees[i]));
        }
        revert("No live Arc pool found");
    }

    // =========================================================================
    // ARC MAINNET (5042) FORK TESTS
    // =========================================================================

    function testForkArc_CreateXGuardedDeploy_LiveExecutorV3_AndZeroApprovalPermit() public {
        vm.createSelectFork("https://rpc.mainnet.arc.io");
        assertEq(block.chainid, 5042);

        // Emulate Arc's native blocklist system precompile (0x1800...0001) which stock Foundry EVM lacks.
        vm.mockCall(
            0x1800000000000000000000000000000000000001,
            abi.encodeWithSignature("isBlocklisted(address)"),
            abi.encode(false)
        );

        // 1. Deploy AchLimitOrderProtocol via REAL CreateX guarded salt (deployer-bound, front-run proof).
        bytes memory initCode = abi.encodePacked(
            type(AchLimitOrderProtocol).creationCode,
            abi.encode(IWETH(ARC_UNSUPPORTED_WETH), SAFE)
        );
        bytes32 initCodeHash = keccak256(initCode);
        // Mined 8-leading-zero permissioned CreateX salt: [20B DEPLOYER][0x00][11B nonce]
        bytes32 salt = 0x5820cdcee868f395eb26fa9b00123f4b7530dc11000000ac42dc753401000000;
        bytes32 guardedSalt = keccak256(abi.encode(DEPLOYER, salt));
        address predicted = ICreateX(CREATEX).computeCreate2Address(guardedSalt, initCodeHash);
        assertEq(predicted, 0x00000000889E547Cee4774354dF428D4eD9C2aeB, "pinned 8-zero vanity address must match");

        // Front-runner using our exact salt from a different EOA CANNOT deploy to our predicted vanity address!
        // CreateX ignores the permissioned prefix for non-matching msg.sender and hashes to a totally different address.
        address frontRunner = makeAddr("frontRunner");
        vm.prank(frontRunner);
        address frontRunnerDeployed = ICreateX(CREATEX).deployCreate2(salt, initCode);
        assertNotEq(frontRunnerDeployed, predicted, "front-runner must NEVER hijack deployer's CreateX vanity address");

        // Real deployer succeeds at exact predicted address with Safe as owner from block 0!
        vm.prank(DEPLOYER);
        address deployed = ICreateX(CREATEX).deployCreate2(salt, initCode);
        assertEq(deployed, predicted, "CreateX address mismatch");

        AchLimitOrderProtocol lop = AchLimitOrderProtocol(payable(deployed));
        assertEq(lop.owner(), SAFE, "Arc LOP owner must be Safe atomically");

        bytes32 expectedDomain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("AchSwap Limit Orders"),
                keccak256("4"),
                uint256(5042),
                deployed
            )
        );
        assertEq(lop.DOMAIN_SEPARATOR(), expectedDomain, "Arc LOP EIP-712 domain mismatch");

        // 2. Deploy AchFeeTaker + AchLimitFiller bound to live AchRouteExecutorV3 + KyberSwap.
        address keeper = makeAddr("arcKeeper");
        address surplusSink = makeAddr("arcSurplusSink");
        address[] memory arcKeepers = new address[](1);
        arcKeepers[0] = keeper;
        vm.startPrank(DEPLOYER);
        AchFeeTaker feeTaker = new AchFeeTaker(deployed, IERC20(address(0)), ARC_UNSUPPORTED_WETH, SAFE);
        AchLimitFiller filler = new AchLimitFiller(
            deployed, ARC_EXECUTOR_V3, KYBER_ROUTER, arcKeepers, DEPLOYER, SAFE
        );
        vm.stopPrank();

        // 2b. Verify real Arc 0x3600 USDC EIP-2612 permit() works directly on Arc fork (L-05 check).
        {
            address usdcMaker = vm.addr(MAKER_PK);
            uint256 permitAmt = 25e6;
            uint256 permitExp = block.timestamp + 1 days;
            bytes memory rawPermit = _buildEip2612MakerPermit(ARC_USDC, MAKER_PK, deployed, permitAmt, permitExp);
            // Strip 20-byte token prefix and call IERC20Permit.permit directly to confirm FiatTokenV2.2 compatibility.
            bytes memory permitArgs = new bytes(224);
            for (uint256 i = 0; i < 224; i++) permitArgs[i] = rawPermit[20 + i];
            (bool okPermit,) = ARC_USDC.call(abi.encodePacked(IERC20Permit.permit.selector, permitArgs));
            assertTrue(okPermit, "Arc 0x3600 USDC EIP-2612 permit must succeed");
            assertEq(IERC20(ARC_USDC).allowance(usdcMaker, deployed), permitAmt, "Arc 0x3600 allowance set by permit");
        }

        // 3. Real live AchRouteExecutorV3 fill of a cirBTC -> WETH limit order on Arc with ZERO approval tx (EIP-2612 makerPermit)!
        //    (Using cirBTC -> WETH because Arc's 0x3600 USDC precompile calls custom system address 0x1800...0001
        //    which stock Foundry EVM does not emulate; we also verify 0x3600 EIP-2612 permit separately below.)
        address maker = vm.addr(MAKER_PK);
        deal(ARC_CIRBTC, maker, 1e8); // 1.0 cirBTC (8 decimals)
        assertEq(IERC20(ARC_CIRBTC).balanceOf(maker), 1e8);

        uint256 makingAmount = 0.01e8; // 0.01 cirBTC (~$700)
        uint256 takingAmount = 0.05 ether; // conservative WETH limit so live Arc Aero CL pool clears with surplus
        uint40 expiry = uint40(block.timestamp + 1 days);

        // Zero on-chain approve() tx — maker signs EIP-2612 permit on real Arc cirBTC FiatTokenV2.2!
        bytes memory makerPermit = _buildEip2612MakerPermit(ARC_CIRBTC, MAKER_PK, deployed, makingAmount, expiry);
        assertEq(IERC20(ARC_CIRBTC).allowance(maker, deployed), 0, "maker starts with 0 approval");

        (IOrderMixin.Order memory order, bytes memory extension) = _buildPublicAchOrder(
            101, maker, address(feeTaker), SAFE, ARC_CIRBTC, ARC_WETH,
            makingAmount, takingAmount, expiry, 0, false, makerPermit
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(deployed), order, MAKER_PK);

        (address poolFactory, int24 poolKey) = _findLiveArcPairPool(ARC_CIRBTC, ARC_WETH);
        bytes memory route = _encodeSingleHopV3Route(uint128(makingAmount), ARC_WETH, poolFactory, poolKey);
        (,, uint64 fcVersion) = IAchRouteExecutor(ARC_EXECUTOR_V3).feeConfig();
        bytes memory execCalldata = abi.encodeCall(
            IAchRouteExecutor.execute,
            (
                IAchRouteExecutor.SwapRequest({
                    tokenIn: ARC_CIRBTC,
                    tokenOut: ARC_WETH,
                    recipient: address(filler),
                    amountIn: makingAmount,
                    minNetAmountOut: takingAmount,
                    deadline: block.timestamp + 300,
                    feeConfigVersion: fcVersion
                }),
                IAchRouteExecutor.PartnerFeeConfig({recipient: address(0), bps: 0}),
                route
            )
        );

        uint256 safeBefore = IERC20(ARC_WETH).balanceOf(SAFE);
        uint256 makerBefore = IERC20(ARC_WETH).balanceOf(maker);

        vm.prank(keeper);
        (uint256 filledMaking,, , uint256 surplus) = filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: makingAmount,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: extension,
                swapTarget: ARC_EXECUTOR_V3,
                swapCalldata: execCalldata,
                minSurplus: 0.001 ether,
                surplusRecipient: surplusSink
            })
        );

        uint256 expectedFee = (takingAmount * ACH_FEE_1E5) / 100_000; // 0.05% of 0.05 WETH
        assertEq(filledMaking, makingAmount);
        assertEq(IERC20(ARC_WETH).balanceOf(maker) - makerBefore, takingAmount, "Arc maker net WETH exact");
        assertEq(IERC20(ARC_WETH).balanceOf(SAFE) - safeBefore, expectedFee, "Arc Safe 0.05% WETH exact");
        assertGt(surplus, 0.001 ether, "Arc keeper earned positive gas-cover surplus");
        assertEq(IERC20(ARC_WETH).balanceOf(surplusSink), surplus);
        assertEq(IERC20(ARC_CIRBTC).allowance(maker, deployed), 0, "exact permit left 0 standing allowance");
        assertEq(IERC20(ARC_CIRBTC).allowance(address(filler), ARC_EXECUTOR_V3), 0, "filler router allowance 0");
        assertEq(IERC20(ARC_WETH).allowance(address(filler), deployed), 0, "filler LOP allowance 0");
        assertEq(IERC20(ARC_WETH).balanceOf(address(filler)), 0, "filler resting WETH 0");
        assertEq(IERC20(ARC_WETH).balanceOf(address(feeTaker)), 0, "feeTaker resting WETH 0");

        // 4. Also test random public keeper filling an Arc EURC -> cirBTC order at t = 0s with 0.05% to Safe!
        {
            address publicBot = makeAddr("arcPublicBot");
            deal(ARC_EURC, maker, 1_000e6);
            deal(ARC_CIRBTC, publicBot, 1e8);
            uint256 eurcIn = 500e6;
            uint256 btcOut = 0.005e8;
            bytes memory eurcPermit = _buildEip2612MakerPermit(ARC_EURC, MAKER_PK, deployed, eurcIn, expiry);
            (IOrderMixin.Order memory pubOrder, bytes memory pubExt) = _buildPublicAchOrder(
                102, maker, address(feeTaker), SAFE, ARC_EURC, ARC_CIRBTC,
                eurcIn, btcOut, expiry, 0, false, eurcPermit
            );
            (bytes32 pr, bytes32 pvs,) = _signOrderCompact(IOrderMixin(deployed), pubOrder, MAKER_PK);
            (TakerTraits pTraits, bytes memory pArgs) = _buildPublicTakerArgs(true, pubExt);

            uint256 safeBtcBefore = IERC20(ARC_CIRBTC).balanceOf(SAFE);
            uint256 makerBtcBefore = IERC20(ARC_CIRBTC).balanceOf(maker);

            vm.startPrank(publicBot);
            IERC20(ARC_CIRBTC).approve(deployed, type(uint256).max);
            lop.fillOrderArgs(pubOrder, pr, pvs, eurcIn, pTraits, pArgs);
            vm.stopPrank();

            assertEq(IERC20(ARC_CIRBTC).balanceOf(maker) - makerBtcBefore, btcOut, "Arc public fill maker exact");
            assertEq(
                IERC20(ARC_CIRBTC).balanceOf(SAFE) - safeBtcBefore,
                (btcOut * ACH_FEE_1E5) / 100_000,
                "Arc public fill Safe 0.05% exact"
            );
            assertEq(IERC20(ARC_EURC).allowance(maker, deployed), 0, "Arc EURC exact permit left 0 allowance");
        }
    }

    // =========================================================================
    // BASE MAINNET (8453) FORK TESTS — CANONICAL AUDITED 1INCH LOP V4
    // =========================================================================

    function testForkBase_Canonical1inchLOP_PublicFill_EthUnwrap_AndLiveExecutor() public {
        vm.createSelectFork("https://mainnet.base.org");
        assertEq(block.chainid, 8453);
        assertGt(BASE_CANONICAL_LOP_V4.code.length, 20_000, "canonical 1inch LOP v4 must exist on Base");

        ICanonicalLOPv4 lop = ICanonicalLOPv4(BASE_CANONICAL_LOP_V4);
        // L-05 regression: verify exact live Base EIP-712 domain ("1inch Aggregation Router", "6") and uint96 epoch API.
        (, string memory domName, string memory domVer, uint256 domChain, address domAddr,,) = lop.eip712Domain();
        assertEq(domName, "1inch Aggregation Router");
        assertEq(domVer, "6");
        assertEq(domChain, 8453);
        assertEq(domAddr, BASE_CANONICAL_LOP_V4);

        address keeper = makeAddr("baseKeeper");
        address surplusSink = makeAddr("baseSurplusSink");
        address publicBot = makeAddr("basePublicBot");
        address[] memory baseKeepers = new address[](1);
        baseKeepers[0] = keeper;

        vm.startPrank(DEPLOYER);
        AchFeeTaker feeTaker = new AchFeeTaker(BASE_CANONICAL_LOP_V4, IERC20(address(0)), BASE_WETH, SAFE);
        AchLimitFiller filler = new AchLimitFiller(
            BASE_CANONICAL_LOP_V4, BASE_EXECUTOR, KYBER_ROUTER, baseKeepers, DEPLOYER, SAFE
        );
        vm.stopPrank();

        assertEq(feeTaker.owner(), SAFE);
        assertEq(filler.owner(), SAFE);

        address maker = vm.addr(MAKER_PK);
        deal(BASE_USDC, maker, 20_000e6);
        uint40 expiry = uint40(block.timestamp + 1 days);

        // 1. Random public keeper fills at t = 0s with native ETH payout (unwrapWeth = true) + ZERO approval tx (EIP-2612 permit)!
        {
            uint256 makingAmount = 2_000e6; // 2,000 USDC
            uint256 takingAmount = 0.5 ether; // 0.5 ETH net to maker
            bytes memory permit = _buildEip2612MakerPermit(
                BASE_USDC, MAKER_PK, BASE_CANONICAL_LOP_V4, makingAmount, expiry
            );

            (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
                201, maker, address(feeTaker), SAFE, BASE_USDC, BASE_WETH,
                makingAmount, takingAmount, expiry, 0, true, permit // unwrapWeth = true -> native ETH!
            );
            (bytes32 r, bytes32 vs,) = _signOrderCompact(lop, order, MAKER_PK);
            (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

            // Fee-strip attack on canonical 1inch LOP v4 MUST revert!
            bytes memory forgedExt = _buildAchFeeExtension(address(feeTaker), publicBot, 0, hex"00", permit);
            (TakerTraits forgedTraits, bytes memory forgedArgs) = _buildPublicTakerArgs(true, forgedExt);
            vm.prank(publicBot);
            vm.expectRevert(OrderLib.InvalidExtensionHash.selector);
            lop.fillOrderArgs(order, r, vs, makingAmount, forgedTraits, forgedArgs);

            // Legitimate public keeper fills at t = 0s with WETH; maker & Safe receive native ETH!
            deal(BASE_WETH, publicBot, 1 ether);
            uint256 makerEthBefore = maker.balance;
            uint256 safeEthBefore = SAFE.balance;

            vm.startPrank(publicBot);
            IERC20(BASE_WETH).approve(BASE_CANONICAL_LOP_V4, type(uint256).max);
            lop.fillOrderArgs(order, r, vs, makingAmount, traits, args);
            vm.stopPrank();

            assertEq(maker.balance - makerEthBefore, 0.5 ether, "Base maker exact native ETH");
            assertEq(SAFE.balance - safeEthBefore, 0.00025 ether, "Base Safe exact 0.05% native ETH");
            assertEq(address(feeTaker).balance, 0, "Base feeTaker holds 0 ETH");
            assertEq(IERC20(BASE_USDC).allowance(maker, BASE_CANONICAL_LOP_V4), 0, "exact permit left 0 allowance");
        }

        // 2. Real live AchRouteExecutorBase swap (USDC -> WETH on live Base Uniswap V3 500 pool) inside AchLimitFiller!
        {
            uint256 makingAmount = 1_000e6; // 1,000 USDC
            uint256 takingAmount = 0.1 ether; // conservative target so live Base UniV3 0.05% pool clears with surplus
            bytes memory permit = _buildEip2612MakerPermit(
                BASE_USDC, MAKER_PK, BASE_CANONICAL_LOP_V4, makingAmount, expiry
            );

            (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
                202, maker, address(feeTaker), SAFE, BASE_USDC, BASE_WETH,
                makingAmount, takingAmount, expiry, 0, false, permit
            );
            (bytes32 r, bytes32 vs,) = _signOrderCompact(lop, order, MAKER_PK);

            bytes memory route = _encodeSingleHopV3Route(
                uint128(makingAmount), BASE_WETH, BASE_UNIV3_FACTORY, int24(500)
            );
            (,, uint64 fcVersion) = IAchRouteExecutor(BASE_EXECUTOR).feeConfig();
            bytes memory execCalldata = abi.encodeCall(
                IAchRouteExecutor.execute,
                (
                    IAchRouteExecutor.SwapRequest({
                        tokenIn: BASE_USDC,
                        tokenOut: BASE_WETH,
                        recipient: address(filler),
                        amountIn: makingAmount,
                        minNetAmountOut: takingAmount,
                        deadline: block.timestamp + 300,
                        feeConfigVersion: fcVersion
                    }),
                    IAchRouteExecutor.PartnerFeeConfig({recipient: address(0), bps: 0}),
                    route
                )
            );

            uint256 safeWethBefore = IERC20(BASE_WETH).balanceOf(SAFE);
            uint256 makerWethBefore = IERC20(BASE_WETH).balanceOf(maker);

            vm.prank(keeper);
            (,,, uint256 surplus) = filler.fillOrder(
                AchLimitFiller.FillParams({
                    order: order,
                    r: r,
                    vs: vs,
                    amount: makingAmount,
                    isMakingAmount: true,
                    skipMakerPermit: false,
                    threshold: 0,
                    extension: ext,
                    swapTarget: BASE_EXECUTOR,
                    swapCalldata: execCalldata,
                    minSurplus: 0.001 ether,
                    surplusRecipient: surplusSink
                })
            );

            assertEq(IERC20(BASE_WETH).balanceOf(maker) - makerWethBefore, 0.1 ether, "Base maker net WETH");
            assertEq(IERC20(BASE_WETH).balanceOf(SAFE) - safeWethBefore, 0.00005 ether, "Base Safe 0.05% WETH");
            assertGt(surplus, 0.001 ether, "Base keeper earned surplus");
            assertEq(IERC20(BASE_WETH).balanceOf(surplusSink), surplus);
            assertEq(IERC20(BASE_USDC).allowance(address(filler), BASE_EXECUTOR), 0);
            assertEq(IERC20(BASE_WETH).allowance(address(filler), BASE_CANONICAL_LOP_V4), 0);
            assertEq(IERC20(BASE_WETH).balanceOf(address(filler)), 0);

            // 3. Verify live Base uint96 epoch bulk-cancel works on canonical 0x1111...2A65!
            assertEq(lop.epoch(maker, 0), 0);
            vm.prank(maker);
            lop.increaseEpoch(0);
            assertEq(lop.epoch(maker, 0), 1);
        }
    }
}
