// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchSponsoredExecutorBaseV5} from "../src/AchSponsoredExecutorBaseV5.sol";
import {DeployBaseSponsoredV5} from "../script/DeployBaseSponsoredV5.s.sol";
import {MockERC20} from "./mocks/BaseTestMocks.sol";

/// @notice Harness to invoke DeployBaseSponsoredV5._deploy() and _verifyPostState() inside fork tests.
contract DeployBaseSponsoredV5Harness is DeployBaseSponsoredV5 {
    function deployAndVerify() external returns (AchSponsoredExecutorBaseV5 exec, uint256 gasUsed) {
        address[] memory relayers = _defaultRelayers();
        preflight(SAFE_OWNER, OPERATOR, relayers);
        uint256 g0 = gasleft();
        exec = _deploy(SAFE_OWNER, OPERATOR, relayers);
        gasUsed = g0 - gasleft();
        _verifyPostState(exec, SAFE_OWNER, OPERATOR, relayers);
    }
}

/// @notice Minimal fork swap target verifying real Base token transferFrom & ERC20/ETH payouts.
contract MockBaseForkTargetV5 {
    using SafeERC20 for IERC20;

    function swapToErc20(address tokenIn, address tokenOut, uint256 amountIn, address recipient, uint256 outAmount)
        external
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(recipient, outAmount);
    }

    function swapToNative(address tokenIn, uint256 amountIn, address recipient, uint256 ethOut) external {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        (bool ok,) = recipient.call{value: ethOut}("");
        require(ok, "eth send failed");
    }

    receive() external payable {}
}

/// @notice LIVE Base Mainnet (8453) fork tests against REAL USDC, REAL EURC, REAL cbBTC,
///         REAL canonical Permit2, and LIVE deployed AchRouteExecutorBase.
///         Skips cleanly when run without `--fork-url https://mainnet.base.org`.
contract AchSponsoredExecutorBaseV5ForkTest is Test {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant SAFE_OWNER = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant OPERATOR = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant EURC = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address internal constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    address internal constant ROUTE_EXECUTOR_BASE = 0x57F8C5C1950E70162778EE9643A9455D830407e1;
    address internal constant KYBER_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;
    address internal constant LIFI_DIAMOND = 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;
    address internal constant UNISWAP_V3_FACTORY = 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;

    address internal constant RELAYER_1 = 0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC;
    address internal constant RELAYER_2 = 0x6e0df2d65d309b55B217B5237657302386E75584;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    uint256 internal userPk = 0xBA5E0012345;
    address internal user;

    function _skipIfNotBaseFork() internal view returns (bool) {
        return block.chainid != 8453 || PERMIT2.code.length == 0;
    }

    function _deployForkedWithMockTarget()
        internal
        returns (AchSponsoredExecutorBaseV5 exec, MockBaseForkTargetV5 target, MockERC20 outTok)
    {
        DeployBaseSponsoredV5Harness harness = new DeployBaseSponsoredV5Harness();
        (exec,) = harness.deployAndVerify();

        target = new MockBaseForkTargetV5();
        outTok = new MockERC20("ForkOut", "FOUT", 18);
        outTok.mint(address(target), 10_000_000e18);
        vm.deal(address(target), 10 ether);

        vm.startPrank(SAFE_OWNER);
        exec.addTarget(address(target));
        exec.addApprovalTarget(address(target));
        vm.stopPrank();

        user = vm.addr(userPk);
    }

    function _signRealPermit(address token, address owner_, uint256 value_, uint256 deadline_, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        uint256 nonce_ = IERC20Permit(token).nonces(owner_);
        bytes32 domainSep = IERC20Permit(token).DOMAIN_SEPARATOR();
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner_, PERMIT2, value_, nonce_, deadline_));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSep, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signSwap(AchSponsoredExecutorBaseV5 exec, AchSponsoredExecutorBaseV5.Order memory o, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = exec.signingDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function testFork_DeployScriptAtomicInvariantsAndNoCbETH() public {
        if (_skipIfNotBaseFork()) return;

        DeployBaseSponsoredV5Harness harness = new DeployBaseSponsoredV5Harness();
        (AchSponsoredExecutorBaseV5 exec, uint256 deployGas) = harness.deployAndVerify();
        console2.log("AchSponsoredExecutorBaseV5 atomic deploy gas (internal):", deployGas);

        assertEq(exec.owner(), SAFE_OWNER);
        assertEq(exec.operator(), OPERATOR);
        assertFalse(exec.paused());
        assertTrue(exec.relayerEnforcement());
        assertEq(exec.getInputTokens().length, 3);
        assertTrue(exec.isInputToken(USDC));
        assertTrue(exec.isInputToken(EURC));
        assertTrue(exec.isInputToken(CBBTC));
        assertFalse(exec.isInputToken(CBETH), "cbETH MUST NOT be allowlisted");
        assertEq(exec.getExecutionTargets().length, 3);
        assertTrue(exec.isExecutionTarget(ROUTE_EXECUTOR_BASE));
        assertTrue(exec.isExecutionTarget(KYBER_ROUTER));
        assertTrue(exec.isExecutionTarget(LIFI_DIAMOND));
        assertEq(exec.getApprovalTargets().length, 3);
        assertTrue(exec.isApprovalTarget(ROUTE_EXECUTOR_BASE));
        assertTrue(exec.isApprovalTarget(KYBER_ROUTER));
        assertTrue(exec.isApprovalTarget(LIFI_DIAMOND));
        assertEq(exec.getRelayers().length, 2);
        assertTrue(exec.isRelayer(RELAYER_1));
        assertTrue(exec.isRelayer(RELAYER_2));
    }

    function testFork_RealBaseUSDC_ZeroGas_FrontRunSafe_ZeroResidualAllowance() public {
        if (_skipIfNotBaseFork()) return;
        (AchSponsoredExecutorBaseV5 exec, MockBaseForkTargetV5 target, MockERC20 outTok) =
            _deployForkedWithMockTarget();

        uint256 amountIn6 = 25_000_000; // 25 USDC
        deal(USDC, user, amountIn6);
        assertEq(user.balance, 0);
        assertEq(IERC20(USDC).allowance(user, PERMIT2), 0);

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: USDC,
            amountIn: amountIn6,
            nonce: 1001,
            deadline: block.timestamp + 1200,
            target: address(target),
            spender: address(target),
            tokenOut: address(outTok),
            minAmountOut: amountIn6 * 2,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockBaseForkTargetV5.swapToErc20.selector, USDC, address(outTok), amountIn6, user, amountIn6 * 2
            )
        });

        bytes memory permitSig = _signRealPermit(USDC, user, amountIn6, o.deadline, userPk);
        bytes memory swapSig = _signSwap(exec, o, userPk);

        // Simulate mempool front-runner executing USDC.permit() before relayer
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(permitSig, 32))
            s := mload(add(permitSig, 64))
            v := byte(0, mload(add(permitSig, 96)))
        }
        vm.prank(makeAddr("frontrunner"));
        IERC20Permit(USDC).permit(user, PERMIT2, amountIn6, o.deadline, v, r, s);
        assertEq(IERC20(USDC).allowance(user, PERMIT2), amountIn6);

        vm.prank(RELAYER_1);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn6 * 2);
        assertEq(user.balance, 0);
        assertEq(IERC20(USDC).balanceOf(user), 0);
        assertEq(IERC20(USDC).allowance(user, PERMIT2), 0, "USDC allowance MUST return to 0");
    }

    function testFork_RealBaseEURC_ZeroGas_NativeEthPayout_ZeroResidualAllowance() public {
        if (_skipIfNotBaseFork()) return;
        (AchSponsoredExecutorBaseV5 exec, MockBaseForkTargetV5 target,) = _deployForkedWithMockTarget();

        uint256 amountIn6 = 50_000_000; // 50 EURC
        uint256 ethOut = 0.02 ether;
        deal(EURC, user, amountIn6);
        assertEq(user.balance, 0);
        assertEq(IERC20(EURC).allowance(user, PERMIT2), 0);

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: EURC,
            amountIn: amountIn6,
            nonce: 2002,
            deadline: block.timestamp + 1200,
            target: address(target),
            spender: address(target),
            tokenOut: address(0),
            minAmountOut: ethOut,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockBaseForkTargetV5.swapToNative.selector, EURC, amountIn6, address(exec), ethOut
            )
        });

        bytes memory permitSig = _signRealPermit(EURC, user, amountIn6, o.deadline, userPk);
        bytes memory swapSig = _signSwap(exec, o, userPk);

        vm.prank(RELAYER_2);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, ethOut);
        assertEq(user.balance, ethOut);
        assertEq(IERC20(EURC).balanceOf(user), 0);
        assertEq(IERC20(EURC).allowance(user, PERMIT2), 0, "EURC allowance MUST return to 0");
        assertEq(address(exec).balance, 0);
    }

    function testFork_RealBaseCbBTC_ZeroGas_ZeroResidualAllowance() public {
        if (_skipIfNotBaseFork()) return;
        (AchSponsoredExecutorBaseV5 exec, MockBaseForkTargetV5 target, MockERC20 outTok) =
            _deployForkedWithMockTarget();

        uint256 amountIn8 = 100_000; // 0.001 cbBTC
        deal(CBBTC, user, amountIn8);
        assertEq(user.balance, 0);
        assertEq(IERC20(CBBTC).allowance(user, PERMIT2), 0);

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: CBBTC,
            amountIn: amountIn8,
            nonce: 3003,
            deadline: block.timestamp + 1200,
            target: address(target),
            spender: address(target),
            tokenOut: address(outTok),
            minAmountOut: amountIn8 * 2,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockBaseForkTargetV5.swapToErc20.selector, CBBTC, address(outTok), amountIn8, user, amountIn8 * 2
            )
        });

        bytes memory permitSig = _signRealPermit(CBBTC, user, amountIn8, o.deadline, userPk);
        bytes memory swapSig = _signSwap(exec, o, userPk);

        vm.prank(RELAYER_1);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn8 * 2);
        assertEq(user.balance, 0);
        assertEq(IERC20(CBBTC).balanceOf(user), 0);
        assertEq(IERC20(CBBTC).allowance(user, PERMIT2), 0, "cbBTC allowance MUST return to 0");
    }

    /// @notice End-to-end live Base Mainnet swap: 0-ETH wallet swaps real USDC -> native ETH via LIVE
    ///         deployed `AchRouteExecutorBase` (Uniswap V3 0.05% pool) + 12 bps gasless partner fee to Safe.
    function testFork_LiveAchRouteExecutorBase_UsdcToNativeEth_ZeroApproval() public {
        if (_skipIfNotBaseFork()) return;

        DeployBaseSponsoredV5Harness harness = new DeployBaseSponsoredV5Harness();
        (AchSponsoredExecutorBaseV5 exec,) = harness.deployAndVerify();
        user = vm.addr(userPk);

        uint256 amountIn6 = 10_000_000; // 10 USDC
        deal(USDC, user, amountIn6);
        assertEq(user.balance, 0);
        assertEq(IERC20(USDC).allowance(user, PERMIT2), 0);

        // Encode v3 linear single-hop route on Adapter 3 (Uniswap V3 USDC/WETH 0.05% pool)
        bytes memory stepData = abi.encodePacked(UNISWAP_V3_FACTORY, uint24(500));
        bytes memory route = abi.encodePacked(
            uint8(3),
            uint8(0),
            uint8(1),
            uint128(amountIn6),
            uint8(1),
            uint16(3),
            WETH,
            uint16(stepData.length),
            stepData
        );

        (,, uint64 feeVer) = AchRouteExecutorBase(payable(ROUTE_EXECUTOR_BASE)).feeConfig();
        AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
            tokenIn: USDC,
            tokenOut: address(0),
            recipient: user,
            amountIn: amountIn6,
            minNetAmountOut: 1,
            deadline: block.timestamp + 1200,
            feeConfigVersion: feeVer
        });
        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: SAFE_OWNER, bps: 12});

        bytes memory callData =
            abi.encodeWithSelector(AchRouteExecutorBase.execute.selector, req, partner, route);

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: USDC,
            amountIn: amountIn6,
            nonce: 4004,
            deadline: block.timestamp + 1200,
            target: ROUTE_EXECUTOR_BASE,
            spender: ROUTE_EXECUTOR_BASE,
            tokenOut: address(0),
            minAmountOut: 1,
            recipient: user,
            value: 0,
            callData: callData
        });

        bytes memory permitSig = _signRealPermit(USDC, user, amountIn6, o.deadline, userPk);
        bytes memory swapSig = _signSwap(exec, o, userPk);

        uint256 safeWethBefore = IERC20(WETH).balanceOf(SAFE_OWNER);

        vm.prank(RELAYER_1);
        uint256 netEthOut = exec.executeWithPermit(o, swapSig, permitSig);

        assertGt(netEthOut, 0, "must receive native ETH");
        assertEq(user.balance, netEthOut, "0-ETH wallet received exact native ETH output");
        assertEq(IERC20(USDC).balanceOf(user), 0, "all USDC spent");
        assertEq(IERC20(USDC).allowance(user, PERMIT2), 0, "USDC allowance MUST return to 0");
        assertEq(IERC20(USDC).allowance(address(exec), ROUTE_EXECUTOR_BASE), 0, "executor approval MUST return to 0");
        assertGt(IERC20(WETH).balanceOf(SAFE_OWNER), safeWethBefore, "Safe received 12 bps WETH gasless fee");
        assertEq(address(exec).balance, 0);
        console2.log("Live Base 10 USDC -> native ETH (0-approval, 0-gas wallet) wei out:", netEthOut);
    }
}
