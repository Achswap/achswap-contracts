// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {AchSponsoredExecutorV4} from "../src/v3/AchSponsoredExecutorV4.sol";
import {AchSponsoredExecutorV3} from "../src/AchSponsoredExecutorV3.sol";
import {IPermit2WitnessV3} from "../src/v3/interfaces/IPermit2WitnessV3.sol";
import {MockPermit2Witness} from "../src/mocks/MockPermit2Witness.sol";
import {MockERC20, MockFeeOnTransferERC20} from "../src/mocks/MockERC20.sol";
import {
    MockHonestTarget,
    MockMaliciousTarget,
    MockFailingTarget,
    MockGarbageReturnTarget,
    MockPullHelper,
    MockSeparateSpenderTarget,
    MockReentrantERC20
} from "../src/mocks/MockSponsoredTargets.sol";
import {
    MockRevertBombTarget,
    MockStrayNativeTarget,
    MockReentrantRescueOwner,
    MockReentrantRescueToken
} from "./MocksV3.sol";

contract AchSponsoredExecutorV4Test is Test {
    address internal constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    uint256 internal constant USDC_SCALE = 1e12;

    uint256 internal userPk = 0xA11CE;
    address internal user;
    address internal safe = makeAddr("safe");
    address internal safe2 = makeAddr("safe2");
    address internal operator = makeAddr("operator");
    address internal operator2 = makeAddr("operator2");
    address internal relayer = makeAddr("relayer");
    address internal attacker = makeAddr("attacker");
    address internal recipient = makeAddr("recipient");

    MockPermit2Witness internal permit2;
    AchSponsoredExecutorV4 internal exec;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenIn2;
    MockERC20 internal tokenOut;
    MockERC20 internal tokenOut2;
    MockHonestTarget internal honest;
    MockHonestTarget internal honest2;
    uint256 internal nonceSeq;

    function setUp() public {
        user = vm.addr(userPk);
        permit2 = new MockPermit2Witness();
        exec = new AchSponsoredExecutorV4(address(permit2), safe, operator);

        tokenIn = new MockERC20("Input", "INP", 18);
        tokenIn2 = new MockERC20("Input2", "INP2", 18);
        tokenOut = new MockERC20("Output", "OUT", 18);
        tokenOut2 = new MockERC20("Output2", "OUT2", 18);
        honest = new MockHonestTarget();
        honest2 = new MockHonestTarget();

        tokenOut.mint(address(honest), 1_000_000e18);
        tokenOut2.mint(address(honest), 1_000_000e18);
        tokenOut.mint(address(honest2), 1_000_000e18);
        tokenOut2.mint(address(honest2), 1_000_000e18);

        vm.startPrank(safe);
        exec.addInputToken(address(tokenIn));
        exec.addInputToken(address(tokenIn2));
        exec.addTarget(address(honest));
        exec.addTarget(address(honest2));
        exec.addApprovalTarget(address(honest));
        exec.addApprovalTarget(address(honest2));
        exec.addRelayer(relayer);
        vm.stopPrank();

        tokenIn.mint(user, 100_000e18);
        tokenIn2.mint(user, 100_000e18);
        vm.startPrank(user);
        tokenIn.approve(address(permit2), type(uint256).max);
        tokenIn2.approve(address(permit2), type(uint256).max);
        vm.stopPrank();

        vm.deal(address(permit2), 100 ether);
    }

    function _nextNonce() internal returns (uint256) {
        return ++nonceSeq + (uint256(1) << 64);
    }

    function _baseOrder() internal returns (AchSponsoredExecutorV4.Order memory o) {
        uint256 amountIn = 100e18;
        o = AchSponsoredExecutorV4.Order({
            user: user,
            tokenIn: address(tokenIn),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 3600,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: 1,
            recipient: recipient,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), amountIn, recipient, 1
            )
        });
    }

    function _cloneOrder(AchSponsoredExecutorV4.Order memory o)
        internal
        pure
        returns (AchSponsoredExecutorV4.Order memory c)
    {
        c = AchSponsoredExecutorV4.Order({
            user: o.user,
            tokenIn: o.tokenIn,
            amountIn: o.amountIn,
            nonce: o.nonce,
            deadline: o.deadline,
            target: o.target,
            spender: o.spender,
            tokenOut: o.tokenOut,
            minAmountOut: o.minAmountOut,
            recipient: o.recipient,
            value: o.value,
            callData: o.callData
        });
    }

    function _signOrder(AchSponsoredExecutorV4.Order memory o, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = exec.signingDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signRaw(
        AchSponsoredExecutorV4.Order memory o,
        uint256 pk,
        address permit2Addr,
        address execAddr,
        uint256 chainIdOverride
    ) internal view returns (bytes memory) {
        bytes32 domainSep = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)"),
                keccak256("Permit2"),
                chainIdOverride,
                permit2Addr
            )
        );
        bytes32 tokenPermHash =
            keccak256(abi.encode(keccak256("TokenPermissions(address token,uint256 amount)"), o.tokenIn, o.amountIn));
        bytes32 witnessHash = exec.witnessHash(o);
        bytes32 permitWitnessTypehash = keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
                exec.WITNESS_TYPE_STRING()
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(permitWitnessTypehash, tokenPermHash, execAddr, o.nonce, o.deadline, witnessHash)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSep, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _assertClean() internal view {
        assertEq(tokenIn.balanceOf(address(exec)), 0);
        assertEq(tokenIn2.balanceOf(address(exec)), 0);
        assertEq(tokenOut.balanceOf(address(exec)), 0);
        assertEq(tokenOut2.balanceOf(address(exec)), 0);
        assertEq(tokenIn.allowance(address(exec), address(honest)), 0);
        assertEq(tokenIn.allowance(address(exec), address(honest2)), 0);
        assertEq(address(exec).balance, 0);
    }

    /* ── Governance & Constructor ── */

    function test_OwnershipAndConstructorGuards() public {
        assertEq(exec.owner(), safe);

        vm.expectRevert();
        new AchSponsoredExecutorV4(address(permit2), address(0), operator);

        vm.expectRevert(AchSponsoredExecutorV4.InvalidDependency.selector);
        new AchSponsoredExecutorV4(address(0), safe, operator);

        vm.expectRevert(AchSponsoredExecutorV4.InvalidDependency.selector);
        new AchSponsoredExecutorV4(address(permit2), address(permit2), operator);

        vm.expectRevert(AchSponsoredExecutorV4.InvalidDependency.selector);
        new AchSponsoredExecutorV4(makeAddr("eoa"), safe, operator);

        vm.expectRevert(AchSponsoredExecutorV4.InvalidDependency.selector);
        new AchSponsoredExecutorV4(address(permit2), safe, address(permit2));

        // address(0) initialOperator allowed (Safe-only mode)
        AchSponsoredExecutorV4 safeOnly = new AchSponsoredExecutorV4(address(permit2), safe, address(0));
        assertEq(safeOnly.operator(), address(0));

        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.OwnershipRequired.selector);
        exec.renounceOwnership();

        vm.prank(safe);
        exec.transferOwnership(safe2);
        assertEq(exec.owner(), safe);

        vm.prank(attacker);
        vm.expectRevert();
        exec.acceptOwnership();

        vm.prank(safe2);
        exec.acceptOwnership();
        assertEq(exec.owner(), safe2);
    }

    /* ── Happy Path & EIP-712 Signing Digest ── */

    function test_HappyPathAndDigestParity() public {
        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        bytes memory sig = _signRaw(o, userPk, address(permit2), address(exec), block.chainid);
        assertEq(
            keccak256(sig),
            keccak256(_signOrder(o, userPk)),
            "signingDigest must match raw EIP-712 Permit2 witness calculation"
        );

        uint256 beforeIn = tokenIn.balanceOf(user);
        vm.prank(relayer);
        uint256 netOut = exec.execute(o, sig);

        assertEq(netOut, 200e18);
        assertEq(tokenOut.balanceOf(recipient), 200e18);
        assertEq(beforeIn - tokenIn.balanceOf(user), 100e18);
        _assertClean();
    }

    /* ── Witness Tampering, Signer, Replay, Cancellation, Expiry ── */

    function test_TamperingAnyFieldRejected() public {
        for (uint256 k; k < 11; ++k) {
            AchSponsoredExecutorV4.Order memory o = _baseOrder();
            bytes memory sig = _signOrder(o, userPk);
            AchSponsoredExecutorV4.Order memory bad = _cloneOrder(o);

            if (k == 0) {
                bad.tokenIn = address(tokenIn2);
                bad.callData = abi.encodeWithSelector(
                    MockHonestTarget.swap.selector, address(tokenIn2), address(tokenOut), o.amountIn, recipient, 1
                );
            } else if (k == 1) {
                bad.amountIn += 1;
            } else if (k == 2) {
                bad.nonce += 1;
            } else if (k == 3) {
                bad.deadline += 1;
            } else if (k == 4) {
                bad.target = address(honest2);
            } else if (k == 5) {
                bad.spender = address(honest2);
            } else if (k == 6) {
                bad.tokenOut = address(tokenOut2);
            } else if (k == 7) {
                bad.minAmountOut = 2;
            } else if (k == 8) {
                bad.recipient = attacker;
            } else if (k == 9) {
                bad.callData = abi.encodeWithSelector(
                    MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), o.amountIn, attacker, 1
                );
            } else {
                bad.user = attacker;
            }

            vm.prank(relayer);
            vm.expectRevert();
            exec.execute(bad, sig);

            // Original still works (nonce unconsumed).
            vm.prank(relayer);
            exec.execute(o, sig);
        }
        _assertClean();
    }

    function test_WrongSignerDomainChainExecutorAndReplay() public {
        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        uint256 attackerPk = 0xBAD;

        bytes memory sigWrongSigner = _signOrder(o, attackerPk);
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        exec.execute(o, sigWrongSigner);

        bytes memory sigWrongExec = _signRaw(o, userPk, address(permit2), attacker, block.chainid);
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        exec.execute(o, sigWrongExec);

        bytes memory sigWrongPermit2 = _signRaw(o, userPk, attacker, address(exec), block.chainid);
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        exec.execute(o, sigWrongPermit2);

        bytes memory sigWrongChain = _signRaw(o, userPk, address(permit2), address(exec), 1);
        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidSigner.selector);
        exec.execute(o, sigWrongChain);

        bytes memory sig = _signOrder(o, userPk);
        vm.prank(relayer);
        exec.execute(o, sig);

        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidNonce.selector);
        exec.execute(o, sig);
    }

    function test_NonceInvalidationAndExpiry() public {
        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        bytes memory sig = _signOrder(o, userPk);

        vm.prank(user);
        permit2.invalidateUnorderedNonces(o.nonce >> 8, 1 << (o.nonce & 255));

        vm.prank(relayer);
        vm.expectRevert(MockPermit2Witness.InvalidNonce.selector);
        exec.execute(o, sig);

        AchSponsoredExecutorV4.Order memory expired = _baseOrder();
        expired.deadline = block.timestamp - 1;
        bytes memory expSig = _signOrder(expired, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.DeadlineExpired.selector);
        exec.execute(expired, expSig);
    }

    /* ── Arc USDC_NATIVE (Native-Forward & Allowance Modes) ── */

    function test_UsdcNativeForwardAndAllowanceModes() public {
        vm.prank(safe);
        exec.addInputToken(USDC_NATIVE);

        uint256 amount6 = 5_000_000;
        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        o.tokenIn = USDC_NATIVE;
        o.amountIn = amount6;
        o.spender = address(0);
        o.value = amount6 * USDC_SCALE;
        o.callData = abi.encodeWithSelector(
            MockHonestTarget.swapNative.selector, address(tokenOut), recipient, 1
        );
        bytes memory sig = _signOrder(o, userPk);

        // Tampering value reverts BadValue
        AchSponsoredExecutorV4.Order memory badVal = _cloneOrder(o);
        badVal.value = 1;
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.BadValue.selector);
        exec.execute(badVal, sig);

        vm.prank(relayer);
        exec.execute(o, sig);
        assertEq(tokenOut.balanceOf(recipient), amount6 * USDC_SCALE * 2);
        _assertClean();

        // Allowance mode on USDC_NATIVE (0x3600 etched with ERC20 code, matching Arc unified balance)
        MockERC20 canonImpl = new MockERC20("Canon", "USDC", 6);
        vm.etch(USDC_NATIVE, address(canonImpl).code);
        MockERC20(USDC_NATIVE).mint(address(exec), 2_000_000);

        AchSponsoredExecutorV4.Order memory allowOrder = _baseOrder();
        allowOrder.tokenIn = USDC_NATIVE;
        allowOrder.amountIn = 2_000_000;
        allowOrder.spender = address(honest);
        allowOrder.value = 0;
        allowOrder.callData = abi.encodeWithSelector(
            MockHonestTarget.swap.selector, USDC_NATIVE, address(tokenOut), 2_000_000, recipient, 1
        );

        // Non-zero value in allowance mode reverts BadValue
        AchSponsoredExecutorV4.Order memory badAllow = _cloneOrder(allowOrder);
        badAllow.value = 2_000_000 * USDC_SCALE;
        bytes memory badAllowSig = _signOrder(badAllow, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.BadValue.selector);
        exec.execute(badAllow, badAllowSig);

        uint256 outBefore = tokenOut.balanceOf(recipient);
        bytes memory allowSig = _signOrder(allowOrder, userPk);
        vm.prank(relayer);
        exec.execute(allowOrder, allowSig);
        assertEq(tokenOut.balanceOf(recipient) - outBefore, 4_000_000);
        assertEq(MockERC20(USDC_NATIVE).allowance(address(exec), address(honest)), 0);
        assertEq(address(exec).balance, 0);
    }

    /* ── Allowlists, Validation, Pause & Rescue ── */

    function test_AllowlistsValidationPauseAndRescue() public {
        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        bytes memory sig = _signOrder(o, userPk);

        vm.prank(attacker);
        vm.expectRevert(AchSponsoredExecutorV4.RelayerNotAllowed.selector);
        exec.execute(o, sig);

        vm.prank(safe);
        exec.setRelayerEnforcement(false);
        vm.prank(attacker);
        exec.execute(o, sig);
        assertEq(tokenOut.balanceOf(recipient), 200e18);

        vm.prank(safe);
        exec.pause();
        AchSponsoredExecutorV4.Order memory o2 = _baseOrder();
        bytes memory sig2 = _signOrder(o2, userPk);
        vm.prank(attacker);
        vm.expectRevert();
        exec.execute(o2, sig2);

        vm.prank(safe);
        exec.unpause();
        vm.prank(attacker);
        exec.execute(o2, sig2);

        // Rejects dangerous allowlist entries & EOA targets/spenders
        vm.startPrank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.TokenNotAllowed.selector);
        exec.addInputToken(address(0));
        vm.expectRevert(AchSponsoredExecutorV4.TokenNotAllowed.selector);
        exec.addInputToken(attacker);
        vm.expectRevert(AchSponsoredExecutorV4.TargetNotAllowed.selector);
        exec.addTarget(address(permit2));
        vm.expectRevert(AchSponsoredExecutorV4.TargetNotAllowed.selector);
        exec.addTarget(attacker);
        vm.expectRevert(AchSponsoredExecutorV4.SpenderNotAllowed.selector);
        exec.addApprovalTarget(address(exec));
        vm.expectRevert(AchSponsoredExecutorV4.SpenderNotAllowed.selector);
        exec.addApprovalTarget(attacker);
        vm.stopPrank();

        // Rescue strictly sends to owner() and guards zero inputs
        tokenIn.mint(address(exec), 500);
        vm.deal(address(exec), 1 ether);
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.ZeroAddress.selector);
        exec.rescueTokens(address(0), 100);
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.ZeroAmount.selector);
        exec.rescueTokens(address(tokenIn), 0);

        vm.prank(safe);
        exec.rescueTokens(address(tokenIn), 500);
        assertEq(tokenIn.balanceOf(safe), 500);

        vm.prank(safe);
        exec.rescueETH();
        assertEq(safe.balance, 1 ether);
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.ZeroAmount.selector);
        exec.rescueETH();
    }

    function test_SameTokenAndInvalidOutputAndRecipientGuards() public {
        vm.prank(safe);
        exec.addInputToken(USDC_NATIVE);

        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        o.tokenOut = USDC_NATIVE;
        bytes memory sig = _signOrder(o, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.InvalidOutputToken.selector);
        exec.execute(o, sig);

        o = _baseOrder();
        o.tokenIn = USDC_NATIVE;
        o.tokenOut = address(0);
        o.spender = address(0);
        o.value = o.amountIn * USDC_SCALE;
        sig = _signOrder(o, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.SameToken.selector);
        exec.execute(o, sig);

        o = _baseOrder();
        o.recipient = address(permit2);
        sig = _signOrder(o, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.InvalidRecipient.selector);
        exec.execute(o, sig);
    }

    /* ── Hostile Targets, Reentrancy, Taxed Input, Refunds ── */

    function test_HostileTargetsAndReentrancy() public {
        MockMaliciousTarget mal = new MockMaliciousTarget(attacker);
        mal.setExecutor(address(exec));
        tokenOut.mint(address(mal), 1_000e18);

        MockReentrantERC20 evil = new MockReentrantERC20();
        evil.mint(user, 1_000e18);
        vm.prank(user);
        evil.approve(address(permit2), type(uint256).max);

        MockFeeOnTransferERC20 taxed = new MockFeeOnTransferERC20("Taxed", "TAX", 18, 100);
        taxed.mint(user, 1_000e18);
        vm.prank(user);
        taxed.approve(address(permit2), type(uint256).max);

        vm.startPrank(safe);
        exec.addTarget(address(mal));
        exec.addApprovalTarget(address(mal));
        exec.addInputToken(address(evil));
        exec.addInputToken(address(taxed));
        vm.stopPrank();

        // Drain extra blocked by exact approval
        mal.setMode(1);
        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        o.target = address(mal);
        o.spender = address(mal);
        o.callData = abi.encodeWithSelector(
            MockMaliciousTarget.swap.selector, address(tokenIn), address(tokenOut), o.amountIn, recipient, 1
        );
        bytes memory sig = _signOrder(o, userPk);
        vm.prank(relayer);
        vm.expectRevert();
        exec.execute(o, sig);

        // Redirect output to attacker blocked by recipient balance check
        mal.setMode(4);
        o.minAmountOut = o.amountIn;
        sig = _signOrder(o, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.MinimumOutputNotMet.selector);
        exec.execute(o, sig);

        // Reentrancy via hostile ERC20 blocked by ReentrancyGuardTransient
        AchSponsoredExecutorV4.Order memory inner = _baseOrder();
        inner.tokenIn = address(evil);
        inner.amountIn = 10e18;
        inner.callData = abi.encodeWithSelector(
            MockHonestTarget.swap.selector, address(evil), address(tokenOut), 10e18, recipient, 1
        );
        bytes memory reenter = abi.encodeWithSelector(exec.execute.selector, inner, _signOrder(inner, userPk));
        evil.arm(address(exec), reenter);

        AchSponsoredExecutorV4.Order memory outer = _baseOrder();
        outer.tokenIn = address(evil);
        outer.amountIn = 10e18;
        outer.callData = abi.encodeWithSelector(
            MockHonestTarget.swap.selector, address(evil), address(tokenOut), 10e18, recipient, 1
        );
        bytes memory outerSig = _signOrder(outer, userPk);
        vm.prank(relayer);
        exec.execute(outer, outerSig);
        evil.disarm();

        // Taxed input rejected
        AchSponsoredExecutorV4.Order memory taxOrder = _baseOrder();
        taxOrder.tokenIn = address(taxed);
        taxOrder.amountIn = 10e18;
        taxOrder.callData = abi.encodeWithSelector(
            MockHonestTarget.swap.selector, address(taxed), address(tokenOut), 10e18, recipient, 1
        );
        bytes memory taxSig = _signOrder(taxOrder, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.TaxedInputUnsupported.selector);
        exec.execute(taxOrder, taxSig);

        // Unused input refunded to user, not recipient
        uint256 userBefore = tokenIn.balanceOf(user);
        AchSponsoredExecutorV4.Order memory partialOrder = _baseOrder();
        partialOrder.amountIn = 100e18;
        partialOrder.callData = abi.encodeWithSelector(
            MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), 60e18, recipient, 1
        );
        bytes memory partialSig = _signOrder(partialOrder, userPk);
        vm.prank(relayer);
        exec.execute(partialOrder, partialSig);
        assertEq(userBefore - tokenIn.balanceOf(user), 60e18);
        assertEq(tokenIn.balanceOf(recipient), 0);

        // Separate spender + native output + failing/garbage target checks
        MockPullHelper helper = new MockPullHelper();
        MockSeparateSpenderTarget sep = new MockSeparateSpenderTarget(address(helper));
        tokenOut.mint(address(sep), 1_000e18);
        MockFailingTarget failing = new MockFailingTarget();
        MockGarbageReturnTarget garbage = new MockGarbageReturnTarget();
        vm.startPrank(safe);
        exec.addTarget(address(sep));
        exec.addApprovalTarget(address(helper));
        exec.addTarget(address(failing));
        exec.addTarget(address(garbage));
        exec.addApprovalTarget(address(garbage));
        vm.stopPrank();

        AchSponsoredExecutorV4.Order memory sepOrder = _baseOrder();
        sepOrder.amountIn = 25e18;
        sepOrder.target = address(sep);
        sepOrder.spender = address(helper);
        sepOrder.callData = abi.encodeWithSelector(
            MockSeparateSpenderTarget.swap.selector, address(tokenIn), address(tokenOut), 25e18, recipient, 1
        );
        bytes memory sepSig = _signOrder(sepOrder, userPk);
        vm.prank(relayer);
        exec.execute(sepOrder, sepSig);
        assertEq(tokenIn.allowance(address(exec), address(helper)), 0);

        vm.deal(address(honest), 100 ether);
        AchSponsoredExecutorV4.Order memory natOutOrder = _baseOrder();
        natOutOrder.amountIn = 3e18;
        natOutOrder.tokenOut = address(0);
        natOutOrder.minAmountOut = 6e18;
        natOutOrder.callData = abi.encodeWithSelector(
            MockHonestTarget.swapToNative.selector, address(tokenIn), 3e18, recipient, 1
        );
        uint256 recBalBefore = recipient.balance;
        bytes memory natSig = _signOrder(natOutOrder, userPk);
        vm.prank(relayer);
        exec.execute(natOutOrder, natSig);
        assertEq(recipient.balance - recBalBefore, 6e18);

        AchSponsoredExecutorV4.Order memory failOrder = _baseOrder();
        failOrder.target = address(failing);
        failOrder.spender = address(0);
        failOrder.callData = abi.encodeWithSelector(MockFailingTarget.swap.selector);
        bytes memory failSig = _signOrder(failOrder, userPk);
        vm.prank(relayer);
        vm.expectRevert();
        exec.execute(failOrder, failSig);

        AchSponsoredExecutorV4.Order memory garbOrder = _baseOrder();
        garbOrder.target = address(garbage);
        garbOrder.spender = address(garbage);
        garbOrder.callData = abi.encodeWithSelector(MockGarbageReturnTarget.swap.selector, address(tokenIn), 100e18);
        bytes memory garbSig = _signOrder(garbOrder, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV4.MinimumOutputNotMet.selector);
        exec.execute(garbOrder, garbSig);

        _assertClean();
    }

    /* ── Fuzz ── */

    function testFuzz_WitnessBindingAndSettlement(uint96 rawAmount, uint8 fieldIdx) public {
        uint256 amountIn = bound(uint256(rawAmount), 1, 1_000e18);
        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        o.amountIn = amountIn;
        o.minAmountOut = amountIn;
        o.callData = abi.encodeWithSelector(
            MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), amountIn, recipient, 1
        );
        bytes memory sig = _signOrder(o, userPk);

        AchSponsoredExecutorV4.Order memory bad = _cloneOrder(o);
        uint256 idx = fieldIdx % 6;
        if (idx == 0) bad.amountIn = amountIn + 1;
        else if (idx == 1) bad.minAmountOut = amountIn + 1;
        else if (idx == 2) bad.recipient = attacker;
        else if (idx == 3) bad.tokenOut = address(tokenOut2);
        else if (idx == 4) bad.target = address(honest2);
        else bad.nonce += 1;

        vm.prank(relayer);
        vm.expectRevert();
        exec.execute(bad, sig);

        vm.prank(relayer);
        uint256 netOut = exec.execute(o, sig);
        assertEq(netOut, amountIn * 2);
        _assertClean();
    }

    /* ── Gas Benchmark: AchSponsoredExecutorV4 vs AchSponsoredExecutorV3 ── */

    function test_GasBenchmark_V4vsV3() public {
        AchSponsoredExecutorV3 v3 = new AchSponsoredExecutorV3(address(permit2));
        v3.addInputToken(address(tokenIn));
        v3.addTarget(address(honest));
        v3.addApprovalTarget(address(honest));
        v3.addRelayer(relayer);

        AchSponsoredExecutorV3.Order memory o3 = AchSponsoredExecutorV3.Order({
            user: user,
            tokenIn: address(tokenIn),
            amountIn: 100e18,
            nonce: _nextNonce(),
            deadline: block.timestamp + 3600,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: 1,
            recipient: recipient,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), 100e18, recipient, 1
            )
        });
        bytes32 d3 = v3.signingDigest(o3);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userPk, d3);
        bytes memory sig3 = abi.encodePacked(r, s, v);

        AchSponsoredExecutorV4.Order memory o4 = _baseOrder();
        bytes memory sig4 = _signOrder(o4, userPk);

        // Warm recipient/user token slots by running once? Or compare cold->warm equally! Both start from fresh exec contracts with warm tokenIn/tokenOut/user/recipient.
        vm.prank(relayer);
        uint256 g0 = gasleft();
        v3.execute(o3, sig3);
        uint256 gasV3 = g0 - gasleft();

        vm.prank(relayer);
        uint256 g1 = gasleft();
        exec.execute(o4, sig4);
        uint256 gasV4 = g1 - gasleft();

        emit log_named_uint("Gas AchSponsoredExecutorV3.execute", gasV3);
        emit log_named_uint("Gas AchSponsoredExecutorV4.execute", gasV4);
        assertLt(gasV4, gasV3, "V4 transient guard should beat V3 SSTORE guard");
    }

    /* ── Audit Remediation Regression Tests (ARC-05, ARC-06, ARC-10, CROSS-03/BASE-04) ── */

    function test_ARC10_Slot1PackingPausedAndRelayerEnforcement() public {
        vm.prank(safe);
        exec.transferOwnership(safe2);
        vm.prank(safe);
        vm.expectEmit(false, false, false, true, address(exec));
        emit AchSponsoredExecutorV4.Paused(safe);
        exec.pause();
        vm.prank(safe);
        exec.setRelayerEnforcement(false);

        // Slot 0 = _owner; Slot 1 = _pendingOwner[20B] | paused[1B] | relayerEnforcement[1B] | initialized[1B]
        bytes32 slot1 = vm.load(address(exec), bytes32(uint256(1)));
        assertEq(address(uint160(uint256(slot1))), safe2);
        assertEq((uint256(slot1) >> 160) & 1, 1);
        assertEq((uint256(slot1) >> 168) & 1, 0);
        assertEq((uint256(slot1) >> 176) & 1, 0);

        // Pausing again reverts EnforcedPause
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.EnforcedPause.selector);
        exec.pause();

        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        bytes memory sig = _signOrder(o, userPk);
        vm.prank(attacker);
        vm.expectRevert(AchSponsoredExecutorV4.EnforcedPause.selector);
        exec.execute(o, sig);

        vm.prank(safe);
        vm.expectEmit(false, false, false, true, address(exec));
        emit AchSponsoredExecutorV4.Unpaused(safe);
        exec.unpause();

        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.ExpectedPause.selector);
        exec.unpause();

        vm.prank(safe);
        exec.setRelayerEnforcement(true);

        slot1 = vm.load(address(exec), bytes32(uint256(1)));
        assertEq((uint256(slot1) >> 160) & 1, 0);
        assertEq((uint256(slot1) >> 168) & 1, 1);
        assertEq((uint256(slot1) >> 176) & 1, 0);

        vm.prank(operator);
        exec.finalizeBootstrap();
        slot1 = vm.load(address(exec), bytes32(uint256(1)));
        assertEq(address(uint160(uint256(slot1))), safe2);
        assertEq((uint256(slot1) >> 160) & 1, 0);
        assertEq((uint256(slot1) >> 168) & 1, 1);
        assertEq((uint256(slot1) >> 176) & 1, 1);
    }

    function test_ARC05_RevertBombTruncatedTo512BytesAndBoundedGas() public {
        MockRevertBombTarget bomb = new MockRevertBombTarget();
        vm.prank(safe);
        exec.addTarget(address(bomb));

        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        o.target = address(bomb);
        o.spender = address(0);
        o.callData = hex"12345678";
        bytes memory sig = _signOrder(o, userPk);

        vm.prank(relayer);
        uint256 g0 = gasleft();
        (bool ok, bytes memory rawRevert) =
            address(exec).call(abi.encodeWithSelector(exec.execute.selector, o, sig));
        uint256 gasUsed = g0 - gasleft();
        assertFalse(ok);
        assertEq(bytes4(rawRevert), AchSponsoredExecutorV4.ExternalCallFailed.selector);
        // Target itself spends ~524k expanding 500 KB before revert; executor overhead stays ~130k (<750k total vs >1.17M uncapped)
        emit log_named_uint("Gas execute with 500KB revert bomb (capped at 512B)", gasUsed);
        assertLt(gasUsed, 750_000);

        bytes memory stripped = new bytes(rawRevert.length - 4);
        for (uint256 i; i < stripped.length; ++i) {
            stripped[i] = rawRevert[i + 4];
        }
        bytes memory bounded = abi.decode(stripped, (bytes));
        assertEq(bounded.length, exec.MAX_REVERT_BYTES());
        assertEq(bounded.length, 512);
    }

    function test_ARC06_BASE04_StrayNativeRefundedToUserAndRescueNonReentrant() public {
        // 1. Stray native returned during ERC20 -> ERC20 (!usdcInput && !nativeOutput) refunded to order.user
        MockStrayNativeTarget strayTarget = new MockStrayNativeTarget();
        vm.deal(address(strayTarget), 2 ether);
        vm.startPrank(safe);
        exec.addTarget(address(strayTarget));
        exec.addApprovalTarget(address(strayTarget));
        vm.stopPrank();

        AchSponsoredExecutorV4.Order memory o = _baseOrder();
        o.target = address(strayTarget);
        o.spender = address(strayTarget);
        o.minAmountOut = 200e18;
        o.callData = abi.encodeWithSelector(
            strayTarget.deliverWithStrayNative.selector,
            address(tokenIn),
            address(tokenOut),
            recipient,
            100e18,
            200e18,
            0.35 ether
        );
        bytes memory sig = _signOrder(o, userPk);

        uint256 userEthBefore = user.balance;
        uint256 recOutBefore = tokenOut.balanceOf(recipient);
        vm.prank(relayer);
        uint256 netOut = exec.execute(o, sig);
        assertEq(netOut, 200e18);
        assertEq(tokenOut.balanceOf(recipient) - recOutBefore, 200e18);
        assertEq(user.balance - userEthBefore, 0.35 ether);
        assertEq(address(exec).balance, 0);

        // 2. EOA approval target rejected
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.SpenderNotAllowed.selector);
        exec.addApprovalTarget(makeAddr("eoaSpender"));

        // 3. rescueETH & rescueTokens nonReentrant blocks reentrancy
        MockReentrantRescueOwner reOwner = new MockReentrantRescueOwner();
        AchSponsoredExecutorV4 guarded = new AchSponsoredExecutorV4(address(permit2), address(reOwner), operator);
        reOwner.setSponsored(address(guarded));
        vm.deal(address(guarded), 1 ether);
        reOwner.callRescueETH();
        assertTrue(reOwner.reentryAttempted());
        assertFalse(reOwner.reentrySucceeded());

        MockReentrantRescueToken reTok = new MockReentrantRescueToken();
        reTok.mint(address(guarded), 10e18);
        reTok.setTarget(address(guarded));
        reOwner.callRescueTokens(address(reTok), 5e18);
        assertTrue(reTok.reentryAttempted());
        assertFalse(reTok.reentrySucceeded());
    }

    /* ── Owner (Safe) + Operator (Defensive EOA) Role Split ── */

    function test_OperatorDefensivePermissionsAndSafeExclusivity() public {
        assertEq(exec.operator(), operator);
        assertFalse(exec.initialized());

        // 1. Fresh instance: Operator CAN complete initial bootstrap with zero Safe tx, then finalizeBootstrap()
        AchSponsoredExecutorV4 bootExec = new AchSponsoredExecutorV4(address(permit2), safe, operator);
        vm.startPrank(operator);
        bootExec.addInputToken(address(tokenIn));
        bootExec.addTarget(address(honest));
        bootExec.addApprovalTarget(address(honest));
        bootExec.addRelayer(relayer);
        vm.expectEmit(false, false, false, false, address(bootExec));
        emit AchSponsoredExecutorV4.BootstrapFinalized();
        bootExec.finalizeBootstrap();
        assertTrue(bootExec.initialized());
        // Repeat finalizeBootstrap reverts AlreadyInitialized
        vm.expectRevert(AchSponsoredExecutorV4.AlreadyInitialized.selector);
        bootExec.finalizeBootstrap();
        vm.stopPrank();

        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.AlreadyInitialized.selector);
        bootExec.finalizeBootstrap();

        // Attacker CANNOT call bootstrap add* or finalizeBootstrap before or after initialization
        AchSponsoredExecutorV4 uninitExec = new AchSponsoredExecutorV4(address(permit2), safe, operator);
        vm.startPrank(attacker);
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        uninitExec.addInputToken(address(tokenIn));
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        uninitExec.finalizeBootstrap();
        vm.stopPrank();

        // Seal `exec` as well so we test post-bootstrap Operator restrictions on `exec`
        vm.prank(operator);
        exec.finalizeBootstrap();
        assertTrue(exec.initialized());

        // Operator CAN pause and remove allowlist entries after bootstrap is sealed
        vm.prank(operator);
        exec.pause();
        assertTrue(exec.paused());

        // Operator CANNOT unpause (Safe ONLY)
        vm.prank(operator);
        vm.expectRevert();
        exec.unpause();

        vm.prank(safe);
        exec.unpause();
        assertFalse(exec.paused());

        // Operator CAN remove input, target, approvalTarget, relayer
        vm.startPrank(operator);
        exec.removeInputToken(address(tokenIn2));
        exec.removeTarget(address(honest2));
        exec.removeApprovalTarget(address(honest2));
        exec.removeRelayer(relayer);
        vm.stopPrank();
        assertFalse(exec.isInputToken(address(tokenIn2)));
        assertFalse(exec.isExecutionTarget(address(honest2)));
        assertFalse(exec.isApprovalTarget(address(honest2)));
        assertFalse(exec.isRelayer(relayer));

        // Once initialized, Operator CANNOT add back (Unauthorized), toggle relayerEnforcement, rescue, setOperator, or transferOwnership
        vm.startPrank(operator);
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.addInputToken(address(tokenIn2));
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.addTarget(address(honest2));
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.addApprovalTarget(address(honest2));
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.addRelayer(relayer);
        vm.expectRevert();
        exec.setRelayerEnforcement(false);
        vm.expectRevert();
        exec.rescueTokens(address(tokenIn), 1);
        vm.expectRevert();
        exec.rescueETH();
        vm.expectRevert();
        exec.setOperator(attacker);
        vm.expectRevert();
        exec.transferOwnership(attacker);
        vm.stopPrank();

        // Safe CAN still add back after finalizeBootstrap()
        vm.startPrank(safe);
        exec.addInputToken(address(tokenIn2));
        exec.addTarget(address(honest2));
        exec.addApprovalTarget(address(honest2));
        exec.addRelayer(relayer);
        vm.stopPrank();
        assertTrue(exec.isInputToken(address(tokenIn2)));
        assertTrue(exec.isExecutionTarget(address(honest2)));
        assertTrue(exec.isApprovalTarget(address(honest2)));
        assertTrue(exec.isRelayer(relayer));

        // Attacker cannot call operator defensive methods
        vm.startPrank(attacker);
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.pause();
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.removeInputToken(address(tokenIn));
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.removeTarget(address(honest));
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.removeApprovalTarget(address(honest));
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.removeRelayer(relayer);
        vm.stopPrank();

        // Safe can rotate and revoke operator + guard checks
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.InvalidDependency.selector);
        exec.setOperator(address(exec));
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorV4.InvalidDependency.selector);
        exec.setOperator(address(permit2));

        vm.prank(safe);
        vm.expectEmit(true, true, false, false, address(exec));
        emit AchSponsoredExecutorV4.OperatorUpdated(operator, operator2);
        exec.setOperator(operator2);
        assertEq(exec.operator(), operator2);

        vm.prank(operator);
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.pause();

        vm.prank(safe);
        exec.setOperator(address(0));
        assertEq(exec.operator(), address(0));

        vm.prank(operator2);
        vm.expectRevert(AchSponsoredExecutorV4.Unauthorized.selector);
        exec.pause();
    }
}
