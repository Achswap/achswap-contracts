// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchSponsoredExecutorBaseV5} from "../src/AchSponsoredExecutorBaseV5.sol";
import {IPermit2WitnessBase} from "../src/interfaces/IPermit2WitnessBase.sol";
import {IRouteExecutorPayerBase} from "../src/adapters/RouteAdapterBase.sol";
import {
    MockERC20,
    MockWETH9,
    MockFeeOnTransferToken,
    MockEthRejectingContract,
    MockPermit2Witness,
    MockStrangerPayer,
    MockStepAdapter,
    MockStrayEthTarget
} from "./mocks/BaseTestMocks.sol";

// ═══════════════════════════════════════════════════════════════════════════════
// Isolated Mocks for Base Fuzz & Invariant Suites
// ═══════════════════════════════════════════════════════════════════════════════

/// @dev Adapter that can mint ERC20 outputs OR deposit/mint WETH from its own ETH balance for ETH-output routes.
contract BaseInvWethAdapter {
    address public immutable executor;
    MockWETH9 public immutable weth;
    address public constant SINK = address(0xDEAD);

    constructor(address executor_, MockWETH9 weth_) {
        executor = executor_;
        weth = weth_;
    }

    receive() external payable {}

    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external {
        require(msg.sender == executor, "only executor");
        (uint256 rateBps, uint8 mode) = abi.decode(data, (uint256, uint8));
        if (mode == 2) IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn / 2);
        else if (mode == 3) IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn + 1);
        else if (mode == 4) IRouteExecutorPayerBase(executor).pay(tokenOut, SINK, amountIn);
        else if (mode == 6) {
            uint256 half = amountIn / 2;
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, half);
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn - half);
        } else {
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn);
        }
        if (mode == 5) return;
        uint256 out = (amountIn * rateBps) / 10000;
        if (tokenOut == address(weth)) {
            weth.deposit{value: out}();
            weth.transfer(executor, out);
        } else {
            MockERC20(tokenOut).mint(executor, out);
        }
    }
}

contract BaseInvFiatToken is ERC20Permit {
    bytes32 private constant _PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 dec_) ERC20(n, s) ERC20Permit(n) {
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
        require(block.timestamp <= deadline, "permit expired");
        bytes32 structHash = keccak256(abi.encode(_PERMIT_TYPEHASH, owner, spender, value, _useNonce(owner), deadline));
        bytes32 digest = _hashTypedDataV4(structHash);
        if (owner.code.length > 0) {
            (bool ok, bytes memory ret) =
                owner.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", digest, signature));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == bytes4(0x1626ba7e), "bad 1271");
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
            require(recovered != address(0) && recovered == owner, "bad eoa");
        }
        _approve(owner, spender, value);
    }
}

contract BaseInvPermit2_1271 is IPermit2WitnessBase {
    using SafeERC20 for IERC20;

    bytes32 private constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("Permit2");
    bytes32 private constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    string private constant PERMIT_WITNESS_STUB =
        "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,";
    uint256 private constant SECP256K1_HALF_N =
        0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

    mapping(address => mapping(uint256 => uint256)) public nonceBitmap;

    function DOMAIN_SEPARATOR() public view override returns (bytes32) {
        return keccak256(abi.encode(EIP712_DOMAIN_TYPEHASH, NAME_HASH, block.chainid, address(this)));
    }

    function permitWitnessTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external override {
        require(block.timestamp <= permit.deadline, "expired");
        require(transferDetails.requestedAmount <= permit.permitted.amount, "amount");

        uint256 wordPos = permit.nonce >> 8;
        uint256 bit = 1 << (permit.nonce & 0xff);
        uint256 flipped = nonceBitmap[owner][wordPos] ^= bit;
        require((flipped & bit) != 0, "nonce");

        bytes32 typeHash = keccak256(abi.encodePacked(PERMIT_WITNESS_STUB, witnessTypeString));
        bytes32 tokenPermissionsHash =
            keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted.token, permit.permitted.amount));
        bytes32 structHash = keccak256(
            abi.encode(typeHash, tokenPermissionsHash, msg.sender, permit.nonce, permit.deadline, witness)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));

        if (owner.code.length > 0) {
            (bool ok, bytes memory ret) =
                owner.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", digest, signature));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == bytes4(0x1626ba7e), "1271");
        } else {
            require(signature.length == 65, "len");
            bytes32 r = bytes32(signature[0:32]);
            bytes32 s = bytes32(signature[32:64]);
            uint8 v = uint8(signature[64]);
            require(uint256(s) <= SECP256K1_HALF_N, "high s");
            address recovered = ecrecover(digest, v, r, s);
            require(recovered != address(0) && recovered == owner, "signer");
        }
        IERC20(permit.permitted.token).safeTransferFrom(owner, transferDetails.to, transferDetails.requestedAmount);
    }
}

contract BaseInvV5Target {
    using SafeERC20 for IERC20;

    function swapErc20(address tokenIn, address tokenOut, uint256 spendIn, address recipient, uint256 outAmt) external {
        if (spendIn > 0) IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), spendIn);
        if (outAmt > 0) IERC20(tokenOut).safeTransfer(recipient, outAmt);
    }

    function swapToNative(address tokenIn, uint256 spendIn, address recipient, uint256 ethOut) external {
        if (spendIn > 0) IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), spendIn);
        (bool ok,) = recipient.call{value: ethOut}("");
        require(ok, "eth send");
    }

    receive() external payable {}
}

contract BaseInvReentrantPermitToken is BaseInvFiatToken {
    AchSponsoredExecutorBaseV5 public targetExec;
    bool public armed;

    constructor() BaseInvFiatToken("Reent", "RNT", 6) {}

    function arm(AchSponsoredExecutorBaseV5 exec_) external {
        targetExec = exec_;
        armed = true;
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        public
        override
    {
        if (armed) {
            armed = false;
            AchSponsoredExecutorBaseV5.Order memory emptyOrder;
            targetExec.execute(emptyOrder, "");
        }
        super.permit(owner, spender, value, deadline, v, r, s);
    }
}

contract BaseInv1271Wallet {
    address public immutable signer;

    constructor(address signer_) {
        signer = signer_;
    }

    receive() external payable {}

    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        if (sig.length != 65) return bytes4(0xffffffff);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 0x20))
            v := byte(0, calldataload(add(sig.offset, 0x40)))
        }
        return ecrecover(hash, v, r, s) == signer ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 1. Stateful Invariant Suite: AchRouteExecutorBase (Governance + ETH/WETH + DAG + FoT)
// ═══════════════════════════════════════════════════════════════════════════════

contract BaseRouteHandler is Test {
    uint256 public constant USER_PK = 0xA11CE;

    AchRouteExecutorBase public immutable ex;
    MockWETH9 public immutable weth;
    MockPermit2Witness public immutable permit2;
    BaseInvWethAdapter public immutable adapter;
    MockStrangerPayer public immutable strangerPayer;

    MockERC20 public immutable usdc;
    MockERC20 public immutable dai;
    MockERC20 public immutable mid;
    MockFeeOnTransferToken public immutable fotOut;

    address public immutable safe; // ETH-rejecting contract to prove WETH fee safety on ETH outputs!
    address public immutable safeAlt;
    address public immutable operator;
    address public immutable user;
    address public immutable partner;
    address public immutable attacker;

    uint256 public ghostPendingFeeAt;
    uint16 public ghostPendingFeeBps;
    uint256 public ghostPendingRecipAt;
    address public ghostPendingRecip;
    uint256 public ghostPendingAdapterAt;
    uint16 public ghostPendingAdapterId;
    uint16 public nextAdapterId = 10;

    uint256 public ghostDustUsdc;
    uint256 public ghostDustDai;
    uint256 public ghostDustMid;
    uint256 public ghostDustWeth;
    uint256 public ghostNonce;

    bool public ghostTimelockViolation;
    bool public ghostPrivilegeEscalation;
    bool public ghostAccountingViolation;
    bool public ghostAdversarialBypass;
    uint256 public ghostSwaps;

    constructor(
        AchRouteExecutorBase ex_,
        MockWETH9 weth_,
        MockPermit2Witness permit2_,
        BaseInvWethAdapter adapter_,
        MockERC20 usdc_,
        MockERC20 dai_,
        MockERC20 mid_,
        MockFeeOnTransferToken fotOut_,
        address safe_,
        address safeAlt_,
        address operator_,
        address partner_
    ) {
        ex = ex_;
        weth = weth_;
        permit2 = permit2_;
        adapter = adapter_;
        strangerPayer = new MockStrangerPayer();
        usdc = usdc_;
        dai = dai_;
        mid = mid_;
        fotOut = fotOut_;
        safe = safe_;
        safeAlt = safeAlt_;
        operator = operator_;
        user = vm.addr(USER_PK);
        partner = partner_;
        attacker = makeAddr("baseRouteAttacker");

        vm.deal(user, 100_000 ether);
        vm.deal(address(adapter), 100_000 ether);
        usdc.mint(user, 1e24);
        dai.mint(user, 1e24);

        vm.startPrank(user);
        usdc.approve(address(ex), type(uint256).max);
        usdc.approve(address(permit2), type(uint256).max);
        dai.approve(address(ex), type(uint256).max);
        weth.approve(address(ex), type(uint256).max);
        vm.stopPrank();
    }

    function _cfg() internal view returns (address recip, uint16 bps, uint64 ver, bool isPaused) {
        (recip, bps, ver) = ex.feeConfig();
        isPaused = ex.paused();
    }

    function _stepData(uint256 rate, uint8 mode) internal pure returns (bytes memory) {
        return abi.encode(rate, mode);
    }

    function _linearSingle(uint8 flags, uint128 amt, uint16 id, address outTok, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(3), flags, uint8(1), amt, uint8(1), id, outTok, uint16(data.length), data);
    }

    function _signPermit2(
        AchRouteExecutorBase.SwapRequest memory req,
        AchRouteExecutorBase.PartnerFeeConfig memory p,
        bytes memory route,
        uint256 nonce,
        uint256 pDeadline
    ) internal view returns (bytes memory) {
        bytes32 digest = ex.permit2SigningDigest(req, p, route, nonce, pDeadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(USER_PK, digest);
        return abi.encodePacked(r, s, v);
    }

    // ── Governance & Timelock ──

    function govFeeFlow(uint8 action, uint16 rawBps) external {
        uint8 a = action % 4;
        if (a == 0) {
            uint16 bps = rawBps % 10 < 8 ? uint16(bound(rawBps, 0, 100)) : uint16(bound(rawBps, 101, 500));
            vm.prank(safe);
            try ex.scheduleProtocolFee(bps) {
                if (bps > 100) ghostTimelockViolation = true;
                ghostPendingFeeAt = block.timestamp;
                ghostPendingFeeBps = bps;
            } catch {}
        } else if (a == 1) {
            vm.prank(safe);
            try ex.executeProtocolFee() {
                if (ghostPendingFeeAt == 0 || block.timestamp < ghostPendingFeeAt + 2 days) {
                    ghostTimelockViolation = true;
                }
                (, uint16 curBps,,) = _cfg();
                if (curBps != ghostPendingFeeBps || curBps > 100) ghostTimelockViolation = true;
                ghostPendingFeeAt = 0;
                ghostPendingFeeBps = 0;
            } catch {}
        } else if (a == 2) {
            uint16 bps = uint16(bound(rawBps, 0, 100));
            (, uint16 beforeBps,,) = _cfg();
            vm.prank(safe);
            try ex.decreaseProtocolFee(bps) {
                if (bps >= beforeBps) ghostTimelockViolation = true;
                ghostPendingFeeAt = 0;
                ghostPendingFeeBps = 0;
            } catch {}
        } else {
            vm.prank(safe);
            try ex.cancelProtocolFee() {
                ghostPendingFeeAt = 0;
                ghostPendingFeeBps = 0;
            } catch {}
        }
    }

    function govRecipientAndAdapterFlow(uint8 action, bool operatorSchedules) external {
        uint8 a = action % 4;
        if (a == 0) {
            (address curRecip,,,) = _cfg();
            address nextRecip = curRecip == safe ? safeAlt : safe;
            vm.prank(safe);
            try ex.scheduleProtocolFeeRecipient(nextRecip) {
                ghostPendingRecipAt = block.timestamp;
                ghostPendingRecip = nextRecip;
            } catch {}
        } else if (a == 1) {
            if (ghostPendingRecip == address(0)) return;
            vm.prank(attacker);
            try ex.acceptProtocolFeeRecipient() { ghostPrivilegeEscalation = true; } catch {}

            vm.prank(ghostPendingRecip);
            try ex.acceptProtocolFeeRecipient() {
                if (block.timestamp < ghostPendingRecipAt + 2 days) ghostTimelockViolation = true;
                ghostPendingRecipAt = 0;
                ghostPendingRecip = address(0);
            } catch {}
        } else if (a == 2) {
            if (ghostPendingAdapterId != 0 || nextAdapterId > 40) return;
            BaseInvWethAdapter fresh = new BaseInvWethAdapter(address(ex), weth);
            uint16 id = nextAdapterId++;

            // Post-init addInitialAdapter MUST ALWAYS revert.
            vm.prank(safe);
            try ex.addInitialAdapter(id, address(fresh)) { ghostTimelockViolation = true; } catch {}

            // On Base, both Safe and Operator may scheduleAdapter, but ONLY Safe may activateAdapter after 48h!
            vm.prank(operatorSchedules ? operator : safe);
            try ex.scheduleAdapter(id, address(fresh)) {
                ghostPendingAdapterId = id;
                ghostPendingAdapterAt = block.timestamp;
            } catch {}
        } else {
            if (ghostPendingAdapterId == 0) return;
            vm.prank(operator);
            try ex.activateAdapter(ghostPendingAdapterId) { ghostPrivilegeEscalation = true; } catch {}

            vm.prank(safe);
            try ex.activateAdapter(ghostPendingAdapterId) {
                if (block.timestamp < ghostPendingAdapterAt + 2 days) ghostTimelockViolation = true;
                uint16 id = ghostPendingAdapterId;
                ghostPendingAdapterId = 0;
                ghostPendingAdapterAt = 0;
                // Operator MUST NOT be able to permanently disable an adapter ID (Safe-only).
                vm.prank(operator);
                try ex.disableAdapter(id) { ghostPrivilegeEscalation = true; } catch {}

                // Safe disables permanently; re-scheduling disabled id MUST revert.
                vm.prank(safe);
                ex.disableAdapter(id);
                vm.prank(safe);
                try ex.scheduleAdapter(id, address(new BaseInvWethAdapter(address(ex), weth))) {
                    ghostTimelockViolation = true;
                } catch {}
            } catch {}
        }
    }

    function operatorAndAttackerProbes() external {
        (,,, bool wasPaused) = _cfg();
        if (!wasPaused) {
            vm.prank(operator);
            ex.pause();
        }
        vm.startPrank(operator);
        try ex.activate() { ghostPrivilegeEscalation = true; } catch {}
        try ex.scheduleProtocolFee(0) { ghostPrivilegeEscalation = true; } catch {}
        try ex.decreaseProtocolFee(0) { ghostPrivilegeEscalation = true; } catch {}
        try ex.scheduleProtocolFeeRecipient(operator) { ghostPrivilegeEscalation = true; } catch {}
        try ex.setOperator(attacker) { ghostPrivilegeEscalation = true; } catch {}
        try ex.transferOwnership(attacker) { ghostPrivilegeEscalation = true; } catch {}
        vm.stopPrank();

        vm.startPrank(attacker);
        try ex.pause() { ghostPrivilegeEscalation = true; } catch {}
        try ex.disableAdapter(1) { ghostPrivilegeEscalation = true; } catch {}
        try ex.pay(address(usdc), attacker, 1) { ghostPrivilegeEscalation = true; } catch {}
        vm.stopPrank();

        vm.prank(safe);
        try ex.renounceOwnership() { ghostPrivilegeEscalation = true; } catch {}

        vm.prank(safe);
        ex.activate();
    }

    function warpTime(uint32 delta) external {
        vm.warp(block.timestamp + bound(uint256(delta), 1, 4 days));
    }

    // ── Execution Actions ──

    function execEthInAndEthOutSwaps(uint64 rawAmt, uint16 rawPartnerBps, bool ethIn, bool singlePull) external {
        (address feeRecip, uint16 protoBps, uint64 ver, bool isPaused) = _cfg();
        if (isPaused) return;

        uint128 amt = uint128(bound(uint256(rawAmt), 10_000, 1 ether));
        uint16 partnerBps = uint16(bound(rawPartnerBps, 0, 100));
        AchRouteExecutorBase.PartnerFeeConfig memory p = partnerBps == 0
            ? AchRouteExecutorBase.PartnerFeeConfig(address(0), 0)
            : AchRouteExecutorBase.PartnerFeeConfig(partner, partnerBps);

        if (ethIn) {
            // Native ETH -> DAI (wraps ETH to WETH inside executor)
            bytes memory route = _linearSingle(singlePull ? 0x01 : 0x00, amt, 1, address(dai), _stepData(10000, 0));
            AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
                tokenIn: address(0),
                tokenOut: address(dai),
                recipient: user,
                amountIn: amt,
                minNetAmountOut: 1,
                deadline: block.timestamp + 3600,
                feeConfigVersion: ver
            });
            uint256 userDaiBefore = dai.balanceOf(user);
            uint256 feeBefore = dai.balanceOf(feeRecip);
            uint256 partBefore = dai.balanceOf(partner);
            vm.prank(user);
            uint256 netOut = ex.execute{value: amt}(req, p, route);
            uint256 expProto = Math.mulDiv(amt, protoBps, 10000);
            uint256 expPart = Math.mulDiv(amt, partnerBps, 10000);
            if (
                netOut != amt - expProto - expPart || dai.balanceOf(user) - userDaiBefore != netOut
                    || dai.balanceOf(feeRecip) - feeBefore != expProto || dai.balanceOf(partner) - partBefore != expPart
            ) {
                ghostAccountingViolation = true;
            }
        } else {
            // USDC -> Native ETH (fees paid in WETH to ETH-rejecting Safe, net unwrapped to ETH for user!)
            bytes memory route = _linearSingle(singlePull ? 0x01 : 0x00, amt, 1, address(weth), _stepData(10000, 0));
            AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
                tokenIn: address(usdc),
                tokenOut: address(0),
                recipient: user,
                amountIn: amt,
                minNetAmountOut: 1,
                deadline: block.timestamp + 3600,
                feeConfigVersion: ver
            });
            uint256 userEthBefore = user.balance;
            uint256 feeWethBefore = weth.balanceOf(feeRecip);
            uint256 partWethBefore = weth.balanceOf(partner);
            vm.prank(user);
            uint256 netOut = ex.execute(req, p, route);
            uint256 expProto = Math.mulDiv(amt, protoBps, 10000);
            uint256 expPart = Math.mulDiv(amt, partnerBps, 10000);
            if (
                netOut != amt - expProto - expPart || user.balance - userEthBefore != netOut
                    || weth.balanceOf(feeRecip) - feeWethBefore != expProto
                    || weth.balanceOf(partner) - partWethBefore != expPart
            ) {
                ghostAccountingViolation = true;
            }
        }
        ghostSwaps++;
    }

    function execDagAndPermit2Swap(uint64 rawAmt, uint16 rawSplit, uint16 rawPartnerBps, bool singlePull, bool usePermit2)
        external
    {
        (address feeRecip, uint16 protoBps, uint64 ver, bool isPaused) = _cfg();
        if (isPaused) return;

        uint256 amt = bound(uint256(rawAmt), 10_000, 1e12);
        uint16 split = uint16(bound(rawSplit, 1, 9999));
        uint16 partnerBps = uint16(bound(rawPartnerBps, 0, 100));

        // 3-token DAG: usdc (0) -> mid (1) & direct usdc (0) -> dai (2), then mid (1) -> dai (2)
        bytes memory d = _stepData(10000, 0);
        bytes memory route = abi.encodePacked(
            uint8(4),
            singlePull ? uint8(1) : uint8(0),
            uint8(3),
            address(mid),
            uint8(3),
            uint8(0), uint8(1), uint16(1), split, uint16(d.length), d,
            uint8(0), uint8(2), uint16(1), uint16(10000), uint16(d.length), d,
            uint8(1), uint8(2), uint16(1), uint16(10000), uint16(d.length), d
        );

        AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
            tokenIn: address(usdc),
            tokenOut: address(dai),
            recipient: user,
            amountIn: amt,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        AchRouteExecutorBase.PartnerFeeConfig memory p = partnerBps == 0
            ? AchRouteExecutorBase.PartnerFeeConfig(address(0), 0)
            : AchRouteExecutorBase.PartnerFeeConfig(partner, partnerBps);

        uint256 userBefore = dai.balanceOf(user);
        uint256 feeBefore = dai.balanceOf(feeRecip);
        uint256 partBefore = dai.balanceOf(partner);

        uint256 netOut;
        if (usePermit2) {
            uint256 nonce = ++ghostNonce;
            uint256 pDeadline = block.timestamp + 3600;
            bytes memory sig = _signPermit2(req, p, route, nonce, pDeadline);
            vm.prank(user);
            netOut = ex.executeWithPermit2(req, p, route, nonce, pDeadline, sig);
        } else {
            vm.prank(user);
            netOut = ex.execute(req, p, route);
        }

        uint256 expProto = Math.mulDiv(amt, protoBps, 10000);
        uint256 expPart = Math.mulDiv(amt, partnerBps, 10000);
        if (
            netOut != amt - expProto - expPart || dai.balanceOf(user) - userBefore != netOut
                || dai.balanceOf(feeRecip) - feeBefore != expProto || dai.balanceOf(partner) - partBefore != expPart
        ) {
            ghostAccountingViolation = true;
        }
        ghostSwaps++;
    }

    function execFoTAndHostileProbes(uint64 rawAmt, uint32 rawDust, uint8 modePick) external {
        (, , uint64 ver, bool isPaused) = _cfg();
        uint256 d = bound(uint256(rawDust), 1, 100_000);
        usdc.mint(address(ex), d);
        ghostDustUsdc += d;
        dai.mint(address(ex), d);
        ghostDustDai += d;

        if (isPaused) return;

        // FoT output measured delivery
        uint128 amt = uint128(bound(uint256(rawAmt), 10_000, 1e12));
        bytes memory fotRoute = _linearSingle(0x00, amt, 1, address(fotOut), _stepData(10000, 0));
        AchRouteExecutorBase.SwapRequest memory fotReq = AchRouteExecutorBase.SwapRequest({
            tokenIn: address(usdc),
            tokenOut: address(fotOut),
            recipient: user,
            amountIn: amt,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        uint256 userFotBefore = fotOut.balanceOf(user);
        vm.prank(user);
        uint256 netFot = ex.execute(fotReq, AchRouteExecutorBase.PartnerFeeConfig(address(0), 0), fotRoute);
        if (fotOut.balanceOf(user) - userFotBefore != netFot || netFot == 0) ghostAccountingViolation = true;

        // Hostile adapter modes (2..5) + stranger pay MUST ALL revert!
        uint8 mode = uint8(2 + (modePick % 4));
        bytes memory badRoute = _linearSingle(0x00, 10000, 1, address(dai), _stepData(10000, mode));
        AchRouteExecutorBase.SwapRequest memory badReq = AchRouteExecutorBase.SwapRequest({
            tokenIn: address(usdc),
            tokenOut: address(dai),
            recipient: user,
            amountIn: 10000,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        vm.prank(user);
        try ex.execute(badReq, AchRouteExecutorBase.PartnerFeeConfig(address(0), 0), badRoute) {
            ghostAdversarialBypass = true;
        } catch {}

        try strangerPayer.steal(address(ex), address(usdc), 1) {
            ghostAdversarialBypass = true;
        } catch {}
    }
}

contract BaseRouteExecutorInvariantTest is StdInvariant, Test {
    BaseRouteHandler internal handler;

    function setUp() public {
        address safe = address(new MockEthRejectingContract());
        address safeAlt = address(new MockEthRejectingContract());
        address operator = makeAddr("baseInvOp");
        address partner = address(new MockEthRejectingContract());

        MockWETH9 weth = new MockWETH9();
        MockPermit2Witness permit2 = new MockPermit2Witness();
        AchRouteExecutorBase ex = new AchRouteExecutorBase(safe, operator, safe, 25, address(weth), address(permit2));
        BaseInvWethAdapter adapter = new BaseInvWethAdapter(address(ex), weth);

        vm.startPrank(safe);
        ex.addInitialAdapter(1, address(adapter));
        ex.activate();
        vm.stopPrank();

        MockERC20 usdc = new MockERC20("USDC", "USDC", 6);
        MockERC20 dai = new MockERC20("DAI", "DAI", 18);
        MockERC20 mid = new MockERC20("MID", "MID", 18);
        MockFeeOnTransferToken fotOut = new MockFeeOnTransferToken(200);

        handler = new BaseRouteHandler(
            ex, weth, permit2, adapter, usdc, dai, mid, fotOut, safe, safeAlt, operator, partner
        );
        targetContract(address(handler));
    }

    function invariant_BaseRouteExecutor_AllSafetyProperties() public view {
        AchRouteExecutorBase ex = handler.ex();
        (, uint16 protoBps, uint64 ver) = ex.feeConfig();
        assertLe(protoBps, 100, "protocolFeeBps > 100");
        assertGe(ver, 1);
        assertTrue(ex.initialized(), "initialized reversed");

        assertFalse(handler.ghostTimelockViolation(), "timelock violated");
        assertFalse(handler.ghostPrivilegeEscalation(), "privilege escalation");
        assertFalse(handler.ghostAccountingViolation(), "accounting violation");
        assertFalse(handler.ghostAdversarialBypass(), "hostile adapter bypass");

        assertEq(handler.usdc().balanceOf(address(ex)), handler.ghostDustUsdc(), "usdc residue/drain");
        assertEq(handler.dai().balanceOf(address(ex)), handler.ghostDustDai(), "dai residue/drain");
        assertEq(handler.mid().balanceOf(address(ex)), handler.ghostDustMid(), "mid residue");
        assertEq(handler.weth().balanceOf(address(ex)), handler.ghostDustWeth(), "weth residue");
        assertEq(address(ex).balance, 0, "trapped ETH");
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 2. Stateful Invariant Suite: AchSponsoredExecutorBaseV5 (EOA + 1271 + Native ETH Out)
// ═══════════════════════════════════════════════════════════════════════════════

contract BaseSponsoredV5Handler is Test {
    bytes32 private constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    uint256 private constant USER_PK = 0xA11CE;
    uint256 private constant SCW_PK = 0xC0DE;

    AchSponsoredExecutorBaseV5 public immutable exec;
    BaseInvPermit2_1271 public immutable permit2;
    BaseInvFiatToken public immutable usdc;
    BaseInvReentrantPermitToken public immutable reentToken;
    MockERC20 public immutable tokenOut;
    BaseInvV5Target public immutable target;
    MockStrayEthTarget public immutable strayTarget;

    address public immutable safe;
    address public immutable operator;
    address public immutable relayer;
    address public immutable relayer2;
    address public immutable user;
    BaseInv1271Wallet public immutable scw;
    address public immutable attacker;

    uint256 private _nonceSeq;
    uint256 public ghostExecUsdcDust;
    uint256 public ghostExecOutDust;
    uint256 public ghostExecEthDust;

    bool public ghostAllowanceLeak;
    bool public ghostDustViolation;
    bool public ghostReplaySucceeded;
    bool public ghostEscalationSucceeded;
    bool public ghostAttackSucceeded;
    uint256 public ghostSuccessfulSwaps;

    constructor(
        AchSponsoredExecutorBaseV5 exec_,
        BaseInvPermit2_1271 permit2_,
        BaseInvFiatToken usdc_,
        BaseInvReentrantPermitToken reentToken_,
        MockERC20 tokenOut_,
        BaseInvV5Target target_,
        MockStrayEthTarget strayTarget_,
        address safe_,
        address operator_,
        address relayer_,
        address relayer2_
    ) {
        exec = exec_;
        permit2 = permit2_;
        usdc = usdc_;
        reentToken = reentToken_;
        tokenOut = tokenOut_;
        target = target_;
        strayTarget = strayTarget_;
        safe = safe_;
        operator = operator_;
        relayer = relayer_;
        relayer2 = relayer2_;
        user = vm.addr(USER_PK);
        scw = new BaseInv1271Wallet(vm.addr(SCW_PK));
        attacker = makeAddr("baseV5Attacker");

        usdc.mint(user, 1e18);
        usdc.mint(address(scw), 1e18);
        reentToken.mint(user, 1e18);
        tokenOut.mint(address(target), 1e24);
        vm.deal(address(target), 100_000 ether);
        vm.deal(address(strayTarget), 10_000 ether);
    }

    function _nextNonce() internal returns (uint256) {
        return ++_nonceSeq + (uint256(1) << 64);
    }

    function _signSwap(AchSponsoredExecutorBaseV5.Order memory o, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = exec.signingDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signPermit(BaseInvFiatToken tok, address owner_, uint256 value_, uint256 deadline_, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(PERMIT_TYPEHASH, owner_, address(permit2), value_, tok.nonces(owner_), deadline_)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", tok.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function execGaslessSwap(uint64 rawAmt, uint8 modePick, bool isScw, bool frontRunPermit) external {
        if (exec.paused() || !exec.isRelayer(relayer) || !exec.isInputToken(address(usdc))) return;
        uint256 amountIn = bound(uint256(rawAmt), 100, 1e11);
        address trader = isScw ? address(scw) : user;
        uint256 pk = isScw ? SCW_PK : USER_PK;
        uint8 mode = modePick % 4;
        // 0 = ERC20 full, 1 = ERC20 partial input refund, 2 = native ETH out (via executor forward), 3 = ERC20 + stray ETH refund

        address tgt = address(target);
        address spd = address(target);
        address tOut = address(tokenOut);
        uint256 expectedSpent = amountIn;
        uint256 expectedEthGain = 0;
        bytes memory callData;

        if (mode == 0) {
            callData = abi.encodeCall(BaseInvV5Target.swapErc20, (address(usdc), address(tokenOut), amountIn, trader, amountIn));
        } else if (mode == 1) {
            expectedSpent = amountIn / 2;
            callData = abi.encodeCall(BaseInvV5Target.swapErc20, (address(usdc), address(tokenOut), expectedSpent, trader, amountIn));
        } else if (mode == 2) {
            tOut = address(0);
            expectedEthGain = amountIn;
            // Deliver ETH to executor so executor measures delta and forwards strictly `ethReceived` to recipient!
            callData = abi.encodeCall(BaseInvV5Target.swapToNative, (address(usdc), amountIn, address(exec), amountIn));
        } else {
            tgt = address(strayTarget);
            spd = address(strayTarget);
            expectedEthGain = 7777;
            callData = abi.encodeCall(
                MockStrayEthTarget.deliverWithStrayEth, (address(usdc), address(tokenOut), trader, amountIn, amountIn, expectedEthGain)
            );
        }

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: trader,
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: tgt,
            spender: spd,
            tokenOut: tOut,
            minAmountOut: amountIn,
            recipient: trader,
            value: 0,
            callData: callData
        });

        bytes memory swapSig = _signSwap(o, pk);
        bytes memory permitSig = _signPermit(usdc, trader, amountIn, o.deadline, pk);

        if (frontRunPermit && !isScw) {
            bytes32 r;
            bytes32 s;
            uint8 v;
            assembly {
                r := mload(add(permitSig, 32))
                s := mload(add(permitSig, 64))
                v := byte(0, mload(add(permitSig, 96)))
            }
            vm.prank(attacker);
            usdc.permit(trader, address(permit2), amountIn, o.deadline, v, r, s);
        }

        uint256 inBefore = usdc.balanceOf(trader);
        uint256 outBefore = tokenOut.balanceOf(trader);
        uint256 ethBefore = trader.balance;

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);

        if (usdc.allowance(trader, address(permit2)) != 0) ghostAllowanceLeak = true;
        if (usdc.allowance(address(exec), spd) != 0) ghostAllowanceLeak = true;
        if (inBefore - usdc.balanceOf(trader) != expectedSpent) ghostDustViolation = true;
        if (tOut == address(0)) {
            if (trader.balance - ethBefore != netOut || netOut != expectedEthGain) ghostDustViolation = true;
        } else {
            if (tokenOut.balanceOf(trader) - outBefore != netOut || netOut < amountIn) ghostDustViolation = true;
            if (expectedEthGain > 0 && trader.balance - ethBefore != expectedEthGain) ghostDustViolation = true;
        }

        // Nonce replay MUST ALWAYS revert!
        vm.prank(relayer);
        try exec.execute(o, swapSig) { ghostReplaySucceeded = true; } catch {}

        ghostSuccessfulSwaps++;
    }

    function donateDustAndRescue(uint32 rawDust, bool rescueNow) external {
        uint256 d = bound(uint256(rawDust), 1, 50_000);
        usdc.mint(address(exec), d);
        ghostExecUsdcDust += d;
        tokenOut.mint(address(exec), d);
        ghostExecOutDust += d;
        vm.deal(address(exec), address(exec).balance + d);
        ghostExecEthDust += d;

        if (rescueNow) {
            if (ghostExecUsdcDust > 0) {
                vm.prank(safe);
                exec.rescueTokens(address(usdc), ghostExecUsdcDust);
                ghostExecUsdcDust = 0;
            }
            if (ghostExecOutDust > 0) {
                vm.prank(safe);
                exec.rescueTokens(address(tokenOut), ghostExecOutDust);
                ghostExecOutDust = 0;
            }
            if (ghostExecEthDust > 0) {
                vm.prank(safe);
                exec.rescueETH();
                ghostExecEthDust = 0;
            }
        }
    }

    function operatorContainmentAndAdversarialProbes(uint8 pick) external {
        uint8 p = pick % 3;
        if (p == 0) {
            if (!exec.paused()) {
                vm.prank(operator);
                exec.pause();
            }
            vm.startPrank(operator);
            try exec.unpause() { ghostEscalationSucceeded = true; } catch {}
            try exec.addInputToken(attacker) { ghostEscalationSucceeded = true; } catch {}
            try exec.addTarget(attacker) { ghostEscalationSucceeded = true; } catch {}
            try exec.addApprovalTarget(attacker) { ghostEscalationSucceeded = true; } catch {}
            try exec.addRelayer(attacker) { ghostEscalationSucceeded = true; } catch {}
            try exec.setRelayerEnforcement(false) { ghostEscalationSucceeded = true; } catch {}
            try exec.setOperator(attacker) { ghostEscalationSucceeded = true; } catch {}
            try exec.rescueTokens(address(usdc), 1) { ghostEscalationSucceeded = true; } catch {}
            try exec.rescueETH() { ghostEscalationSucceeded = true; } catch {}
            vm.stopPrank();

            if (exec.isRelayer(relayer2)) {
                vm.prank(operator);
                exec.removeRelayer(relayer2);
            }
            vm.startPrank(safe);
            if (!exec.isRelayer(relayer2)) exec.addRelayer(relayer2);
            exec.unpause();
            vm.stopPrank();
        } else if (p == 1) {
            // Non-zero order.value MUST ALWAYS revert on Base V5!
            AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
                user: user,
                tokenIn: address(usdc),
                amountIn: 1000,
                nonce: _nextNonce(),
                deadline: block.timestamp + 1200,
                target: address(target),
                spender: address(target),
                tokenOut: address(tokenOut),
                minAmountOut: 1000,
                recipient: user,
                value: 1,
                callData: abi.encodeCall(BaseInvV5Target.swapErc20, (address(usdc), address(tokenOut), 1000, user, 1000))
            });
            bytes memory swapSig = _signSwap(o, USER_PK);
            bytes memory permitSig = _signPermit(usdc, user, 1000, o.deadline, USER_PK);
            vm.prank(relayer);
            try exec.executeWithPermit(o, swapSig, permitSig) { ghostAttackSucceeded = true; } catch {}
        } else {
            // Permit reentrancy MUST revert!
            reentToken.arm(exec);
            AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
                user: user,
                tokenIn: address(reentToken),
                amountIn: 1000,
                nonce: _nextNonce(),
                deadline: block.timestamp + 1200,
                target: address(target),
                spender: address(target),
                tokenOut: address(tokenOut),
                minAmountOut: 1000,
                recipient: user,
                value: 0,
                callData: abi.encodeCall(BaseInvV5Target.swapErc20, (address(reentToken), address(tokenOut), 1000, user, 1000))
            });
            bytes memory swapSig = _signSwap(o, USER_PK);
            bytes memory permitSig = _signPermit(reentToken, user, 1000, o.deadline, USER_PK);
            vm.prank(relayer);
            try exec.executeWithPermit(o, swapSig, permitSig) { ghostAttackSucceeded = true; } catch {}
        }
    }
}

contract BaseSponsoredExecutorV5InvariantTest is StdInvariant, Test {
    BaseSponsoredV5Handler internal handler;

    function setUp() public {
        address safe = makeAddr("baseV5Safe");
        address operator = makeAddr("baseV5Op");
        address relayer = makeAddr("baseV5Relayer1");
        address relayer2 = makeAddr("baseV5Relayer2");

        BaseInvPermit2_1271 permit2 = new BaseInvPermit2_1271();
        BaseInvFiatToken usdc = new BaseInvFiatToken("USDC", "USDC", 6);
        BaseInvReentrantPermitToken reentToken = new BaseInvReentrantPermitToken();
        MockERC20 tokenOut = new MockERC20("OUT", "OUT", 18);
        BaseInvV5Target target = new BaseInvV5Target();
        MockStrayEthTarget strayTarget = new MockStrayEthTarget();

        address[] memory inputs = new address[](2);
        inputs[0] = address(usdc);
        inputs[1] = address(reentToken);
        address[] memory targets = new address[](2);
        targets[0] = address(target);
        targets[1] = address(strayTarget);
        address[] memory spenders = new address[](2);
        spenders[0] = address(target);
        spenders[1] = address(strayTarget);
        address[] memory relayers = new address[](2);
        relayers[0] = relayer;
        relayers[1] = relayer2;

        AchSponsoredExecutorBaseV5 exec =
            new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, inputs, targets, spenders, relayers);

        handler = new BaseSponsoredV5Handler(
            exec, permit2, usdc, reentToken, tokenOut, target, strayTarget, safe, operator, relayer, relayer2
        );
        targetContract(address(handler));
    }

    function invariant_BaseSponsoredV5_AllSafetyProperties() public view {
        AchSponsoredExecutorBaseV5 exec = handler.exec();
        assertFalse(handler.ghostAllowanceLeak(), "Permit2 or spender allowance leaked");
        assertFalse(handler.ghostDustViolation(), "dust or ETH/ERC20 refund accounting violated");
        assertFalse(handler.ghostReplaySucceeded(), "nonce replay succeeded");
        assertFalse(handler.ghostEscalationSucceeded(), "operator escalated privileges");
        assertFalse(handler.ghostAttackSucceeded(), "reentrancy or bad value attack succeeded");

        assertEq(handler.usdc().allowance(handler.user(), address(handler.permit2())), 0);
        assertEq(handler.usdc().allowance(address(handler.scw()), address(handler.permit2())), 0);
        assertEq(handler.usdc().allowance(address(exec), address(handler.target())), 0);
        assertEq(handler.usdc().allowance(address(exec), address(handler.strayTarget())), 0);
        assertEq(handler.usdc().balanceOf(address(exec)), handler.ghostExecUsdcDust());
        assertEq(handler.tokenOut().balanceOf(address(exec)), handler.ghostExecOutDust());
        assertEq(address(exec).balance, handler.ghostExecEthDust());
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 3. Deep Stateless Fuzz Suite (Base Router ETH/WETH/DAG + Base V5 Native ETH Out)
// ═══════════════════════════════════════════════════════════════════════════════

contract BaseStatelessFuzzTest is Test {
    uint256 internal constant USER_PK = 0xCAFE1;
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    address internal user;
    address internal safe;
    address internal operator = makeAddr("fuzzBaseOp");
    address internal partner;
    address internal relayer = makeAddr("fuzzBaseRelayer");

    MockWETH9 internal weth;
    BaseInvPermit2_1271 internal permit2;
    MockERC20 internal usdc;
    MockERC20 internal dai;
    MockERC20 internal mid;

    function setUp() public {
        user = vm.addr(USER_PK);
        safe = address(new MockEthRejectingContract());
        partner = address(new MockEthRejectingContract());
        vm.deal(user, 1_000_000 ether);
        weth = new MockWETH9();
        permit2 = new BaseInvPermit2_1271();
        usdc = new MockERC20("USDC", "USDC", 6);
        dai = new MockERC20("DAI", "DAI", 18);
        mid = new MockERC20("MID", "MID", 18);
        usdc.mint(user, 1e24);
    }

    function testFuzz_BaseRouter_EthToErc20AndErc20ToEth_WethFeesOnEthRejectingSafe(
        uint64 rawAmt,
        uint16 protoBps,
        uint16 partnerBps,
        bool singlePull
    ) public {
        uint128 amt = uint128(bound(uint256(rawAmt), 10_000, 50 ether));
        protoBps = uint16(bound(protoBps, 0, 100));
        partnerBps = uint16(bound(partnerBps, 0, 100));

        AchRouteExecutorBase ex =
            new AchRouteExecutorBase(safe, operator, safe, protoBps, address(weth), address(permit2));
        BaseInvWethAdapter adapter = new BaseInvWethAdapter(address(ex), weth);
        vm.deal(address(adapter), 100_000 ether);
        vm.startPrank(safe);
        ex.addInitialAdapter(1, address(adapter));
        ex.activate();
        vm.stopPrank();

        AchRouteExecutorBase.PartnerFeeConfig memory p = partnerBps == 0
            ? AchRouteExecutorBase.PartnerFeeConfig(address(0), 0)
            : AchRouteExecutorBase.PartnerFeeConfig(partner, partnerBps);

        // ETH -> USDC
        bytes memory d = abi.encode(uint256(10000), uint8(0));
        bytes memory r1 = abi.encodePacked(uint8(3), singlePull ? uint8(1) : uint8(0), uint8(1), amt, uint8(1), uint16(1), address(usdc), uint16(d.length), d);
        AchRouteExecutorBase.SwapRequest memory req1 = AchRouteExecutorBase.SwapRequest({
            tokenIn: address(0),
            tokenOut: address(usdc),
            recipient: user,
            amountIn: amt,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: 1
        });
        vm.prank(user);
        uint256 netUsdc = ex.execute{value: amt}(req1, p, r1);
        assertEq(netUsdc, amt - Math.mulDiv(amt, protoBps, 10000) - Math.mulDiv(amt, partnerBps, 10000));
        assertEq(weth.balanceOf(address(ex)), 0);
        assertEq(address(ex).balance, 0);

        // USDC -> ETH (fees go in WETH to ETH-rejecting Safe + Partner; net unwrapped to ETH for user!)
        vm.prank(user);
        usdc.approve(address(ex), netUsdc);
        bytes memory r2 = abi.encodePacked(uint8(3), singlePull ? uint8(1) : uint8(0), uint8(1), uint128(netUsdc), uint8(1), uint16(1), address(weth), uint16(d.length), d);
        AchRouteExecutorBase.SwapRequest memory req2 = AchRouteExecutorBase.SwapRequest({
            tokenIn: address(usdc),
            tokenOut: address(0),
            recipient: user,
            amountIn: netUsdc,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: 1
        });
        uint256 userEthBefore = user.balance;
        vm.prank(user);
        uint256 netEth = ex.execute(req2, p, r2);
        uint256 expProto2 = Math.mulDiv(netUsdc, protoBps, 10000);
        uint256 expPart2 = Math.mulDiv(netUsdc, partnerBps, 10000);
        assertEq(netEth, netUsdc - expProto2 - expPart2);
        assertEq(user.balance - userEthBefore, netEth);
        assertEq(weth.balanceOf(safe), expProto2);
        assertEq(weth.balanceOf(partner), expPart2);
        assertEq(weth.balanceOf(address(ex)), 0);
        assertEq(address(ex).balance, 0);
    }

    function testFuzz_BaseV5_NativeEthOut_PartialSpend_PreDust_AndFrontRunPermit(
        uint64 rawAmt,
        uint64 rawSpend,
        uint64 rawDustIn,
        uint64 rawDustEth,
        bool deliverDirect,
        bool frontRun
    ) public {
        uint256 amountIn = bound(uint256(rawAmt), 100, 1e12);
        uint256 spendIn = bound(uint256(rawSpend), 1, amountIn);
        uint256 preDustIn = bound(uint256(rawDustIn), 0, 1e9);
        uint256 preDustEth = bound(uint256(rawDustEth), 0, 2 ether);

        BaseInvFiatToken tokIn = new BaseInvFiatToken("USDC", "USDC", 6);
        BaseInvV5Target tgt = new BaseInvV5Target();
        vm.deal(address(tgt), 100_000 ether);
        tokIn.mint(user, amountIn);

        address[] memory inputs = new address[](1);
        inputs[0] = address(tokIn);
        address[] memory targets = new address[](1);
        targets[0] = address(tgt);
        address[] memory spenders = new address[](1);
        spenders[0] = address(tgt);
        address[] memory relayers = new address[](1);
        relayers[0] = relayer;

        AchSponsoredExecutorBaseV5 exec =
            new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, inputs, targets, spenders, relayers);

        if (preDustIn > 0) tokIn.mint(address(exec), preDustIn);
        if (preDustEth > 0) vm.deal(address(exec), preDustEth);

        address ethDest = deliverDirect ? user : address(exec);
        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(tokIn),
            amountIn: amountIn,
            nonce: 1 + (uint256(1) << 64),
            deadline: block.timestamp + 1200,
            target: address(tgt),
            spender: address(tgt),
            tokenOut: address(0),
            minAmountOut: amountIn,
            recipient: user,
            value: 0,
            callData: abi.encodeCall(BaseInvV5Target.swapToNative, (address(tokIn), spendIn, ethDest, amountIn))
        });

        bytes32 digest = exec.signingDigest(o);
        (uint8 sv, bytes32 sr, bytes32 ss) = vm.sign(USER_PK, digest);
        bytes memory swapSig = abi.encodePacked(sr, ss, sv);

        bytes32 pStruct = keccak256(
            abi.encode(PERMIT_TYPEHASH, user, address(permit2), amountIn, tokIn.nonces(user), o.deadline)
        );
        bytes32 pDigest = keccak256(abi.encodePacked("\x19\x01", tokIn.DOMAIN_SEPARATOR(), pStruct));
        (uint8 pv, bytes32 pr, bytes32 ps) = vm.sign(USER_PK, pDigest);
        bytes memory permitSig = abi.encodePacked(pr, ps, pv);

        if (frontRun) {
            tokIn.permit(user, address(permit2), amountIn, o.deadline, pv, pr, ps);
        }

        uint256 userEthBefore = user.balance;
        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);

        assertEq(netOut, amountIn);
        assertEq(user.balance - userEthBefore, amountIn);
        assertEq(tokIn.balanceOf(user), amountIn - spendIn, "leftover input refunded");
        assertEq(tokIn.balanceOf(address(exec)), preDustIn, "pre-existing tokenIn dust preserved");
        assertEq(address(exec).balance, preDustEth, "pre-existing ETH dust preserved");
        assertEq(tokIn.allowance(user, address(permit2)), 0, "zero lingering Permit2 allowance");
        assertEq(tokIn.allowance(address(exec), address(tgt)), 0, "zero lingering spender allowance");
    }
}
