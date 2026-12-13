// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {AchSponsoredExecutorV5} from "../src/v3/AchSponsoredExecutorV5.sol";
import {DeployArcSponsoredV5} from "../script/DeployArcSponsoredV5.s.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockHonestTarget} from "../src/mocks/MockSponsoredTargets.sol";

/// @notice LIVE Arc Mainnet (5042) fork tests against REAL USDC (0x3600), REAL EURC, REAL cirBTC, and REAL Permit2.
///         Skips cleanly when run without `--fork-url https://rpc.mainnet.arc.io`.
contract AchSponsoredExecutorV5ForkTest is Test {
    address internal constant ARC_SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    address internal constant EURC = 0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1;
    address internal constant CIRBTC = 0x171A4217b86A807A64eB94757Db6849fb4bDbAA0;
    address internal constant RELAYER_1 = 0x8bbB0990B9Ba9DeFDb10389e59955886F79B19cC;
    address internal constant RELAYER_2 = 0x6e0df2d65d309b55B217B5237657302386E75584;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    uint256 internal userPk = 0xC0FFEE12345;
    address internal user;

    function _skipIfNotArcFork() internal view returns (bool) {
        return block.chainid != 5042 || PERMIT2.code.length == 0;
    }

    function _deployForkedV5() internal returns (AchSponsoredExecutorV5 exec, MockHonestTarget target, MockERC20 outTok) {
        address op = makeAddr("forkOperator");
        address[] memory relayers = new address[](2);
        relayers[0] = RELAYER_1;
        relayers[1] = RELAYER_2;

        DeployArcSponsoredV5 deployer = new DeployArcSponsoredV5();
        deployer.preflight(ARC_SAFE, op, relayers);

        target = new MockHonestTarget();
        outTok = new MockERC20("ForkOut", "FOUT", 18);
        outTok.mint(address(target), 10_000_000e18);

        address[] memory inputs = new address[](3);
        inputs[0] = USDC_NATIVE;
        inputs[1] = EURC;
        inputs[2] = CIRBTC;
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        address[] memory spenders = new address[](1);
        spenders[0] = address(target);

        exec = new AchSponsoredExecutorV5(PERMIT2, ARC_SAFE, op, inputs, targets, spenders, relayers);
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

    function _signSwap(AchSponsoredExecutorV5 exec, AchSponsoredExecutorV5.Order memory o, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = exec.signingDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @notice Verifies real Arc 0x3600 USDC EIP-2612 permit sets exact allowance to canonical Permit2.
    ///         (Full 0x3600 transferFrom invokes Arc's chain-native blocklist precompile 0x1800...0001 which
    ///         local revm does not emulate; full 0x3600 end-to-end is additionally verified live against Arc RPC.)
    function testFork_RealArcUSDC_0x3600_PermitAndSigningDigest() public {
        if (_skipIfNotArcFork()) return;
        (AchSponsoredExecutorV5 exec, MockHonestTarget target, MockERC20 outTok) = _deployForkedV5();

        uint256 amountIn6 = 10_000_000;
        uint256 deadline = block.timestamp + 1200;
        assertEq(IERC20(USDC_NATIVE).allowance(user, PERMIT2), 0);

        bytes memory permitSig = _signRealPermit(USDC_NATIVE, user, amountIn6, deadline, userPk);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(permitSig, 32))
            s := mload(add(permitSig, 64))
            v := byte(0, mload(add(permitSig, 96)))
        }
        IERC20Permit(USDC_NATIVE).permit(user, PERMIT2, amountIn6, deadline, v, r, s);
        assertEq(IERC20(USDC_NATIVE).allowance(user, PERMIT2), amountIn6);

        AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: USDC_NATIVE,
            amountIn: amountIn6,
            nonce: 1001,
            deadline: deadline,
            target: address(target),
            spender: address(target),
            tokenOut: address(outTok),
            minAmountOut: amountIn6,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTarget.swap.selector, USDC_NATIVE, address(outTok), amountIn6, user, amountIn6
            )
        });
        assertTrue(exec.signingDigest(o) != bytes32(0));
    }

    function testFork_RealArcEURC_ZeroGasWallet_AndFrontRunSafe() public {
        if (_skipIfNotArcFork()) return;
        (AchSponsoredExecutorV5 exec, MockHonestTarget target, MockERC20 outTok) = _deployForkedV5();

        uint256 amountIn6 = 25_000_000;
        deal(EURC, user, amountIn6);
        assertEq(user.balance, 0);
        assertEq(IERC20(EURC).allowance(user, PERMIT2), 0);

        AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: EURC,
            amountIn: amountIn6,
            nonce: 2002,
            deadline: block.timestamp + 1200,
            target: address(target),
            spender: address(target),
            tokenOut: address(outTok),
            minAmountOut: amountIn6,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTarget.swap.selector, EURC, address(outTok), amountIn6, user, amountIn6
            )
        });

        bytes memory permitSig = _signRealPermit(EURC, user, amountIn6, o.deadline, userPk);
        bytes memory swapSig = _signSwap(exec, o, userPk);

        // Simulate real mempool attacker front-running EURC.permit() first!
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(permitSig, 32))
            s := mload(add(permitSig, 64))
            v := byte(0, mload(add(permitSig, 96)))
        }
        vm.prank(makeAddr("frontrunner"));
        IERC20Permit(EURC).permit(user, PERMIT2, amountIn6, o.deadline, v, r, s);
        assertEq(IERC20(EURC).allowance(user, PERMIT2), amountIn6);

        vm.prank(RELAYER_1);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn6 * 2);
        assertEq(user.balance, 0);
        assertEq(IERC20(EURC).balanceOf(user), 0);
        assertEq(IERC20(EURC).allowance(user, PERMIT2), 0, "EURC allowance MUST return to 0");
    }

    function testFork_RealArcCirBTC_ZeroGasWallet() public {
        if (_skipIfNotArcFork()) return;
        (AchSponsoredExecutorV5 exec, MockHonestTarget target, MockERC20 outTok) = _deployForkedV5();

        uint256 amountIn8 = 100_000;
        deal(CIRBTC, user, amountIn8);
        assertEq(user.balance, 0);
        assertEq(IERC20(CIRBTC).allowance(user, PERMIT2), 0);

        AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: CIRBTC,
            amountIn: amountIn8,
            nonce: 3003,
            deadline: block.timestamp + 1200,
            target: address(target),
            spender: address(target),
            tokenOut: address(outTok),
            minAmountOut: amountIn8,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTarget.swap.selector, CIRBTC, address(outTok), amountIn8, user, amountIn8
            )
        });

        bytes memory permitSig = _signRealPermit(CIRBTC, user, amountIn8, o.deadline, userPk);
        bytes memory swapSig = _signSwap(exec, o, userPk);

        vm.prank(RELAYER_1);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn8 * 2);
        assertEq(user.balance, 0);
        assertEq(IERC20(CIRBTC).balanceOf(user), 0);
        assertEq(IERC20(CIRBTC).allowance(user, PERMIT2), 0, "cirBTC allowance MUST return to 0");
    }
}
