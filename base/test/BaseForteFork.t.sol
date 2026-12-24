// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchForteAdapterBase} from "../src/adapters/AchForteAdapterBase.sol";

interface ILiveFortePoolView {
    function simSwap(address _tokenIn, uint256 _amountIn)
        external
        view
        returns (uint256 amountOut, uint256 lpFeeAmount, uint256 protocolFeeAmount);
}

/// @title BaseForteForkTest
/// @notice Live Base Mainnet (8453) fork proof against the LIVE deployed `AchRouteExecutorBase`
///         (`0x57F8…07e1`), verifying the exact 48h schedule + Safe activate flow and live
///         bidirectional swaps on Forte Dynamic AMM (`ALTBCPool`) WETH/USDC & WETH/USDT pools.
contract BaseForteForkTest is Test {
    address internal constant LIVE_EXECUTOR = 0x57F8C5C1950E70162778EE9643A9455D830407e1;
    address internal constant BASE_SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant BASE_OPERATOR = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;
    address internal constant FORTE_LP_TOKEN = 0x245d352067e2A06Fcdc8F8b63a0c330B2A713c70;

    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant USDT = 0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2;

    // Live Forte AMM pools on Base Mainnet
    address internal constant FORTE_WETH_USDC_0 = 0x423a5755a53055D414Dee96a286DF06215faDCf7;
    address internal constant FORTE_WETH_USDT_0 = 0x24c804E5A21832F45d6609335b2B490870D21b87;
    address internal constant FORTE_WETH_USDT_4BP = 0x02571e761F3f642361D05b7730b26e36D4f6587f;

    address internal constant TRADER = address(0xA11CE01);

    AchRouteExecutorBase internal executor;
    AchForteAdapterBase internal adapter;
    uint64 internal feeVersion;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string("https://base-rpc.publicnode.com"));
        vm.createSelectFork(rpc);

        executor = AchRouteExecutorBase(payable(LIVE_EXECUTOR));
        (,, feeVersion) = executor.feeConfig();

        adapter = new AchForteAdapterBase(LIVE_EXECUTOR, FORTE_LP_TOKEN);

        // Operator schedules Adapter 27 (starts 48h timelock)
        vm.prank(BASE_OPERATOR);
        executor.scheduleAdapter(27, address(adapter));

        // Activating before 48h must revert Timelocked()
        vm.prank(BASE_SAFE);
        vm.expectRevert(AchRouteExecutorBase.Timelocked.selector);
        executor.activateAdapter(27);

        // After 48h, Safe activates Adapter 27
        vm.warp(block.timestamp + 2 days);
        vm.prank(BASE_SAFE);
        executor.activateAdapter(27);

        (address impl, bool active) = executor.adapters(27);
        assertEq(impl, address(adapter));
        assertTrue(active);
    }

    function _route(uint128 amountIn, address tokenOut, address pool) internal pure returns (bytes memory) {
        bytes memory data = abi.encodePacked(pool);
        return abi.encodePacked(
            uint8(3), // ROUTE_VERSION_LINEAR
            uint8(1), // FLAG_SINGLE_PULL
            uint8(1), // 1 branch
            amountIn,
            uint8(1), // 1 step
            uint16(27),
            tokenOut,
            uint16(data.length),
            data
        );
    }

    function _execErc20(address tokenIn, address tokenOut, uint256 amountIn, address pool)
        internal
        returns (uint256 netOut, uint256 gasUsed)
    {
        (uint256 expectedOut,,) = ILiveFortePoolView(pool).simSwap(tokenIn, amountIn);
        assertGt(expectedOut, 0, "simSwap returned 0");

        deal(tokenIn, TRADER, amountIn);
        bytes memory route = _route(uint128(amountIn), tokenOut, pool);

        vm.startPrank(TRADER);
        IERC20(tokenIn).approve(LIVE_EXECUTOR, amountIn);
        uint256 g0 = gasleft();
        netOut = executor.execute(
            AchRouteExecutorBase.SwapRequest({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                recipient: TRADER,
                amountIn: amountIn,
                minNetAmountOut: expectedOut,
                deadline: block.timestamp + 60,
                feeConfigVersion: feeVersion
            }),
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0}),
            route
        );
        gasUsed = g0 - gasleft();
        vm.stopPrank();

        assertEq(netOut, expectedOut, "executed netOut must exactly match simSwap");
        assertEq(IERC20(tokenIn).allowance(address(adapter), pool), 0, "non-zero residual allowance");
        assertEq(IERC20(tokenIn).balanceOf(address(adapter)), 0, "residual input on adapter");
        assertEq(IERC20(tokenOut).balanceOf(LIVE_EXECUTOR), 0, "residual output on executor");
    }

    function testFork_forte_WETH_USDC_bothDirections() public {
        (uint256 outUsdc, uint256 gas1) = _execErc20(WETH, USDC, 1 ether, FORTE_WETH_USDC_0);
        console2.log("Forte 1 WETH -> USDC:", outUsdc, "gas:", gas1);

        (uint256 outWeth, uint256 gas2) = _execErc20(USDC, WETH, 1_000e6, FORTE_WETH_USDC_0);
        console2.log("Forte 1000 USDC -> WETH:", outWeth, "gas:", gas2);
    }

    function testFork_forte_WETH_USDT_zeroFeeAnd4bp_bothDirections() public {
        (uint256 outUsdt0, uint256 gas1) = _execErc20(WETH, USDT, 1 ether, FORTE_WETH_USDT_0);
        console2.log("Forte 0bp 1 WETH -> USDT:", outUsdt0, "gas:", gas1);

        (uint256 outWeth0, uint256 gas2) = _execErc20(USDT, WETH, 1_000e6, FORTE_WETH_USDT_0);
        console2.log("Forte 0bp 1000 USDT -> WETH:", outWeth0, "gas:", gas2);

        (uint256 outUsdt4, uint256 gas3) = _execErc20(WETH, USDT, 1 ether, FORTE_WETH_USDT_4BP);
        console2.log("Forte 4bp 1 WETH -> USDT:", outUsdt4, "gas:", gas3);

        (uint256 outWeth4, uint256 gas4) = _execErc20(USDT, WETH, 1_000e6, FORTE_WETH_USDT_4BP);
        console2.log("Forte 4bp 1000 USDT -> WETH:", outWeth4, "gas:", gas4);
    }

    function testFork_forte_nativeETH_bothDirections() public {
        // Native ETH -> USDC
        (uint256 expectedUsdc,,) = ILiveFortePoolView(FORTE_WETH_USDC_0).simSwap(WETH, 0.5 ether);
        vm.deal(TRADER, 1 ether);
        vm.prank(TRADER);
        uint256 gotUsdc = executor.execute{value: 0.5 ether}(
            AchRouteExecutorBase.SwapRequest({
                tokenIn: address(0),
                tokenOut: USDC,
                recipient: TRADER,
                amountIn: 0.5 ether,
                minNetAmountOut: expectedUsdc,
                deadline: block.timestamp + 60,
                feeConfigVersion: feeVersion
            }),
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0}),
            _route(uint128(0.5 ether), USDC, FORTE_WETH_USDC_0)
        );
        assertEq(gotUsdc, expectedUsdc);

        // USDC -> Native ETH
        (uint256 expectedEth,,) = ILiveFortePoolView(FORTE_WETH_USDC_0).simSwap(USDC, 500e6);
        deal(USDC, TRADER, 500e6);
        uint256 ethBefore = TRADER.balance;
        vm.startPrank(TRADER);
        IERC20(USDC).approve(LIVE_EXECUTOR, 500e6);
        uint256 gotEth = executor.execute(
            AchRouteExecutorBase.SwapRequest({
                tokenIn: USDC,
                tokenOut: address(0),
                recipient: TRADER,
                amountIn: 500e6,
                minNetAmountOut: expectedEth,
                deadline: block.timestamp + 60,
                feeConfigVersion: feeVersion
            }),
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0}),
            _route(uint128(500e6), WETH, FORTE_WETH_USDC_0)
        );
        vm.stopPrank();
        assertEq(gotEth, expectedEth);
        assertEq(TRADER.balance - ethBefore, expectedEth);
    }
}
