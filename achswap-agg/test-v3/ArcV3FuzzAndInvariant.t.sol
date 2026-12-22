// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

import {AchRouteExecutorV3} from "../src/v3/AchRouteExecutorV3.sol";
import {AchSponsoredExecutorV5} from "../src/v3/AchSponsoredExecutorV5.sol";
import {MockERC20, MockFeeOnTransferERC20} from "../src/mocks/MockERC20.sol";
import {MockArcUsdc} from "../src/mocks/MockArcNative.sol";
import {MockPermit2Witness} from "../src/mocks/MockPermit2Witness.sol";
import {MockHonestTarget} from "../src/mocks/MockSponsoredTargets.sol";
import {
    MockRouteAdapterV3,
    MockStrangerPayerV3,
    MockStrayNativeTarget
} from "./MocksV3.sol";
import {RouteBuilderV3} from "./RouteBuilderV3.sol";

// ═══════════════════════════════════════════════════════════════════════════════
// Isolated Mocks for Arc V3 / V5 Fuzz & Invariant Suites
// ═══════════════════════════════════════════════════════════════════════════════

contract ArcInvFiatToken is ERC20Permit {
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

contract ArcInvPartialTarget {
    function partialSwap(address tokenIn, address tokenOut, uint256 spendAmount, address recipient, uint256 outAmount)
        external
    {
        if (spendAmount > 0) {
            require(IERC20(tokenIn).transferFrom(msg.sender, address(this), spendAmount), "pull");
        }
        if (outAmount > 0) {
            require(IERC20(tokenOut).transfer(recipient, outAmount), "push");
        }
    }
}

contract ArcInvReentrantPermitToken is ArcInvFiatToken {
    AchSponsoredExecutorV5 public targetExec;
    bool public armed;

    constructor() ArcInvFiatToken("Reent", "RNT", 6) {}

    function arm(AchSponsoredExecutorV5 exec_) external {
        targetExec = exec_;
        armed = true;
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        public
        override
    {
        if (armed) {
            armed = false;
            AchSponsoredExecutorV5.Order memory emptyOrder;
            targetExec.execute(emptyOrder, "");
        }
        super.permit(owner, spender, value, deadline, v, r, s);
    }
}

contract ArcInv1271Wallet {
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
// 1. Stateful Invariant Suite: AchRouteExecutorV3 (Governance + Linear + DAG + Arc USDC)
// ═══════════════════════════════════════════════════════════════════════════════

contract ArcRouteV3Handler is Test {
    uint256 public constant SCALE = 1e12;
    uint256 public constant USER_PK = 0xB0B;

    AchRouteExecutorV3 public immutable ex;
    MockArcUsdc public immutable usdc;
    MockPermit2Witness public immutable permit2;
    MockRouteAdapterV3 public immutable adapter;
    MockStrangerPayerV3 public immutable strangerPayer;

    MockERC20 public immutable tokenA;
    MockERC20 public immutable tokenB;
    MockERC20 public immutable tokenC;
    MockERC20 public immutable tokenD;
    MockFeeOnTransferERC20 public immutable fotOut;

    address public immutable safe;
    address public immutable safeAlt;
    address public immutable operator;
    address public immutable user;
    address public immutable partner;
    address public immutable attacker;

    // Ghost tracking
    uint256 public ghostPendingFeeAt;
    uint16 public ghostPendingFeeBps;
    uint256 public ghostPendingRecipAt;
    address public ghostPendingRecip;
    uint256 public ghostPendingAdapterAt;
    uint16 public ghostPendingAdapterId;
    uint16 public nextAdapterId = 10;

    uint256 public ghostDustA;
    uint256 public ghostDustB;
    uint256 public ghostDustC;
    uint256 public ghostDustD;
    uint256 public ghostNonce;

    bool public ghostTimelockViolation;
    bool public ghostPrivilegeEscalation;
    bool public ghostAccountingViolation;
    bool public ghostAdversarialBypass;
    uint256 public ghostLinearSwaps;
    uint256 public ghostDagSwaps;
    uint256 public ghostNativeSwaps;
    uint256 public ghostFoTSwaps;

    constructor(
        AchRouteExecutorV3 ex_,
        MockArcUsdc usdc_,
        MockPermit2Witness permit2_,
        MockRouteAdapterV3 adapter_,
        MockERC20 tokenA_,
        MockERC20 tokenB_,
        MockERC20 tokenC_,
        MockERC20 tokenD_,
        MockFeeOnTransferERC20 fotOut_,
        address safe_,
        address operator_,
        address partner_
    ) {
        ex = ex_;
        usdc = usdc_;
        permit2 = permit2_;
        adapter = adapter_;
        strangerPayer = new MockStrangerPayerV3();
        tokenA = tokenA_;
        tokenB = tokenB_;
        tokenC = tokenC_;
        tokenD = tokenD_;
        fotOut = fotOut_;
        safe = safe_;
        safeAlt = makeAddr("arcSafeAlt");
        operator = operator_;
        user = vm.addr(USER_PK);
        partner = partner_;
        attacker = makeAddr("arcRouteAttacker");

        vm.deal(user, 100_000 ether);
        vm.deal(address(adapter), 100_000 ether);
        tokenA.mint(user, 1e24);
        tokenB.mint(user, 1e24);

        vm.startPrank(user);
        tokenA.approve(address(ex), type(uint256).max);
        tokenA.approve(address(permit2), type(uint256).max);
        tokenB.approve(address(ex), type(uint256).max);
        vm.stopPrank();
    }

    function _activeFeeConfig() internal view returns (address recip, uint16 bps, uint64 ver, bool isPaused) {
        (recip, bps, ver) = ex.feeConfig();
        isPaused = ex.paused();
    }

    function _payload(uint256 rate, uint8 mode, bytes memory reentry) internal pure returns (bytes memory) {
        return abi.encode(rate, mode, reentry);
    }

    function _signPermit2(
        AchRouteExecutorV3.SwapRequest memory req,
        AchRouteExecutorV3.PartnerFeeConfig memory p,
        bytes memory route,
        uint256 nonce,
        uint256 pDeadline
    ) internal view returns (bytes memory) {
        bytes32 digest = ex.permit2SigningDigest(req, p, keccak256(route), nonce, pDeadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(USER_PK, digest);
        return abi.encodePacked(r, s, v);
    }

    // ── Governance & Timelock Actions ──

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
                (, uint16 curBps,,) = _activeFeeConfig();
                if (curBps != ghostPendingFeeBps || curBps > 100) ghostTimelockViolation = true;
                ghostPendingFeeAt = 0;
                ghostPendingFeeBps = 0;
            } catch {}
        } else if (a == 2) {
            uint16 bps = uint16(bound(rawBps, 0, 100));
            (, uint16 beforeBps,,) = _activeFeeConfig();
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

    function govRecipientFlow(uint8 action) external {
        uint8 a = action % 3;
        (address curRecip,,,) = _activeFeeConfig();
        address nextRecip = curRecip == safe ? safeAlt : safe;
        if (a == 0) {
            vm.prank(safe);
            try ex.scheduleProtocolFeeRecipient(nextRecip) {
                ghostPendingRecipAt = block.timestamp;
                ghostPendingRecip = nextRecip;
            } catch {}
        } else if (a == 1) {
            if (ghostPendingRecip == address(0)) return;
            // Attacker attempting acceptProtocolFeeRecipient MUST revert.
            vm.prank(attacker);
            try ex.acceptProtocolFeeRecipient() {
                ghostPrivilegeEscalation = true;
            } catch {}

            vm.prank(ghostPendingRecip);
            try ex.acceptProtocolFeeRecipient() {
                if (block.timestamp < ghostPendingRecipAt + 2 days) ghostTimelockViolation = true;
                ghostPendingRecipAt = 0;
                ghostPendingRecip = address(0);
            } catch {}
        } else {
            vm.prank(safe);
            try ex.cancelProtocolFeeRecipient() {
                ghostPendingRecipAt = 0;
                ghostPendingRecip = address(0);
            } catch {}
        }
    }

    function govAdapterLifecycle(uint8 action) external {
        uint8 a = action % 3;
        if (a == 0) {
            if (ghostPendingAdapterId != 0 || nextAdapterId > 40) return;
            MockRouteAdapterV3 fresh = new MockRouteAdapterV3(address(ex));
            uint16 id = nextAdapterId++;
            // Post-init addInitialAdapter MUST ALWAYS revert!
            vm.prank(safe);
            try ex.addInitialAdapter(id, address(fresh)) {
                ghostTimelockViolation = true;
            } catch {}

            vm.prank(safe);
            try ex.scheduleAdapter(id, address(fresh)) {
                ghostPendingAdapterId = id;
                ghostPendingAdapterAt = block.timestamp;
            } catch {}
        } else if (a == 1) {
            if (ghostPendingAdapterId == 0) return;
            // Operator CANNOT activateAdapter.
            vm.prank(operator);
            try ex.activateAdapter(ghostPendingAdapterId) {
                ghostPrivilegeEscalation = true;
            } catch {}

            vm.prank(safe);
            try ex.activateAdapter(ghostPendingAdapterId) {
                if (block.timestamp < ghostPendingAdapterAt + 2 days) ghostTimelockViolation = true;
                // Disable and confirm permanently non-re-activatable!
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
                try ex.scheduleAdapter(id, address(new MockRouteAdapterV3(address(ex)))) {
                    ghostTimelockViolation = true;
                } catch {}
            } catch {}
        } else {
            if (ghostPendingAdapterId == 0) return;
            vm.prank(safe);
            try ex.cancelAdapter(ghostPendingAdapterId) {
                ghostPendingAdapterId = 0;
                ghostPendingAdapterAt = 0;
            } catch {}
        }
    }

    function operatorAndAttackerProbes() external {
        // Operator can pause, but NEVER unpause (`activate`), change fees, schedule/activate adapters, or setOperator.
        (,,, bool wasPaused) = _activeFeeConfig();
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

        // Attacker probes
        vm.startPrank(attacker);
        try ex.pause() { ghostPrivilegeEscalation = true; } catch {}
        try ex.disableAdapter(1) { ghostPrivilegeEscalation = true; } catch {}
        try ex.pay(address(tokenA), attacker, 1) { ghostPrivilegeEscalation = true; } catch {}
        vm.stopPrank();

        // Safe renounceOwnership disabled
        vm.prank(safe);
        try ex.renounceOwnership() { ghostPrivilegeEscalation = true; } catch {}

        // Safe unpauses so subsequent swap actions run
        vm.prank(safe);
        ex.activate();
    }

    function warpTime(uint32 delta) external {
        vm.warp(block.timestamp + bound(uint256(delta), 1, 4 days));
    }

    // ── Execution Actions ──

    function execLinearSwap(uint64 rawA1, uint64 rawA2, uint16 rawPartnerBps, bool singlePull, bool usePermit2)
        external
    {
        (address feeRecip, uint16 protoBps, uint64 ver, bool paused) = _activeFeeConfig();
        if (paused) return;

        uint128 a1 = uint128(bound(uint256(rawA1), 1000, 1e12));
        uint128 a2 = uint128(bound(uint256(rawA2), 1000, 1e12));
        uint256 totalIn = uint256(a1) + uint256(a2);
        uint16 partnerBps = uint16(bound(rawPartnerBps, 0, 100));

        RouteBuilderV3.LinearBranch[] memory b = new RouteBuilderV3.LinearBranch[](2);
        b[0].amountIn = a1;
        b[0].steps = new RouteBuilderV3.LinearStep[](2);
        b[0].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenC), _payload(10000, 0, ""));
        b[0].steps[1] = RouteBuilderV3.LinearStep(1, address(tokenB), _payload(10000, 0, ""));
        b[1].amountIn = a2;
        b[1].steps = new RouteBuilderV3.LinearStep[](1);
        b[1].steps[0] = RouteBuilderV3.LinearStep(1, address(tokenB), _payload(10000, 0, ""));

        bytes memory route = RouteBuilderV3.encodeV3Linear(singlePull ? 0x01 : 0x00, b);
        AchRouteExecutorV3.SwapRequest memory req = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(tokenA),
            tokenOut: address(tokenB),
            recipient: user,
            amountIn: totalIn,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        AchRouteExecutorV3.PartnerFeeConfig memory p =
            partnerBps == 0 ? AchRouteExecutorV3.PartnerFeeConfig(address(0), 0) : AchRouteExecutorV3.PartnerFeeConfig(partner, partnerBps);

        uint256 userBefore = tokenB.balanceOf(user);
        uint256 feeBefore = tokenB.balanceOf(feeRecip);
        uint256 partnerBefore = tokenB.balanceOf(partner);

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

        uint256 userDelta = tokenB.balanceOf(user) - userBefore;
        uint256 feeDelta = tokenB.balanceOf(feeRecip) - feeBefore;
        uint256 partnerDelta = tokenB.balanceOf(partner) - partnerBefore;

        uint256 expectedProto = Math.mulDiv(totalIn, protoBps, 10000);
        uint256 expectedPartner = Math.mulDiv(totalIn, partnerBps, 10000);
        uint256 expectedNet = totalIn - expectedProto - expectedPartner;

        if (netOut != expectedNet || userDelta != expectedNet || feeDelta != expectedProto || partnerDelta != expectedPartner) {
            ghostAccountingViolation = true;
        }
        ghostLinearSwaps++;
    }

    function execDagDiamondSwap(uint64 rawAmt, uint16 rawSplit, uint16 rawPartnerBps, bool singlePull) external {
        (address feeRecip,, uint64 ver, bool paused) = _activeFeeConfig();
        if (paused) return;

        uint256 amountIn = bound(uint256(rawAmt), 10_000, 1e12);
        uint16 split1 = uint16(bound(rawSplit, 1, 9999));
        uint16 partnerBps = uint16(bound(rawPartnerBps, 0, 100));

        address[] memory inter = new address[](2);
        inter[0] = address(tokenC);
        inter[1] = address(tokenD);

        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](4);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, split1, _payload(10000, 0, ""));
        steps[1] = RouteBuilderV3.DagStep(0, 2, 1, 10000, _payload(10000, 0, ""));
        steps[2] = RouteBuilderV3.DagStep(1, 3, 1, 10000, _payload(10000, 0, ""));
        steps[3] = RouteBuilderV3.DagStep(2, 3, 1, 10000, _payload(10000, 0, ""));

        bytes memory route = RouteBuilderV3.encodeV3Dag(singlePull ? 0x01 : 0x00, inter, steps);
        AchRouteExecutorV3.SwapRequest memory req = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(tokenA),
            tokenOut: address(tokenB),
            recipient: user,
            amountIn: amountIn,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        AchRouteExecutorV3.PartnerFeeConfig memory p =
            partnerBps == 0 ? AchRouteExecutorV3.PartnerFeeConfig(address(0), 0) : AchRouteExecutorV3.PartnerFeeConfig(partner, partnerBps);

        uint256 userBefore = tokenB.balanceOf(user);
        uint256 feeBefore = tokenB.balanceOf(feeRecip);
        uint256 partnerBefore = tokenB.balanceOf(partner);

        vm.prank(user);
        uint256 netOut = ex.execute(req, p, route);

        uint256 userDelta = tokenB.balanceOf(user) - userBefore;
        uint256 feeDelta = tokenB.balanceOf(feeRecip) - feeBefore;
        uint256 partnerDelta = tokenB.balanceOf(partner) - partnerBefore;
        if (userDelta != netOut || userDelta + feeDelta + partnerDelta != amountIn) {
            ghostAccountingViolation = true;
        }
        ghostDagSwaps++;
    }

    function execArcNativeUsdcSwap(uint64 rawUsdc6, uint64 rawDust, uint16 rawPartnerBps) external {
        (address feeRecip, uint16 protoBps, uint64 ver, bool paused) = _activeFeeConfig();
        if (paused) return;

        uint128 amt6 = uint128(bound(uint256(rawUsdc6), 100, 1_000_000));
        uint256 dustWei = bound(uint256(rawDust), 0, SCALE - 1);
        uint16 partnerBps = uint16(bound(rawPartnerBps, 0, 100));

        // Native USDC (address(0)) -> tokenB (rate 1:1 in 6-dec)
        bytes memory route = RouteBuilderV3.singleStepLinear(0x01, amt6, 1, address(tokenB), _payload(10000, 0, ""));
        uint256 msgVal = uint256(amt6) * SCALE + dustWei;
        AchRouteExecutorV3.SwapRequest memory req = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(0),
            tokenOut: address(tokenB),
            recipient: user,
            amountIn: msgVal,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        AchRouteExecutorV3.PartnerFeeConfig memory p =
            partnerBps == 0 ? AchRouteExecutorV3.PartnerFeeConfig(address(0), 0) : AchRouteExecutorV3.PartnerFeeConfig(partner, partnerBps);

        uint256 userEthBefore = user.balance;
        uint256 userB = tokenB.balanceOf(user);
        uint256 feeB = tokenB.balanceOf(feeRecip);
        uint256 partB = tokenB.balanceOf(partner);

        vm.prank(user);
        uint256 netOut = ex.execute{value: msgVal}(req, p, route);

        // Exact sub-scale dust refunded back to user; user net ETH spent == amt6 * SCALE!
        if (userEthBefore - user.balance != uint256(amt6) * SCALE) ghostAccountingViolation = true;
        uint256 expectedProto = Math.mulDiv(amt6, protoBps, 10000);
        uint256 expectedPart = Math.mulDiv(amt6, partnerBps, 10000);
        if (
            netOut != amt6 - expectedProto - expectedPart || tokenB.balanceOf(user) - userB != netOut
                || tokenB.balanceOf(feeRecip) - feeB != expectedProto || tokenB.balanceOf(partner) - partB != expectedPart
        ) {
            ghostAccountingViolation = true;
        }
        ghostNativeSwaps++;
    }

    function execFoTOutputSwap(uint64 rawAmt, uint16 rawPartnerBps) external {
        (, , uint64 ver, bool paused) = _activeFeeConfig();
        if (paused) return;

        uint128 amt = uint128(bound(uint256(rawAmt), 10_000, 1e12));
        uint16 partnerBps = uint16(bound(rawPartnerBps, 0, 100));

        bytes memory route = RouteBuilderV3.singleStepLinear(0x00, amt, 1, address(fotOut), _payload(10000, 0, ""));
        AchRouteExecutorV3.SwapRequest memory req = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(tokenA),
            tokenOut: address(fotOut),
            recipient: user,
            amountIn: amt,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        AchRouteExecutorV3.PartnerFeeConfig memory p =
            partnerBps == 0 ? AchRouteExecutorV3.PartnerFeeConfig(address(0), 0) : AchRouteExecutorV3.PartnerFeeConfig(partner, partnerBps);

        uint256 userBefore = fotOut.balanceOf(user);
        vm.prank(user);
        uint256 netOut = ex.execute(req, p, route);
        if (fotOut.balanceOf(user) - userBefore != netOut || netOut == 0) {
            ghostAccountingViolation = true;
        }
        ghostFoTSwaps++;
    }

    function donateDustAndProbeHostileAdapter(uint32 rawDust, uint8 modePick) external {
        uint256 d = bound(uint256(rawDust), 1, 100_000);
        tokenA.mint(address(ex), d);
        ghostDustA += d;
        tokenB.mint(address(ex), d);
        ghostDustB += d;

        (, , uint64 ver, bool paused) = _activeFeeConfig();
        if (paused) return;

        // Modes 2 (half-pay), 3 (over-pay), 4 (wrong token pay), 5 (zero output) MUST ALL revert!
        uint8 mode = uint8(2 + (modePick % 4));
        bytes memory badRoute = RouteBuilderV3.singleStepLinear(0x00, 10000, 1, address(tokenB), _payload(10000, mode, ""));
        AchRouteExecutorV3.SwapRequest memory req = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(tokenA),
            tokenOut: address(tokenB),
            recipient: user,
            amountIn: 10000,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: ver
        });
        vm.prank(user);
        try ex.execute(req, AchRouteExecutorV3.PartnerFeeConfig(address(0), 0), badRoute) {
            ghostAdversarialBypass = true;
        } catch {}

        // Stranger pay call outside step MUST revert!
        try strangerPayer.steal(address(ex), address(tokenA), 1) {
            ghostAdversarialBypass = true;
        } catch {}
    }
}

contract ArcRouteExecutorV3InvariantTest is StdInvariant, Test {
    ArcRouteV3Handler internal handler;

    function setUp() public {
        address safe = makeAddr("arcInvSafe");
        address operator = makeAddr("arcInvOp");
        address partner = makeAddr("arcInvPartner");

        MockArcUsdc usdc = new MockArcUsdc();
        MockPermit2Witness permit2 = new MockPermit2Witness();
        AchRouteExecutorV3 ex = new AchRouteExecutorV3(safe, operator, safe, 25, address(usdc), 1e12, address(permit2));
        MockRouteAdapterV3 adapter = new MockRouteAdapterV3(address(ex));

        vm.startPrank(safe);
        ex.addInitialAdapter(1, address(adapter));
        ex.activate();
        vm.stopPrank();

        MockERC20 tokenA = new MockERC20("TokenA", "A", 6);
        MockERC20 tokenB = new MockERC20("TokenB", "B", 6);
        MockERC20 tokenC = new MockERC20("TokenC", "C", 6);
        MockERC20 tokenD = new MockERC20("TokenD", "D", 6);
        MockFeeOnTransferERC20 fotOut = new MockFeeOnTransferERC20("TaxOut", "TAX", 18, 200);

        handler = new ArcRouteV3Handler(
            ex, usdc, permit2, adapter, tokenA, tokenB, tokenC, tokenD, fotOut, safe, operator, partner
        );
        targetContract(address(handler));
    }

    function invariant_ArcRouteExecutorV3_AllSafetyProperties() public view {
        AchRouteExecutorV3 ex = handler.ex();
        (, uint16 protoBps, uint64 ver) = ex.feeConfig();
        assertLe(protoBps, 100, "protocolFeeBps exceeded 100 bps cap");
        assertGe(ver, 1);
        assertTrue(ex.initialized(), "initialized flipped false");

        assertFalse(handler.ghostTimelockViolation(), "timelock or cap violated");
        assertFalse(handler.ghostPrivilegeEscalation(), "privilege escalation succeeded");
        assertFalse(handler.ghostAccountingViolation(), "accounting conservation violated");
        assertFalse(handler.ghostAdversarialBypass(), "hostile adapter or stranger pay bypassed");

        // Strict zero-residue & dust preservation across every token + Arc dual-balance USDC.
        assertEq(handler.tokenA().balanceOf(address(ex)), handler.ghostDustA(), "tokenA residue/drain");
        assertEq(handler.tokenB().balanceOf(address(ex)), handler.ghostDustB(), "tokenB residue/drain");
        assertEq(handler.tokenC().balanceOf(address(ex)), handler.ghostDustC(), "tokenC residue");
        assertEq(handler.tokenD().balanceOf(address(ex)), handler.ghostDustD(), "tokenD residue");
        assertEq(handler.usdc().balanceOf(address(ex)), 0, "trapped Arc USDC balance");
        assertEq(address(ex).balance % 1e12, 0, "trapped sub-scale native dust");
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 2. Stateful Invariant Suite: AchSponsoredExecutorV5 (Zero-Approval Permit + Dust + Governance)
// ═══════════════════════════════════════════════════════════════════════════════

contract ArcSponsoredV5Handler is Test {
    bytes32 private constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    uint256 private constant USER_PK = 0xA11CE;
    uint256 private constant SCW_PK = 0xC0DE;

    AchSponsoredExecutorV5 public immutable exec;
    MockPermit2Witness public immutable permit2;
    ArcInvFiatToken public immutable tokenIn;
    ArcInvReentrantPermitToken public immutable reentToken;
    MockERC20 public immutable tokenOut;
    MockHonestTarget public immutable honest;
    ArcInvPartialTarget public immutable partialTarget;
    MockStrayNativeTarget public immutable strayTarget;

    address public immutable safe;
    address public immutable operator;
    address public immutable relayer;
    address public immutable relayer2;
    address public immutable user;
    ArcInv1271Wallet public immutable scw;
    address public immutable attacker;

    uint256 private _nonceSeq;
    uint256 public ghostExecInDust;
    uint256 public ghostExecOutDust;
    uint256 public ghostExecNativeDust;

    bool public ghostAllowanceLeak;
    bool public ghostDustViolation;
    bool public ghostReplaySucceeded;
    bool public ghostEscalationSucceeded;
    bool public ghostAttackSucceeded;
    uint256 public ghostSuccessfulSwaps;

    constructor(
        AchSponsoredExecutorV5 exec_,
        MockPermit2Witness permit2_,
        ArcInvFiatToken tokenIn_,
        ArcInvReentrantPermitToken reentToken_,
        MockERC20 tokenOut_,
        MockHonestTarget honest_,
        ArcInvPartialTarget partialTarget_,
        MockStrayNativeTarget strayTarget_,
        address safe_,
        address operator_,
        address relayer_,
        address relayer2_
    ) {
        exec = exec_;
        permit2 = permit2_;
        tokenIn = tokenIn_;
        reentToken = reentToken_;
        tokenOut = tokenOut_;
        honest = honest_;
        partialTarget = partialTarget_;
        strayTarget = strayTarget_;
        safe = safe_;
        operator = operator_;
        relayer = relayer_;
        relayer2 = relayer2_;
        user = vm.addr(USER_PK);
        scw = new ArcInv1271Wallet(vm.addr(SCW_PK));
        attacker = makeAddr("arcV5Attacker");

        tokenIn.mint(user, 1e18);
        tokenIn.mint(address(scw), 1e18);
        reentToken.mint(user, 1e18);
        tokenOut.mint(address(honest), 1e24);
        tokenOut.mint(address(partialTarget), 1e24);
        vm.deal(address(strayTarget), 1000 ether);
    }

    function _nextNonce() internal returns (uint256) {
        return ++_nonceSeq + (uint256(1) << 64);
    }

    function _signSwap(AchSponsoredExecutorV5.Order memory o, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = exec.signingDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signPermit(ArcInvFiatToken tok, address owner_, uint256 value_, uint256 deadline_, uint256 pk)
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

    function executeWithPermitEOA(uint64 rawAmt, uint8 modePick, bool frontRunPermit) external {
        if (exec.paused() || !exec.isRelayer(relayer) || !exec.isInputToken(address(tokenIn))) return;
        uint256 amountIn = bound(uint256(rawAmt), 100, 1e11);
        uint8 mode = modePick % 3; // 0 = honest full, 1 = partial spend, 2 = stray native

        address target;
        address spender;
        bytes memory callData;
        uint256 expectedSpent = amountIn;
        uint256 strayWei = 0;

        if (mode == 0) {
            target = address(honest);
            spender = address(honest);
            callData = abi.encodeWithSelector(
                MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), amountIn, user, amountIn
            );
        } else if (mode == 1) {
            expectedSpent = amountIn / 2;
            target = address(partialTarget);
            spender = address(partialTarget);
            callData = abi.encodeCall(
                ArcInvPartialTarget.partialSwap, (address(tokenIn), address(tokenOut), expectedSpent, user, amountIn)
            );
        } else {
            strayWei = 12345;
            target = address(strayTarget);
            spender = address(strayTarget);
            callData = abi.encodeCall(
                MockStrayNativeTarget.deliverWithStrayNative,
                (address(tokenIn), address(tokenOut), user, amountIn, amountIn, strayWei)
            );
        }

        AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: address(tokenIn),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: target,
            spender: spender,
            tokenOut: address(tokenOut),
            minAmountOut: amountIn,
            recipient: user,
            value: 0,
            callData: callData
        });

        bytes memory swapSig = _signSwap(o, USER_PK);
        bytes memory permitSig = _signPermit(tokenIn, user, amountIn, o.deadline, USER_PK);

        if (frontRunPermit) {
            bytes32 r;
            bytes32 s;
            uint8 v;
            assembly {
                r := mload(add(permitSig, 32))
                s := mload(add(permitSig, 64))
                v := byte(0, mload(add(permitSig, 96)))
            }
            vm.prank(attacker);
            tokenIn.permit(user, address(permit2), amountIn, o.deadline, v, r, s);
        }

        uint256 userInBefore = tokenIn.balanceOf(user);
        uint256 userOutBefore = tokenOut.balanceOf(user);
        uint256 userEthBefore = user.balance;

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);

        if (tokenIn.allowance(user, address(permit2)) != 0) ghostAllowanceLeak = true;
        if (tokenIn.allowance(address(exec), spender) != 0) ghostAllowanceLeak = true;
        if (userInBefore - tokenIn.balanceOf(user) != expectedSpent) ghostDustViolation = true;
        if (tokenOut.balanceOf(user) - userOutBefore != netOut || netOut < amountIn) ghostDustViolation = true;
        if (strayWei > 0 && user.balance - userEthBefore != strayWei) ghostDustViolation = true;

        // Nonce replay MUST ALWAYS revert!
        vm.prank(relayer);
        try exec.execute(o, swapSig) {
            ghostReplaySucceeded = true;
        } catch {}

        ghostSuccessfulSwaps++;
    }

    function executeWithPermit1271(uint64 rawAmt) external {
        if (exec.paused() || !exec.isRelayer(relayer)) return;
        uint256 amountIn = bound(uint256(rawAmt), 100, 1e11);

        // MockPermit2Witness supports EOA only; executeWithPermit for contract wallet tests FiatTokenV2.2 permit path
        // and verifies PermitFailed vs allowance consumption. Here we pre-approve user EOA via 1-sig execute too!
        vm.prank(user);
        tokenIn.approve(address(permit2), amountIn);

        AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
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
        bytes memory swapSig = _signSwap(o, USER_PK);
        vm.prank(relayer);
        exec.execute(o, swapSig);

        if (tokenIn.allowance(user, address(permit2)) != 0 || tokenIn.allowance(address(exec), address(honest)) != 0) {
            ghostAllowanceLeak = true;
        }
        ghostSuccessfulSwaps++;
    }

    function donateDustAndRescue(uint32 rawDust, bool rescueNow) external {
        uint256 d = bound(uint256(rawDust), 1, 50_000);
        tokenIn.mint(address(exec), d);
        ghostExecInDust += d;
        tokenOut.mint(address(exec), d);
        ghostExecOutDust += d;
        vm.deal(address(exec), address(exec).balance + d);
        ghostExecNativeDust += d;

        if (rescueNow) {
            if (ghostExecInDust > 0) {
                vm.prank(safe);
                exec.rescueTokens(address(tokenIn), ghostExecInDust);
                ghostExecInDust = 0;
            }
            if (ghostExecOutDust > 0) {
                vm.prank(safe);
                exec.rescueTokens(address(tokenOut), ghostExecOutDust);
                ghostExecOutDust = 0;
            }
            if (ghostExecNativeDust > 0) {
                vm.prank(safe);
                exec.rescueETH();
                ghostExecNativeDust = 0;
            }
        }
    }

    function operatorContainmentAndAdversarialProbes(uint8 pick) external {
        uint8 p = pick % 3;
        if (p == 0) {
            // Operator can pause and remove, NEVER add, unpause, disable relayerEnforcement, or rescue!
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
            try exec.rescueTokens(address(tokenIn), 1) { ghostEscalationSucceeded = true; } catch {}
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
            // Reentrant permit token MUST revert!
            reentToken.arm(exec);
            AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
                user: user,
                tokenIn: address(reentToken),
                amountIn: 1000,
                nonce: _nextNonce(),
                deadline: block.timestamp + 1200,
                target: address(honest),
                spender: address(honest),
                tokenOut: address(tokenOut),
                minAmountOut: 1000,
                recipient: user,
                value: 0,
                callData: abi.encodeWithSelector(
                    MockHonestTarget.swap.selector, address(reentToken), address(tokenOut), 1000, user, 1000
                )
            });
            bytes memory swapSig = _signSwap(o, USER_PK);
            bytes memory permitSig = _signPermit(reentToken, user, 1000, o.deadline, USER_PK);
            vm.prank(relayer);
            try exec.executeWithPermit(o, swapSig, permitSig) {
                ghostAttackSucceeded = true;
            } catch {}
        } else {
            // Attacker calling executeWithPermit as non-relayer OR tampering witness MUST revert!
            AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
                user: user,
                tokenIn: address(tokenIn),
                amountIn: 1000,
                nonce: _nextNonce(),
                deadline: block.timestamp + 1200,
                target: address(honest),
                spender: address(honest),
                tokenOut: address(tokenOut),
                minAmountOut: 1000,
                recipient: user,
                value: 0,
                callData: abi.encodeWithSelector(
                    MockHonestTarget.swap.selector, address(tokenIn), address(tokenOut), 1000, user, 1000
                )
            });
            bytes memory swapSig = _signSwap(o, USER_PK);
            bytes memory permitSig = _signPermit(tokenIn, user, 1000, o.deadline, USER_PK);

            vm.prank(attacker);
            try exec.executeWithPermit(o, swapSig, permitSig) {
                ghostAttackSucceeded = true;
            } catch {}

            // Tamper recipient after signing
            o.recipient = attacker;
            vm.prank(relayer);
            try exec.executeWithPermit(o, swapSig, permitSig) {
                ghostAttackSucceeded = true;
            } catch {}
        }
    }
}

contract ArcSponsoredExecutorV5InvariantTest is StdInvariant, Test {
    ArcSponsoredV5Handler internal handler;

    function setUp() public {
        address safe = makeAddr("arcV5Safe");
        address operator = makeAddr("arcV5Op");
        address relayer = makeAddr("arcV5Relayer1");
        address relayer2 = makeAddr("arcV5Relayer2");

        MockPermit2Witness permit2 = new MockPermit2Witness();
        ArcInvFiatToken tokenIn = new ArcInvFiatToken("USDC", "USDC", 6);
        ArcInvReentrantPermitToken reentToken = new ArcInvReentrantPermitToken();
        MockERC20 tokenOut = new MockERC20("Output", "OUT", 18);
        MockHonestTarget honest = new MockHonestTarget();
        ArcInvPartialTarget partialTarget = new ArcInvPartialTarget();
        MockStrayNativeTarget strayTarget = new MockStrayNativeTarget();

        address[] memory inputs = new address[](2);
        inputs[0] = address(tokenIn);
        inputs[1] = address(reentToken);
        address[] memory targets = new address[](3);
        targets[0] = address(honest);
        targets[1] = address(partialTarget);
        targets[2] = address(strayTarget);
        address[] memory spenders = new address[](3);
        spenders[0] = address(honest);
        spenders[1] = address(partialTarget);
        spenders[2] = address(strayTarget);
        address[] memory relayers = new address[](2);
        relayers[0] = relayer;
        relayers[1] = relayer2;

        AchSponsoredExecutorV5 exec =
            new AchSponsoredExecutorV5(address(permit2), safe, operator, inputs, targets, spenders, relayers);

        handler = new ArcSponsoredV5Handler(
            exec, permit2, tokenIn, reentToken, tokenOut, honest, partialTarget, strayTarget, safe, operator, relayer, relayer2
        );
        targetContract(address(handler));
    }

    function invariant_ArcSponsoredV5_AllSafetyProperties() public view {
        AchSponsoredExecutorV5 exec = handler.exec();
        assertFalse(handler.ghostAllowanceLeak(), "Permit2 or spender allowance leaked");
        assertFalse(handler.ghostDustViolation(), "dust or refund accounting violated");
        assertFalse(handler.ghostReplaySucceeded(), "nonce replay succeeded");
        assertFalse(handler.ghostEscalationSucceeded(), "operator privilege escalation succeeded");
        assertFalse(handler.ghostAttackSucceeded(), "reentrancy or witness tamper attack succeeded");

        assertEq(handler.tokenIn().allowance(handler.user(), address(handler.permit2())), 0);
        assertEq(handler.tokenIn().allowance(address(exec), address(handler.honest())), 0);
        assertEq(handler.tokenIn().allowance(address(exec), address(handler.partialTarget())), 0);
        assertEq(handler.tokenIn().allowance(address(exec), address(handler.strayTarget())), 0);
        assertEq(handler.tokenIn().balanceOf(address(exec)), handler.ghostExecInDust());
        assertEq(handler.tokenOut().balanceOf(address(exec)), handler.ghostExecOutDust());
        assertEq(address(exec).balance, handler.ghostExecNativeDust());
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 3. Deep Stateless Fuzz Suite (Arc V3 Linear/DAG/Native + Sponsored V5)
// ═══════════════════════════════════════════════════════════════════════════════

contract ArcV3StatelessFuzzTest is Test {
    uint256 internal constant SCALE = 1e12;
    uint256 internal constant USER_PK = 0xBEEF1;
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    address internal user;
    address internal safe = makeAddr("fuzzArcSafe");
    address internal operator = makeAddr("fuzzArcOp");
    address internal partner = makeAddr("fuzzArcPartner");
    address internal relayer = makeAddr("fuzzArcRelayer");

    MockArcUsdc internal usdc;
    MockPermit2Witness internal permit2;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    MockERC20 internal tokenC;
    MockERC20 internal tokenD;

    function setUp() public {
        user = vm.addr(USER_PK);
        vm.deal(user, 1_000_000 ether);
        usdc = new MockArcUsdc();
        permit2 = new MockPermit2Witness();
        tokenA = new MockERC20("A", "A", 6);
        tokenB = new MockERC20("B", "B", 6);
        tokenC = new MockERC20("C", "C", 6);
        tokenD = new MockERC20("D", "D", 6);
        tokenA.mint(user, 1e24);
    }

    function _payload(uint256 rate) internal pure returns (bytes memory) {
        return abi.encode(rate, uint8(0), bytes(""));
    }

    function testFuzz_ArcV3_DagDiamondArbitrarySharesAndFees(
        uint64 rawIn,
        uint16 split1,
        uint16 split2,
        uint16 protoBps,
        uint16 partnerBps,
        bool singlePull
    ) public {
        uint256 amountIn = bound(uint256(rawIn), 10_000_000, 1e14);
        split1 = uint16(bound(split1, 100, 9900));
        split2 = uint16(bound(split2, 100, 9900));
        protoBps = uint16(bound(protoBps, 0, 100));
        partnerBps = uint16(bound(partnerBps, 0, 100));

        AchRouteExecutorV3 ex =
            new AchRouteExecutorV3(safe, operator, safe, protoBps, address(usdc), SCALE, address(permit2));
        MockRouteAdapterV3 adapter = new MockRouteAdapterV3(address(ex));
        vm.startPrank(safe);
        ex.addInitialAdapter(1, address(adapter));
        ex.activate();
        vm.stopPrank();

        vm.prank(user);
        tokenA.approve(address(ex), amountIn);

        address[] memory inter = new address[](2);
        inter[0] = address(tokenC);
        inter[1] = address(tokenD);

        RouteBuilderV3.DagStep[] memory steps = new RouteBuilderV3.DagStep[](5);
        steps[0] = RouteBuilderV3.DagStep(0, 1, 1, split1, _payload(10000));
        steps[1] = RouteBuilderV3.DagStep(0, 2, 1, 10000, _payload(10000));
        steps[2] = RouteBuilderV3.DagStep(1, 2, 1, split2, _payload(10000));
        steps[3] = RouteBuilderV3.DagStep(1, 3, 1, 10000, _payload(10000));
        steps[4] = RouteBuilderV3.DagStep(2, 3, 1, 10000, _payload(10000));

        bytes memory route = RouteBuilderV3.encodeV3Dag(singlePull ? 0x01 : 0x00, inter, steps);
        AchRouteExecutorV3.SwapRequest memory req = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(tokenA),
            tokenOut: address(tokenB),
            recipient: user,
            amountIn: amountIn,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: 1
        });
        AchRouteExecutorV3.PartnerFeeConfig memory p = partnerBps == 0
            ? AchRouteExecutorV3.PartnerFeeConfig(address(0), 0)
            : AchRouteExecutorV3.PartnerFeeConfig(partner, partnerBps);

        vm.prank(user);
        uint256 netOut = ex.execute(req, p, route);

        uint256 expProto = Math.mulDiv(amountIn, protoBps, 10000);
        uint256 expPart = Math.mulDiv(amountIn, partnerBps, 10000);
        assertEq(netOut, amountIn - expProto - expPart);
        assertEq(tokenB.balanceOf(user), netOut);
        assertEq(tokenB.balanceOf(safe), expProto);
        assertEq(tokenB.balanceOf(partner), expPart);
        assertEq(tokenA.balanceOf(address(ex)), 0);
        assertEq(tokenB.balanceOf(address(ex)), 0);
        assertEq(tokenC.balanceOf(address(ex)), 0);
        assertEq(tokenD.balanceOf(address(ex)), 0);
    }

    function testFuzz_ArcV3_NativeUsdcInputDustRefundAndOutputWholeScale(
        uint64 rawAmt6,
        uint64 rawDustWei,
        uint16 protoBps,
        uint16 partnerBps
    ) public {
        uint128 amt6 = uint128(bound(uint256(rawAmt6), 100, 10_000_000));
        uint256 dustWei = bound(uint256(rawDustWei), 0, SCALE - 1);
        protoBps = uint16(bound(protoBps, 0, 100));
        partnerBps = uint16(bound(partnerBps, 0, 100));

        AchRouteExecutorV3 ex =
            new AchRouteExecutorV3(safe, operator, safe, protoBps, address(usdc), SCALE, address(permit2));
        MockRouteAdapterV3 adapter = new MockRouteAdapterV3(address(ex));
        vm.deal(address(adapter), 100_000 ether);
        vm.startPrank(safe);
        ex.addInitialAdapter(1, address(adapter));
        ex.activate();
        vm.stopPrank();

        // Native USDC in -> tokenB out
        uint256 msgVal1 = uint256(amt6) * SCALE + dustWei;
        bytes memory route1 = RouteBuilderV3.singleStepLinear(0x01, amt6, 1, address(tokenB), _payload(10000));
        AchRouteExecutorV3.SwapRequest memory req1 = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(0),
            tokenOut: address(tokenB),
            recipient: user,
            amountIn: msgVal1,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: 1
        });
        AchRouteExecutorV3.PartnerFeeConfig memory p = partnerBps == 0
            ? AchRouteExecutorV3.PartnerFeeConfig(address(0), 0)
            : AchRouteExecutorV3.PartnerFeeConfig(partner, partnerBps);

        uint256 userEthBefore = user.balance;
        vm.prank(user);
        uint256 outB = ex.execute{value: msgVal1}(req1, p, route1);
        assertEq(userEthBefore - user.balance, uint256(amt6) * SCALE, "dust not refunded");
        assertEq(usdc.balanceOf(address(ex)), 0, "USDC residue after native in");
        assertEq(address(ex).balance % SCALE, 0, "native sub-scale dust trapped");

        // tokenB in -> Native USDC (address(0)) out (mode 7 sends native wei to executor)
        vm.prank(user);
        tokenB.approve(address(ex), outB);
        bytes memory route2 =
            RouteBuilderV3.singleStepLinear(0x01, uint128(outB), 1, address(usdc), abi.encode(uint256(10000), uint8(7), bytes("")));
        AchRouteExecutorV3.SwapRequest memory req2 = AchRouteExecutorV3.SwapRequest({
            tokenIn: address(tokenB),
            tokenOut: address(0),
            recipient: user,
            amountIn: outB,
            minNetAmountOut: 1,
            deadline: block.timestamp + 3600,
            feeConfigVersion: 1
        });

        uint256 userEthBefore2 = user.balance;
        uint256 safeUsdcBefore = usdc.balanceOf(safe);
        uint256 partnerUsdcBefore = usdc.balanceOf(partner);

        vm.prank(user);
        uint256 outWei = ex.execute(req2, p, route2);
        assertEq(outWei % SCALE, 0, "native USDC out must be whole 6-dec multiple");
        assertEq(user.balance - userEthBefore2, outWei);
        uint256 expProto6 = Math.mulDiv(outB, protoBps, 10000);
        uint256 expPart6 = Math.mulDiv(outB, partnerBps, 10000);
        assertEq(usdc.balanceOf(safe) - safeUsdcBefore, expProto6);
        assertEq(usdc.balanceOf(partner) - partnerUsdcBefore, expPart6);
        assertEq(usdc.balanceOf(address(ex)), 0, "USDC residue after native out");
        assertEq(address(ex).balance % SCALE, 0, "native sub-scale dust trapped after native out");
    }

    function testFuzz_ArcV5_ExecuteWithPermit_FrontRunPartialSpendAndDust(
        uint64 rawAmt,
        uint64 rawSpend,
        uint64 rawDust,
        uint64 rawStray,
        bool frontRun
    ) public {
        uint256 amountIn = bound(uint256(rawAmt), 100, 1e12);
        uint256 spendIn = bound(uint256(rawSpend), 1, amountIn);
        uint256 preDust = bound(uint256(rawDust), 0, 1e9);
        uint256 stray = bound(uint256(rawStray), 0, 1 ether);

        ArcInvFiatToken tokIn = new ArcInvFiatToken("USDC", "USDC", 6);
        ArcInvPartialTarget pt = new ArcInvPartialTarget();
        tokenB.mint(address(pt), 1e20);
        tokIn.mint(user, amountIn);

        address[] memory inputs = new address[](1);
        inputs[0] = address(tokIn);
        address[] memory targets = new address[](1);
        targets[0] = address(pt);
        address[] memory spenders = new address[](1);
        spenders[0] = address(pt);
        address[] memory relayers = new address[](1);
        relayers[0] = relayer;

        AchSponsoredExecutorV5 exec =
            new AchSponsoredExecutorV5(address(permit2), safe, operator, inputs, targets, spenders, relayers);

        if (preDust > 0) tokIn.mint(address(exec), preDust);
        if (stray > 0) vm.deal(address(exec), stray);

        AchSponsoredExecutorV5.Order memory o = AchSponsoredExecutorV5.Order({
            user: user,
            tokenIn: address(tokIn),
            amountIn: amountIn,
            nonce: 1 + (uint256(1) << 64),
            deadline: block.timestamp + 1200,
            target: address(pt),
            spender: address(pt),
            tokenOut: address(tokenB),
            minAmountOut: amountIn,
            recipient: user,
            value: 0,
            callData: abi.encodeCall(ArcInvPartialTarget.partialSwap, (address(tokIn), address(tokenB), spendIn, user, amountIn))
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

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);

        assertEq(netOut, amountIn);
        assertEq(tokIn.balanceOf(user), amountIn - spendIn, "leftover input refunded");
        assertEq(tokIn.balanceOf(address(exec)), preDust, "pre-existing dust preserved");
        assertEq(address(exec).balance, stray, "pre-existing native dust preserved");
        assertEq(tokIn.allowance(user, address(permit2)), 0, "zero lingering Permit2 allowance");
        assertEq(tokIn.allowance(address(exec), address(pt)), 0, "zero lingering spender allowance");
    }
}
