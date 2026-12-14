// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchSponsoredExecutorV5} from "../src/v3/AchSponsoredExecutorV5.sol";
import {MockPermit2Witness} from "../src/mocks/MockPermit2Witness.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockHonestTarget} from "../src/mocks/MockSponsoredTargets.sol";

/// @notice ERC20 supporting BOTH EIP-2612 (v,r,s) AND FiatTokenV2.2 `permit(..., bytes signature)` (EIP-1271).
contract MockFiatTokenV2 is ERC20Permit {
    bytes32 private constant _PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    uint8 private immutable _dec;

    constructor(string memory name_, string memory symbol_, uint8 dec_) ERC20(name_, symbol_) ERC20Permit(name_) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, bytes calldata signature)
        external
    {
        require(block.timestamp <= deadline, "FiatTokenV2: permit is expired");
        bytes32 structHash = keccak256(abi.encode(_PERMIT_TYPEHASH, owner, spender, value, _useNonce(owner), deadline));
        bytes32 digest = _hashTypedDataV4(structHash);
        if (owner.code.length > 0) {
            (bool ok, bytes memory ret) =
                owner.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", digest, signature));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == bytes4(0x1626ba7e), "Invalid 1271 sig");
        } else {
            require(signature.length == 65, "bad len");
            bytes32 r;
            bytes32 s;
            uint8 v;
            assembly {
                r := calldataload(signature.offset)
                s := calldataload(add(signature.offset, 0x20))
                v := byte(0, calldataload(add(signature.offset, 0x40)))
            }
            address recovered = ecrecover(digest, v, r, s);
            require(recovered != address(0) && recovered == owner, "Invalid EOA sig");
        }
        _approve(owner, spender, value);
    }
}

/// @notice Malicious ERC20 whose `permit()` tries to reenter `executeWithPermit` / `execute`.
contract MockReentrantPermitToken is MockFiatTokenV2 {
    AchSponsoredExecutorV5 public targetExec;
    bool public attackArmed;

    constructor() MockFiatTokenV2("Reenter", "REENT", 18) {}

    function arm(AchSponsoredExecutorV5 exec_) external {
        targetExec = exec_;
        attackArmed = true;
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        public
        override
    {
        if (attackArmed) {
            attackArmed = false;
            AchSponsoredExecutorV5.Order memory emptyOrder;
            targetExec.execute(emptyOrder, "");
        }
        super.permit(owner, spender, value, deadline, v, r, s);
    }
}

/// @notice Target that consumes only HALF of `amountIn` and leaves the other half on the executor (tests LOW-01).
contract MockPartialFillTarget {
    function partialSwap(address tokenIn, address tokenOut, uint256 spendAmount, address recipient, uint256 outAmount)
        external
    {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), spendAmount);
        IERC20(tokenOut).transfer(recipient, outAmount);
    }
}

/// @notice Rejecting EIP-1271 wallet mock (verifies non-canonical 65-byte contract sig reverts `PermitFailed()`).
contract MockRejecting1271Wallet {
    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        return bytes4(0xffffffff);
    }
}

contract AchSponsoredExecutorV5Test is Test {
    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    uint256 internal constant SECP256K1_HALF_N =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    uint256 internal userPk = 0xA11CE;
    uint256 internal attackerPk = 0xBAD01;
    address internal user;
    address internal safe = makeAddr("safe");
    address internal operator = makeAddr("operator");
    address internal relayer = makeAddr("relayer");
    address internal attacker;

    MockPermit2Witness internal permit2;
    AchSponsoredExecutorV5 internal exec;
    MockFiatTokenV2 internal tokenIn;
    MockFiatTokenV2 internal tokenIn2;
    MockERC20 internal tokenOut;
    MockHonestTarget internal honest;
    MockPartialFillTarget internal partialTarget;
    uint256 internal nonceSeq;

    event SponsoredExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 netOut,
        address recipient,
        address target,
        uint256 nonce
    );

    function setUp() public {
        user = vm.addr(userPk);
        attacker = vm.addr(attackerPk);
        permit2 = new MockPermit2Witness();
        tokenIn = new MockFiatTokenV2("USDC", "USDC", 6);
        tokenIn2 = new MockFiatTokenV2("EURC", "EURC", 6);
        tokenOut = new MockERC20("Output", "OUT", 18);
        honest = new MockHonestTarget();
        partialTarget = new MockPartialFillTarget();
        tokenOut.mint(address(honest), 10_000_000e18);
        tokenOut.mint(address(partialTarget), 10_000_000e18);

        address[] memory inputs = new address[](2);
        inputs[0] = address(tokenIn);
        inputs[1] = address(tokenIn2);
        address[] memory targets = new address[](2);
        targets[0] = address(honest);
        targets[1] = address(partialTarget);
        address[] memory spenders = new address[](2);
        spenders[0] = address(honest);
        spenders[1] = address(partialTarget);
        address[] memory relayers = new address[](1);
        relayers[0] = relayer;

        // Atomic 1-tx constructor deployment — zero bootstrap window!
        exec = new AchSponsoredExecutorV5(address(permit2), safe, operator, inputs, targets, spenders, relayers);

        // Brand-new user wallet: ZERO ETH for gas, ZERO Permit2 approval!
        tokenIn.mint(user, 1_000_000e6);
        tokenIn2.mint(user, 1_000_000e6);
        assertEq(user.balance, 0);
        assertEq(tokenIn.allowance(user, address(permit2)), 0);
    }

    function _nextNonce() internal returns (uint256) {
        return ++nonceSeq + (uint256(1) << 64);
    }

    function _makeOrder(uint256 amountIn) internal returns (AchSponsoredExecutorV5.Order memory o) {
        o = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: address(tokenIn),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: amountIn,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), amountIn, user, amountIn
            )
        });
    }

    function _signSwap(AchSponsoredExecutorV5.Order memory o, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = exec.signingDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signPermit(
        MockFiatTokenV2 tok,
        address owner_,
        address spender_,
        uint256 value_,
        uint256 nonce_,
        uint256 deadline_,
        uint256 pk
    ) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner_, spender_, value_, nonce_, deadline_));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", tok.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _assertClean() internal view {
        assertEq(tokenIn.balanceOf(address(exec)), 0);
        assertEq(tokenOut.balanceOf(address(exec)), 0);
        assertEq(tokenIn.allowance(address(exec), address(honest)), 0);
        assertEq(tokenIn.allowance(address(exec), address(partialTarget)), 0);
        assertEq(address(exec).balance, 0);
    }

    /* ── 1. Atomic Constructor Guards ── */

    function test_ConstructorRejectsEmptyRelayersOrInputsOrTargets() public {
        address[] memory empty = new address[](0);
        address[] memory oneTok = new address[](1);
        oneTok[0] = address(tokenIn);
        address[] memory oneTgt = new address[](1);
        oneTgt[0] = address(honest);
        address[] memory oneRel = new address[](1);
        oneRel[0] = relayer;

        vm.expectRevert(AchSponsoredExecutorV5.InvalidDependency.selector);
        new AchSponsoredExecutorV5(address(permit2), safe, operator, oneTok, oneTgt, oneTgt, empty);

        vm.expectRevert(AchSponsoredExecutorV5.InvalidDependency.selector);
        new AchSponsoredExecutorV5(address(permit2), safe, operator, empty, oneTgt, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorV5.InvalidDependency.selector);
        new AchSponsoredExecutorV5(address(permit2), safe, operator, oneTok, empty, oneTgt, oneRel);
    }

    /* ── 2. Zero-Approval Truly Gasless Happy Path ── */

    function test_ExecuteWithPermit_ZeroGas_ZeroStandingAllowance() public {
        uint256 amountIn = 500e6;
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);

        assertEq(tokenIn.allowance(user, address(permit2)), 0, "must start with 0 allowance");

        uint256 userInBefore = tokenIn.balanceOf(user);
        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);

        assertEq(netOut, amountIn * 2);
        assertEq(tokenOut.balanceOf(user), amountIn * 2);
        assertEq(userInBefore - tokenIn.balanceOf(user), amountIn);
        assertEq(tokenIn.allowance(user, address(permit2)), 0, "allowance MUST return to 0 after swap");
        assertEq(tokenIn.nonces(user), 1, "ERC-20 permit nonce consumed");
        assertEq(user.balance, 0, "user spent 0 gas");
        _assertClean();
    }

    /* ── 3. Mempool Permit Front-Running DoS Immunity ── */

    function test_ExecuteWithPermit_FrontRunPermitStillSucceeds() public {
        uint256 amountIn = 250e6;
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);

        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(permitSig, 32))
            s := mload(add(permitSig, 64))
            v := byte(0, mload(add(permitSig, 96)))
        }
        vm.prank(attacker);
        tokenIn.permit(user, address(permit2), o.amountIn, o.deadline, v, r, s);
        assertEq(tokenIn.allowance(user, address(permit2)), amountIn);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn * 2);
        assertEq(tokenIn.allowance(user, address(permit2)), 0, "allowance back to 0 after front-run recovery");
        _assertClean();
    }

    /* ── 4. MaxUint256 Permit Rejected (Exact-Amount Invariant) ── */

    function test_ExecuteWithPermit_RejectsUnlimitedPermitSignature() public {
        uint256 amountIn = 100e6;
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory maxPermitSig =
            _signPermit(tokenIn, user, address(permit2), type(uint256).max, tokenIn.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, maxPermitSig);
        assertEq(tokenIn.allowance(user, address(permit2)), 0);
    }

    /* ── 5. Permit Bound to Canonical PERMIT2, Order Deadline, Signer, Nonce ── */

    function test_ExecuteWithPermit_RejectsWrongSpenderOrDeadlineOrSignerOrNonce() public {
        uint256 amountIn = 100e6;
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);

        bytes memory badSpender =
            _signPermit(tokenIn, user, address(exec), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badSpender);

        bytes memory badDeadline =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline + 1, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badDeadline);

        bytes memory badSigner =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, attackerPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badSigner);

        bytes memory badNonce =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user) + 1, o.deadline, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badNonce);

        assertEq(tokenIn.allowance(user, address(permit2)), 0);
    }

    /* ── 6. Signature Malleability & Malformed Permit Signatures Rejected ── */

    function test_ExecuteWithPermit_RejectsHighSMalleableAndMalformedSignatures() public {
        uint256 amountIn = 100e6;
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory goodSig =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, "");

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, new bytes(64));

        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(goodSig, 32))
            s := mload(add(goodSig, 64))
            v := byte(0, mload(add(goodSig, 96)))
        }
        bytes32 highS = bytes32(SECP256K1_N - uint256(s));
        assertGt(uint256(highS), SECP256K1_HALF_N);
        bytes memory malleable = abi.encodePacked(r, highS, uint8(v == 27 ? 28 : 27));
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, malleable);

        bytes memory badV = abi.encodePacked(r, s, uint8(v - 27));
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, badV);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, abi.encodePacked(bytes32(0), s, v));
    }

    /* ── 7. MEDIUM-02: Non-Canonical 65-Byte Contract Sig Reverts PermitFailed (Not InvalidPermitSignature) ── */

    function test_ContractWallet_NonCanonical65ByteSigRevertsPermitFailed() public {
        MockRejecting1271Wallet scw = new MockRejecting1271Wallet();
        tokenIn.mint(address(scw), 100e6);
        AchSponsoredExecutorV5.Order memory o = _makeOrder(100e6);
        o.user = address(scw);
        o.recipient = address(scw);
        bytes memory safeLikeSig = abi.encodePacked(bytes32(uint256(1)), bytes32(uint256(2)), uint8(1)); // v=1 (Safe pre-validated)

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(o, new bytes(65), safeLikeSig);
    }

    /* ── 8. LOW-01: Partial Fill Emits Exact spentIn (Not Unreduced order.amountIn) ── */

    function test_PartialFill_EmitsActualSpentInAndRefundsLeftover() public {
        uint256 amountIn = 200e6;
        uint256 actualSpend = 80e6;
        uint256 outAmt = 150e6;

        AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: address(tokenIn),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(partialTarget),
            spender: address(partialTarget),
            tokenOut: address(tokenOut),
            minAmountOut: outAmt,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockPartialFillTarget.partialSwap.selector, address(tokenIn), address(tokenOut), actualSpend, user, outAmt
            )
        });
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);

        uint256 balBefore = tokenIn.balanceOf(user);

        vm.expectEmit(true, true, true, true, address(exec));
        emit SponsoredExecuted(user, address(tokenIn), address(tokenOut), actualSpend, outAmt, user, address(partialTarget), o.nonce);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, outAmt);
        assertEq(balBefore - tokenIn.balanceOf(user), actualSpend, "unspent 120e6 must be refunded to user");
        assertEq(tokenIn.allowance(user, address(permit2)), 0);
        _assertClean();
    }

    /* ── 9. Replay & Atomic Revert Safety ── */

    function test_ExecuteWithPermit_ReplayBlockedAndAtomicRevert() public {
        uint256 amountIn = 100e6;
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        exec.executeWithPermit(o, swapSig, permitSig);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, permitSig);

        AchSponsoredExecutorV5.Order memory o2 = _makeOrder(amountIn);
        o2.minAmountOut = amountIn * 99;
        bytes memory swapSig2 = _signSwap(o2, userPk);
        uint256 nonceBefore = tokenIn.nonces(user);
        bytes memory permitSig2 =
            _signPermit(tokenIn, user, address(permit2), o2.amountIn, nonceBefore, o2.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.MinimumOutputNotMet.selector);
        exec.executeWithPermit(o2, swapSig2, permitSig2);

        assertEq(tokenIn.nonces(user), nonceBefore, "permit nonce must roll back on swap revert");
        assertEq(tokenIn.allowance(user, address(permit2)), 0, "allowance must roll back on swap revert");
    }

    /* ── 10. Governance Hardening (Block-0 Safe-Only Additions & Unpause) ── */

    function test_GovernanceHardening_Block0SafeOnlyAdditionsAndUnpause() public {
        // From block 0 (zero bootstrap window!), operator CANNOT add any relayer/target/token/spender!
        vm.startPrank(operator);
        vm.expectRevert();
        exec.addRelayer(attacker);
        vm.expectRevert();
        exec.addTarget(address(tokenOut));
        vm.expectRevert();
        exec.addInputToken(address(tokenOut));
        vm.expectRevert();
        exec.addApprovalTarget(address(tokenOut));

        // Operator CAN emergency pause...
        exec.pause();
        assertTrue(exec.paused());

        // ...but ONLY Safe owner can unpause!
        vm.expectRevert();
        exec.unpause();
        vm.stopPrank();

        AchSponsoredExecutorV5.Order memory o = _makeOrder(100e6);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.EnforcedPause.selector);
        exec.executeWithPermit(o, swapSig, permitSig);

        vm.prank(safe);
        exec.unpause();
        assertFalse(exec.paused());

        vm.prank(attacker);
        vm.expectRevert(AchSponsoredExecutorV5.RelayerNotAllowed.selector);
        exec.executeWithPermit(o, swapSig, permitSig);
    }

    function test_InvalidUserAndReentrantPermitBlocked() public {
        AchSponsoredExecutorV5.Order memory o = _makeOrder(100e6);
        o.user = address(exec);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.InvalidUser.selector);
        exec.executeWithPermit(o, new bytes(65), new bytes(65));

        o.user = address(permit2);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.InvalidUser.selector);
        exec.executeWithPermit(o, new bytes(65), new bytes(65));

        MockReentrantPermitToken reent = new MockReentrantPermitToken();
        reent.mint(user, 1000e18);
        vm.prank(safe);
        exec.addInputToken(address(reent));
        reent.arm(exec);

        AchSponsoredExecutorV5.Order memory oR = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: address(reent),
            amountIn: 100e18,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: 1,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTarget.swap.selector, address(reent), address(tokenOut), 100e18, user, 1
            )
        });
        bytes memory swapSig = _signSwap(oR, userPk);
        bytes memory permitSig =
            _signPermit(reent, user, address(permit2), oR.amountIn, reent.nonces(user), oR.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorV5.PermitFailed.selector);
        exec.executeWithPermit(oR, swapSig, permitSig);
    }

    function test_Execute_1SigBackwardsCompatible() public {
        vm.prank(user);
        tokenIn.approve(address(permit2), type(uint256).max);

        uint256 amountIn = 75e6;
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);

        vm.prank(relayer);
        uint256 netOut = exec.execute(o, swapSig);
        assertEq(netOut, amountIn * 2);
        _assertClean();
    }

    function testFuzz_ExecuteWithPermit_ExactAllowanceZeroResidual(uint64 rawAmount) public {
        uint256 amountIn = bound(uint256(rawAmount), 1, 500_000e6);
        AchSponsoredExecutorV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(tokenIn, user, address(permit2), o.amountIn, tokenIn.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn * 2);
        assertEq(tokenIn.allowance(user, address(permit2)), 0);
        _assertClean();
    }
}
