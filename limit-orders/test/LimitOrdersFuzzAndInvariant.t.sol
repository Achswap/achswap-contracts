// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IWETH} from "@1inch/solidity-utils/contracts/interfaces/IWETH.sol";
import {Address} from "@1inch/solidity-utils/contracts/libraries/AddressLib.sol";

import {AchLimitOrderProtocol} from "../src/AchLimitOrderProtocol.sol";
import {AchFeeTakerV2} from "../src/AchFeeTakerV2.sol";
import {AchLimitFiller} from "../src/AchLimitFiller.sol";
import {IOrderMixin} from "../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {TakerTraits} from "../src/vendor/1inch/libraries/TakerTraitsLib.sol";
import {OrderLib} from "../src/vendor/1inch/OrderLib.sol";
import {FeeTaker} from "../src/vendor/1inch/extensions/FeeTaker.sol";
import {LimitOrderTestHelper} from "./helpers/LimitOrderTestHelper.sol";

// ═══════════════════════════════════════════════════════════════════════════════
// Mocks (Isolated to this Fuzz & Invariant Suite)
// ═══════════════════════════════════════════════════════════════════════════════

contract InvMockERC20 is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 dec_) ERC20(n, s) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract InvMockWETH is ERC20, IWETH {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    receive() external payable {
        deposit();
    }

    function deposit() public payable override {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external override {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "ETH transfer failed");
    }
}

contract InvMockFoTERC20 is ERC20 {
    constructor() ERC20("Fee Token", "FOT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 tax = value / 100;
            super._update(from, address(0xdead), tax);
            super._update(from, to, value - tax);
        } else {
            super._update(from, to, value);
        }
    }
}

contract InvMockRouter {
    function swap(IERC20 tokenIn, uint256 pullIn, IERC20 tokenOut, uint256 pushOut, address recipient) external {
        if (pullIn > 0) {
            require(tokenIn.transferFrom(msg.sender, address(this), pullIn), "pull fail");
        }
        if (pushOut > 0) {
            require(tokenOut.transfer(recipient, pushOut), "push fail");
        }
    }

    function reenterFiller(address filler, bytes calldata payload) external {
        (bool ok,) = filler.call(payload);
        require(ok, "reentry reverted");
    }
}

contract InvMock1271Wallet {
    address public immutable signer;
    bytes4 private constant MAGIC = 0x1626ba7e;

    constructor(address signer_) {
        signer = signer_;
    }

    receive() external payable {}

    function approveToken(IERC20 token, address spender, uint256 amount) external {
        token.approve(spender, amount);
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        if (signature.length != 65) return 0xffffffff;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 0x20))
            v := byte(0, calldataload(add(signature.offset, 0x40)))
        }
        return ecrecover(hash, v, r, s) == signer ? MAGIC : bytes4(0xffffffff);
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 1. Stateful Invariant Suite: AchFeeTakerV2 Governance & 48h Timelock State Machine
// ═══════════════════════════════════════════════════════════════════════════════

contract AchFeeTakerV2GovHandler is Test {
    AchFeeTakerV2 public immutable feeTaker;

    address public safe;
    address public altSafe;
    address public proposer;
    address public altProposer;
    address public attacker;

    // Ghost accounting proving every single fee increase was explicitly Safe-approved & waited 48h.
    uint16 public ghostCurrentFee;
    uint64 public ghostLastVersion;
    bool public ghostSafeApprovedPending;
    uint16 public ghostSafeApprovedFee;
    uint256 public ghostSafeApprovedAt;
    bool public ghostTimelockViolation;
    bool public ghostUnauthorizedSucceeded;

    uint256 public ghostRequests;
    uint256 public ghostApprovals;
    uint256 public ghostReleases;
    uint256 public ghostDecreases;
    uint256 public ghostCancels;

    constructor(AchFeeTakerV2 feeTaker_, address safe_, address proposer_) {
        feeTaker = feeTaker_;
        safe = safe_;
        altSafe = makeAddr("altSafe");
        proposer = proposer_;
        altProposer = makeAddr("altProposer");
        attacker = makeAddr("govAttacker");

        ghostCurrentFee = feeTaker.protocolFee1e5();
        ghostLastVersion = feeTaker.feeConfigVersion();
    }

    function _activeOwner() internal view returns (address) {
        return feeTaker.owner();
    }

    function _activeProposer() internal view returns (address) {
        return feeTaker.feeProposer();
    }

    function requestFeeChange(uint16 rawFee, bool asOwner) external {
        // Mix valid [0..500] (85%) with invalid [501..2000] (15%) to fuzz cap rejection too.
        uint16 newFee = rawFee % 20 < 17 ? uint16(bound(rawFee, 0, 500)) : uint16(bound(rawFee, 501, 2000));
        address caller = asOwner ? _activeOwner() : _activeProposer();
        uint16 beforeFee = feeTaker.protocolFee1e5();

        vm.prank(caller);
        try feeTaker.requestFeeChange(newFee) {
            if (newFee > 500 || newFee == beforeFee) {
                ghostUnauthorizedSucceeded = true;
            }
            if (newFee < beforeFee) {
                ghostDecreases++;
                ghostCurrentFee = newFee;
                ghostLastVersion = feeTaker.feeConfigVersion();
            } else {
                ghostRequests++;
            }
            // Both a decrease and a new/overwritten increase request MUST wipe prior Safe approval.
            ghostSafeApprovedPending = false;
            ghostSafeApprovedFee = 0;
            ghostSafeApprovedAt = 0;
        } catch {
            // Expected revert on > 500 or == currentFee.
        }
    }

    function decreaseFee(uint16 rawFee, bool asOwner) external {
        uint16 newFee = uint16(bound(rawFee, 0, 550));
        address caller = asOwner ? _activeOwner() : _activeProposer();
        uint16 beforeFee = feeTaker.protocolFee1e5();

        vm.prank(caller);
        try feeTaker.decreaseFee(newFee) {
            if (newFee >= beforeFee) {
                ghostUnauthorizedSucceeded = true;
            }
            ghostDecreases++;
            ghostCurrentFee = newFee;
            ghostLastVersion = feeTaker.feeConfigVersion();
            ghostSafeApprovedPending = false;
            ghostSafeApprovedFee = 0;
            ghostSafeApprovedAt = 0;
        } catch {}
    }

    function approveFeeIncrease(uint16 mismatchFee, bool useExactPending, bool tryAsProposer) external {
        (,,,, uint16 pendingFee,,,, bool active) = feeTaker.feeConfig();
        uint16 argFee = useExactPending ? pendingFee : uint16(bound(mismatchFee, 0, 600));

        if (tryAsProposer && _activeProposer() != _activeOwner()) {
            vm.prank(_activeProposer());
            try feeTaker.approveFeeIncrease(argFee) {
                // Proposer MUST NEVER be able to approve its own fee increase!
                ghostUnauthorizedSucceeded = true;
            } catch {}
            return;
        }

        vm.prank(_activeOwner());
        try feeTaker.approveFeeIncrease(argFee) {
            if (!active || argFee != pendingFee) {
                ghostTimelockViolation = true;
            }
            ghostApprovals++;
            ghostSafeApprovedPending = true;
            ghostSafeApprovedFee = argFee;
            ghostSafeApprovedAt = block.timestamp;
        } catch {}
    }

    function releaseFeeIncrease(uint8 callerPick) external {
        address caller;
        bool isAttacker = false;
        if (callerPick % 3 == 0) caller = _activeProposer();
        else if (callerPick % 3 == 1) caller = _activeOwner();
        else {
            caller = attacker;
            isAttacker = true;
        }

        uint16 beforeFee = feeTaker.protocolFee1e5();
        uint64 beforeVer = feeTaker.feeConfigVersion();

        vm.prank(caller);
        try feeTaker.releaseFeeIncrease() {
            if (isAttacker) {
                ghostUnauthorizedSucceeded = true;
            }
            uint16 afterFee = feeTaker.protocolFee1e5();
            uint64 afterVer = feeTaker.feeConfigVersion();

            // Verify strict governance invariant: Safe explicitly approved THIS EXACT fee AND >= 48h elapsed!
            if (
                !ghostSafeApprovedPending || afterFee != ghostSafeApprovedFee
                    || block.timestamp < ghostSafeApprovedAt + 48 hours || afterFee <= beforeFee
                    || afterVer != beforeVer + 1
            ) {
                ghostTimelockViolation = true;
            }

            ghostReleases++;
            ghostCurrentFee = afterFee;
            ghostLastVersion = afterVer;
            ghostSafeApprovedPending = false;
            ghostSafeApprovedFee = 0;
            ghostSafeApprovedAt = 0;
        } catch {}
    }

    function cancelFeeIncrease(uint8 callerPick) external {
        address caller;
        bool isAttacker = false;
        if (callerPick % 3 == 0) caller = _activeProposer();
        else if (callerPick % 3 == 1) caller = _activeOwner();
        else {
            caller = attacker;
            isAttacker = true;
        }

        vm.prank(caller);
        try feeTaker.cancelFeeIncrease() {
            if (isAttacker) ghostUnauthorizedSucceeded = true;
            ghostCancels++;
            ghostSafeApprovedPending = false;
            ghostSafeApprovedFee = 0;
            ghostSafeApprovedAt = 0;
        } catch {}
    }

    function rotateProposer(uint8 choice) external {
        address target = choice % 3 == 0 ? proposer : (choice % 3 == 1 ? altProposer : address(0));
        vm.prank(_activeOwner());
        try feeTaker.setFeeProposer(target) {
            if (target == address(0)) ghostUnauthorizedSucceeded = true;
        } catch {}
    }

    function rotateOwnerTwoStep(bool initiate, bool acceptAsAttacker) external {
        address curOwner = _activeOwner();
        address nextOwner = curOwner == safe ? altSafe : safe;
        if (initiate) {
            vm.prank(curOwner);
            feeTaker.transferOwnership(nextOwner);
        } else {
            address pending = feeTaker.pendingOwner();
            if (pending == address(0)) return;
            if (acceptAsAttacker) {
                vm.prank(attacker);
                try feeTaker.acceptOwnership() {
                    ghostUnauthorizedSucceeded = true;
                } catch {}
            } else {
                vm.prank(pending);
                feeTaker.acceptOwnership();
            }
        }
    }

    function attackerProbe(uint16 fee) external {
        vm.startPrank(attacker);
        try feeTaker.requestFeeChange(uint16(bound(fee, 0, 500))) { ghostUnauthorizedSucceeded = true; } catch {}
        try feeTaker.decreaseFee(0) { ghostUnauthorizedSucceeded = true; } catch {}
        try feeTaker.approveFeeIncrease(uint16(bound(fee, 0, 500))) { ghostUnauthorizedSucceeded = true; } catch {}
        try feeTaker.releaseFeeIncrease() { ghostUnauthorizedSucceeded = true; } catch {}
        try feeTaker.cancelFeeIncrease() { ghostUnauthorizedSucceeded = true; } catch {}
        try feeTaker.setFeeProposer(attacker) { ghostUnauthorizedSucceeded = true; } catch {}
        try feeTaker.transferOwnership(attacker) { ghostUnauthorizedSucceeded = true; } catch {}
        vm.stopPrank();

        // Owner renounceOwnership must ALWAYS remain disabled.
        vm.prank(_activeOwner());
        try feeTaker.renounceOwnership() { ghostUnauthorizedSucceeded = true; } catch {}
    }

    function warpTime(uint32 delta) external {
        uint256 step = bound(uint256(delta), 1, 5 days);
        vm.warp(block.timestamp + step);
    }
}

contract AchFeeTakerV2GovernanceInvariantTest is StdInvariant, Test {
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant DEPLOYER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    AchFeeTakerV2 internal feeTaker;
    AchFeeTakerV2GovHandler internal handler;

    function setUp() public {
        InvMockWETH weth = new InvMockWETH();
        AchLimitOrderProtocol lop = new AchLimitOrderProtocol(IWETH(address(weth)), SAFE);
        feeTaker = new AchFeeTakerV2(address(lop), IERC20(address(0)), address(weth), SAFE, DEPLOYER, 10);
        handler = new AchFeeTakerV2GovHandler(feeTaker, SAFE, DEPLOYER);

        targetContract(address(handler));
    }

    function invariant_FeeNeverExceedsHardCap() public view {
        uint16 fee = feeTaker.protocolFee1e5();
        assertLe(fee, 500, "protocolFee1e5 exceeded 0.50% hard cap");
        assertEq(feeTaker.protocolFeeBps(), fee / 10, "protocolFeeBps mismatch");
    }

    function invariant_NoFeeIncreaseWithoutSafeApprovalAnd48hCooldown() public view {
        assertFalse(handler.ghostTimelockViolation(), "fee increased without Safe approval + 48h cooldown");
        assertFalse(handler.ghostUnauthorizedSucceeded(), "unauthorized governance call succeeded");
    }

    function invariant_PendingStructStrictlyConsistent() public view {
        (
            uint16 currentFee,
            uint16 maxFee,
            uint64 ver,
            address proposer,
            uint16 pendingFee,
            uint48 requestedAt,
            uint48 approvedAt,
            uint48 unlockAt,
            bool active
        ) = feeTaker.feeConfig();

        assertEq(maxFee, 500);
        assertEq(proposer, feeTaker.feeProposer());
        assertGe(ver, 1);
        assertEq(currentFee, handler.ghostCurrentFee());
        assertEq(ver, handler.ghostLastVersion());

        if (!active) {
            assertEq(pendingFee, 0);
            assertEq(requestedAt, 0);
            assertEq(approvedAt, 0);
            assertEq(unlockAt, 0);
        } else {
            assertGt(pendingFee, currentFee);
            assertLe(pendingFee, 500);
            assertGt(requestedAt, 0);
            if (approvedAt == 0) {
                assertEq(unlockAt, 0);
            } else {
                assertGe(approvedAt, requestedAt);
                assertEq(unlockAt, approvedAt + 48 hours);
            }
        }
    }

    function invariant_RolesAlwaysNonZero() public view {
        assertTrue(feeTaker.owner() != address(0));
        assertTrue(feeTaker.feeProposer() != address(0));
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 2. Stateful Invariant Suite: Full Limit Order Lifecycle (LOP + FeeTakerV2 + Filler)
// ═══════════════════════════════════════════════════════════════════════════════

contract LimitOrdersExecHandler is LimitOrderTestHelper {
    using Math for uint256;

    address public immutable safe;
    address public immutable deployer;
    address public immutable keeper1;
    address public immutable keeper2;
    address public immutable publicBot;
    address public immutable surplusSink;
    address public immutable attacker;

    uint256 public constant EOA_MAKER_PK = 0xA11CE;
    uint256 public constant SCW_SIGNER_PK = 0xB0B;
    address public immutable eoaMaker;
    InvMock1271Wallet public immutable scwMaker;

    InvMockERC20 public immutable usdc;
    InvMockWETH public immutable weth;
    InvMockFoTERC20 public immutable fotToken;
    InvMockRouter public immutable achExecutor;
    InvMockRouter public immutable kyberRouter;
    InvMockRouter public immutable forbiddenRouter;

    AchLimitOrderProtocol public immutable lop;
    AchFeeTakerV2 public immutable feeTaker;
    AchLimitFiller public immutable filler;

    struct TrackedOrder {
        IOrderMixin.Order order;
        bytes extension;
        bytes32 r;
        bytes32 vs;
        bytes contractSig;
        bool isContractMaker;
        bool unwrapWeth;
        uint256 makingAmount;
        uint256 takingAmount;
    }

    TrackedOrder[] public orders;
    uint96 private _nextEntropy = 1;

    // Ghost accounting
    uint256 public ghostFillerUsdcDust;
    uint256 public ghostFillerWethDust;
    uint256 public ghostFeeTakerUsdcDust;
    uint256 public ghostFeeTakerWethDust;

    uint256 public ghostTotalFilledTaking;
    uint256 public ghostTotalMakerReceived;
    uint256 public ghostTotalSafeFees;
    uint256 public ghostTotalSurplusPaid;
    uint256 public ghostSuccessfulPublicFills;
    uint256 public ghostSuccessfulFillerFills;
    uint256 public ghostMakerRateViolations;
    bool public ghostOperatorEscalated;
    bool public ghostAttackSucceeded;

    constructor(
        address safe_,
        address deployer_,
        AchLimitOrderProtocol lop_,
        AchFeeTakerV2 feeTaker_,
        AchLimitFiller filler_,
        InvMockERC20 usdc_,
        InvMockWETH weth_,
        InvMockFoTERC20 fotToken_,
        InvMockRouter achExecutor_,
        InvMockRouter kyberRouter_,
        InvMockRouter forbiddenRouter_,
        address keeper1_,
        address keeper2_
    ) {
        safe = safe_;
        deployer = deployer_;
        lop = lop_;
        feeTaker = feeTaker_;
        filler = filler_;
        usdc = usdc_;
        weth = weth_;
        fotToken = fotToken_;
        achExecutor = achExecutor_;
        kyberRouter = kyberRouter_;
        forbiddenRouter = forbiddenRouter_;
        keeper1 = keeper1_;
        keeper2 = keeper2_;
        publicBot = makeAddr("invPublicBot");
        surplusSink = makeAddr("invSurplusSink");
        attacker = makeAddr("invExecAttacker");

        eoaMaker = vm.addr(EOA_MAKER_PK);
        scwMaker = new InvMock1271Wallet(vm.addr(SCW_SIGNER_PK));

        usdc.mint(eoaMaker, 100_000_000e6);
        usdc.mint(address(scwMaker), 100_000_000e6);
        fotToken.mint(eoaMaker, 10_000_000e18);

        vm.deal(publicBot, 10_000 ether);
        vm.prank(publicBot);
        weth.deposit{value: 5_000 ether}();

        vm.deal(address(achExecutor), 10_000 ether);
        vm.prank(address(achExecutor));
        weth.deposit{value: 5_000 ether}();

        vm.deal(address(kyberRouter), 10_000 ether);
        vm.prank(address(kyberRouter));
        weth.deposit{value: 5_000 ether}();

        vm.startPrank(eoaMaker);
        usdc.approve(address(lop), type(uint256).max);
        fotToken.approve(address(lop), type(uint256).max);
        vm.stopPrank();

        scwMaker.approveToken(usdc, address(lop), type(uint256).max);

        vm.prank(publicBot);
        weth.approve(address(lop), type(uint256).max);

        // Seed two initial orders so fill actions can immediately fire on step 1.
        _createOrderInternal(2_000e6, 1 ether, false, false);
        _createOrderInternal(5_000e6, 2.5 ether, true, false);
    }

    function createOrder(uint64 rawMaking, uint64 rawTaking, bool isContractMaker, bool unwrapWeth) external {
        if (orders.length >= 20) return;
        uint256 makingAmt = bound(uint256(rawMaking), 1e4, 100_000e6);
        uint256 takingAmt = bound(uint256(rawTaking), 1e12, 20 ether);
        _createOrderInternal(makingAmt, takingAmt, isContractMaker, unwrapWeth);
    }

    function _createOrderInternal(uint256 makingAmt, uint256 takingAmt, bool isContractMaker, bool unwrapWeth) internal {
        address makerAddr = isContractMaker ? address(scwMaker) : eoaMaker;
        uint16 curFee = feeTaker.protocolFee1e5();
        bytes memory ext = _buildAchFeeExtension(address(feeTaker), safe, curFee, hex"00", "");
        IOrderMixin.Order memory order = IOrderMixin.Order({
            salt: _saltWithExtension(_nextEntropy++, ext),
            maker: Address.wrap(uint256(uint160(makerAddr))),
            receiver: Address.wrap(uint256(uint160(address(feeTaker)))),
            makerAsset: Address.wrap(uint256(uint160(address(usdc)))),
            takerAsset: Address.wrap(uint256(uint160(address(weth)))),
            makingAmount: makingAmt,
            takingAmount: takingAmt,
            makerTraits: _buildMakerTraits(
                uint40(block.timestamp + 365 days),
                0,
                0,
                true,
                true,
                true,
                true,
                true,
                unwrapWeth
            )
        });

        bytes32 r;
        bytes32 vs;
        bytes memory contractSig;
        if (isContractMaker) {
            bytes32 h = lop.hashOrder(order);
            (uint8 v, bytes32 r_, bytes32 s_) = vm.sign(SCW_SIGNER_PK, h);
            contractSig = abi.encodePacked(r_, s_, v);
        } else {
            (r, vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, EOA_MAKER_PK);
        }

        orders.push(
            TrackedOrder({
                order: order,
                extension: ext,
                r: r,
                vs: vs,
                contractSig: contractSig,
                isContractMaker: isContractMaker,
                unwrapWeth: unwrapWeth,
                makingAmount: makingAmt,
                takingAmount: takingAmt
            })
        );
    }

    function publicBotFill(uint256 idxSeed, uint256 rawFill, bool isMakingAmount) external {
        if (orders.length == 0) return;
        TrackedOrder storage t = orders[idxSeed % orders.length];
        address makerAddr = t.isContractMaker ? address(scwMaker) : eoaMaker;

        uint256 fillAmt = isMakingAmount
            ? bound(rawFill, 1e3, t.makingAmount)
            : bound(rawFill, 1e11, t.takingAmount + (t.takingAmount / 100) + 1e12);

        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(isMakingAmount, t.extension);

        uint256 makerBefore = t.unwrapWeth ? makerAddr.balance : weth.balanceOf(makerAddr);
        uint256 safeBefore = t.unwrapWeth ? safe.balance : weth.balanceOf(safe);

        vm.prank(publicBot);
        if (t.isContractMaker) {
            try lop.fillContractOrderArgs(t.order, t.contractSig, fillAmt, traits, args) returns (
                uint256 filledM, uint256 filledT, bytes32
            ) {
                _recordFillOutcome(t, makerAddr, makerBefore, safeBefore, filledM, filledT);
                ghostSuccessfulPublicFills++;
            } catch {}
        } else {
            try lop.fillOrderArgs(t.order, t.r, t.vs, fillAmt, traits, args) returns (
                uint256 filledM, uint256 filledT, bytes32
            ) {
                _recordFillOutcome(t, makerAddr, makerBefore, safeBefore, filledM, filledT);
                ghostSuccessfulPublicFills++;
            } catch {}
        }
    }

    function keeperFillViaFiller(
        uint256 idxSeed,
        uint256 rawFill,
        bool isMakingAmount,
        bool useKyber,
        uint16 extraSurplusBps,
        uint8 partialInputPct
    ) external {
        if (orders.length == 0 || filler.paused() || !filler.isKeeper(keeper1)) return;
        TrackedOrder storage t = orders[idxSeed % orders.length];
        address makerAddr = t.isContractMaker ? address(scwMaker) : eoaMaker;

        // Compute remaining making amount from LOP so our mock router can return exact taking + surplus.
        bytes32 orderHash = lop.hashOrder(t.order);
        uint256 remRaw = lop.rawRemainingInvalidatorForOrder(makerAddr, orderHash);
        uint256 remMaking = remRaw == 0 ? t.makingAmount : ~remRaw;
        if (remMaking == 0) return;

        uint256 fillMaking;
        uint256 fillTaking;
        uint256 paramAmount;
        uint16 curFee = feeTaker.protocolFee1e5();

        if (isMakingAmount) {
            fillMaking = bound(rawFill, 1, remMaking);
            uint256 baseTaking = fillMaking.mulDiv(t.takingAmount, t.makingAmount, Math.Rounding.Ceil);
            fillTaking = baseTaking.mulDiv(100_000 + uint256(curFee), 100_000, Math.Rounding.Ceil);
            paramAmount = fillMaking;
        } else {
            // Pick a target gross taking amount; cap making to remMaking to match LOP behavior.
            uint256 maxGross = remMaking.mulDiv(t.takingAmount, t.makingAmount, Math.Rounding.Ceil).mulDiv(
                100_000 + uint256(curFee), 100_000, Math.Rounding.Ceil
            );
            if (maxGross < 10) return;
            fillTaking = bound(rawFill, 10, maxGross);
            uint256 baseMaking = fillTaking.mulDiv(t.makingAmount, t.takingAmount);
            fillMaking = baseMaking.mulDiv(100_000, 100_000 + uint256(curFee));
            if (fillMaking == 0) return;
            if (fillMaking > remMaking) {
                fillMaking = remMaking;
                uint256 baseT = fillMaking.mulDiv(t.takingAmount, t.makingAmount, Math.Rounding.Ceil);
                fillTaking = baseT.mulDiv(100_000 + uint256(curFee), 100_000, Math.Rounding.Ceil);
            }
            paramAmount = fillTaking;
        }

        uint256 surplus = (fillTaking * bound(uint256(extraSurplusBps), 0, 500)) / 10_000;
        uint256 pullIn = (partialInputPct % 5 == 0 && fillMaking > 2) ? fillMaking - (fillMaking / 10) : fillMaking;

        address swapTarget = useKyber ? address(kyberRouter) : address(achExecutor);
        bytes memory swapData = abi.encodeCall(
            InvMockRouter.swap, (usdc, pullIn, weth, fillTaking + surplus, address(filler))
        );

        uint256 makerBefore = t.unwrapWeth ? makerAddr.balance : weth.balanceOf(makerAddr);
        uint256 safeBefore = t.unwrapWeth ? safe.balance : weth.balanceOf(safe);
        uint256 sinkWethBefore = weth.balanceOf(surplusSink);

        vm.prank(keeper1);
        if (t.isContractMaker) {
            AchLimitFiller.FillContractParams memory p = AchLimitFiller.FillContractParams({
                order: t.order,
                signature: t.contractSig,
                amount: paramAmount,
                isMakingAmount: isMakingAmount,
                skipMakerPermit: true,
                threshold: 0,
                extension: t.extension,
                swapTarget: swapTarget,
                swapCalldata: swapData,
                minSurplus: surplus,
                surplusRecipient: surplusSink
            });
            try filler.fillContractOrder(p) returns (uint256 fm, uint256 ft, bytes32, uint256 paidSurplus) {
                _recordFillOutcome(t, makerAddr, makerBefore, safeBefore, fm, ft);
                ghostTotalSurplusPaid += paidSurplus;
                assertEq(weth.balanceOf(surplusSink) - sinkWethBefore, paidSurplus, "surplus delta mismatch");
                ghostSuccessfulFillerFills++;
            } catch {}
        } else {
            AchLimitFiller.FillParams memory p = AchLimitFiller.FillParams({
                order: t.order,
                r: t.r,
                vs: t.vs,
                amount: paramAmount,
                isMakingAmount: isMakingAmount,
                skipMakerPermit: true,
                threshold: 0,
                extension: t.extension,
                swapTarget: swapTarget,
                swapCalldata: swapData,
                minSurplus: surplus,
                surplusRecipient: surplusSink
            });
            try filler.fillOrder(p) returns (uint256 fm, uint256 ft, bytes32, uint256 paidSurplus) {
                _recordFillOutcome(t, makerAddr, makerBefore, safeBefore, fm, ft);
                ghostTotalSurplusPaid += paidSurplus;
                assertEq(weth.balanceOf(surplusSink) - sinkWethBefore, paidSurplus, "surplus delta mismatch");
                ghostSuccessfulFillerFills++;
            } catch {}
        }
    }

    function _recordFillOutcome(
        TrackedOrder storage t,
        address makerAddr,
        uint256 makerBefore,
        uint256 safeBefore,
        uint256 filledM,
        uint256 filledT
    ) internal {
        uint256 makerAfter = t.unwrapWeth ? makerAddr.balance : weth.balanceOf(makerAddr);
        uint256 safeAfter = t.unwrapWeth ? safe.balance : weth.balanceOf(safe);
        uint256 makerDelta = makerAfter - makerBefore;
        uint256 safeDelta = safeAfter - safeBefore;

        ghostTotalFilledTaking += filledT;
        ghostTotalMakerReceived += makerDelta;
        ghostTotalSafeFees += safeDelta;

        // Core maker price-protection invariant: maker ALWAYS gets >= signed rate (takingAmount / makingAmount).
        // Exact integer check without rounding loss: makerDelta * order.makingAmount >= filledM * order.takingAmount.
        if (makerDelta * t.makingAmount < filledM * t.takingAmount) {
            ghostMakerRateViolations++;
        }
    }

    function donateAccidentalDust(uint32 usdcDust, uint64 wethDust, bool toFiller) external {
        uint256 u = bound(uint256(usdcDust), 1, 10_000e6);
        uint256 w = bound(uint256(wethDust), 1, 1 ether);
        if (toFiller) {
            usdc.mint(address(filler), u);
            ghostFillerUsdcDust += u;
            vm.deal(address(this), w);
            weth.deposit{value: w}();
            weth.transfer(address(filler), w);
            ghostFillerWethDust += w;
        } else {
            usdc.mint(address(feeTaker), u);
            ghostFeeTakerUsdcDust += u;
            vm.deal(address(this), w);
            weth.deposit{value: w}();
            weth.transfer(address(feeTaker), w);
            ghostFeeTakerWethDust += w;
        }
    }

    function safeRescueDust(bool fromFiller, bool isUsdc) external {
        if (fromFiller) {
            if (isUsdc && ghostFillerUsdcDust > 0) {
                uint256 amt = ghostFillerUsdcDust;
                vm.prank(safe);
                filler.rescueTokens(usdc, safe, amt);
                ghostFillerUsdcDust = 0;
            } else if (!isUsdc && ghostFillerWethDust > 0) {
                uint256 amt = ghostFillerWethDust;
                vm.prank(safe);
                filler.rescueTokens(weth, safe, amt);
                ghostFillerWethDust = 0;
            }
        } else {
            if (isUsdc && ghostFeeTakerUsdcDust > 0) {
                uint256 amt = ghostFeeTakerUsdcDust;
                vm.prank(safe);
                feeTaker.rescueFunds(usdc, amt);
                ghostFeeTakerUsdcDust = 0;
            } else if (!isUsdc && ghostFeeTakerWethDust > 0) {
                uint256 amt = ghostFeeTakerWethDust;
                vm.prank(safe);
                feeTaker.rescueFunds(weth, amt);
                ghostFeeTakerWethDust = 0;
            }
        }
    }

    function changeLiveFeeBetweenFills(uint16 rawFee) external {
        uint16 target = uint16(bound(rawFee, 0, 500));
        uint16 cur = feeTaker.protocolFee1e5();
        if (target == cur) return;
        if (target < cur) {
            vm.prank(deployer);
            feeTaker.requestFeeChange(target);
        } else {
            vm.prank(deployer);
            feeTaker.requestFeeChange(target);
            vm.prank(safe);
            feeTaker.approveFeeIncrease(target);
            vm.warp(block.timestamp + 48 hours);
            vm.prank(deployer);
            feeTaker.releaseFeeIncrease();
        }
    }

    function operatorAndSafeContainment(uint8 action) external {
        uint8 a = action % 5;
        if (a == 0) {
            // Operator pauses, then attempts forbidden privilege escalations (must ALL revert), then Safe unpauses.
            if (!filler.paused()) {
                vm.prank(deployer);
                filler.pause();
            }
            vm.startPrank(deployer);
            try filler.unpause() { ghostOperatorEscalated = true; } catch {}
            try filler.addKeeper(attacker) { ghostOperatorEscalated = true; } catch {}
            try filler.setOperator(attacker) { ghostOperatorEscalated = true; } catch {}
            try filler.rescueTokens(usdc, attacker, 1) { ghostOperatorEscalated = true; } catch {}
            try filler.rescueEth(payable(attacker), 0) { ghostOperatorEscalated = true; } catch {}
            vm.stopPrank();

            vm.prank(safe);
            filler.unpause();
        } else if (a == 1) {
            // Operator removes keeper2; Safe restores keeper2.
            if (filler.isKeeper(keeper2)) {
                vm.prank(deployer);
                filler.removeKeeper(keeper2);
            }
            vm.prank(safe);
            filler.addKeeper(keeper2);
        } else if (a == 2) {
            // Attacker tries direct spoofed takerInteraction call on AchLimitFiller.
            if (orders.length == 0) return;
            vm.prank(attacker);
            try filler.takerInteraction(orders[0].order, "", bytes32(0), address(filler), 1, 1, 1, "") {
                ghostAttackSucceeded = true;
            } catch {}
        } else if (a == 3) {
            // Keeper tries forbidden swap target (e.g. LI.FI router not allowlisted).
            if (orders.length == 0 || filler.paused()) return;
            TrackedOrder storage t = orders[0];
            if (t.isContractMaker) return;
            AchLimitFiller.FillParams memory p = AchLimitFiller.FillParams({
                order: t.order,
                r: t.r,
                vs: t.vs,
                amount: 100,
                isMakingAmount: true,
                skipMakerPermit: true,
                threshold: 0,
                extension: t.extension,
                swapTarget: address(forbiddenRouter),
                swapCalldata: "",
                minSurplus: 0,
                surplusRecipient: surplusSink
            });
            vm.prank(keeper1);
            try filler.fillOrder(p) {
                ghostAttackSucceeded = true;
            } catch {}
        } else {
            // FoT makerToken attempt on AchLimitFiller must revert even when pre-existing FoT dust exists!
            if (filler.paused()) return;
            fotToken.mint(address(filler), 500e18);
            uint256 dustBefore = fotToken.balanceOf(address(filler));
            bytes memory ext = _buildAchFeeExtension(address(feeTaker), safe, 10, hex"00", "");
            IOrderMixin.Order memory fotOrder = IOrderMixin.Order({
                salt: _saltWithExtension(_nextEntropy++, ext),
                maker: Address.wrap(uint256(uint160(eoaMaker))),
                receiver: Address.wrap(uint256(uint160(address(feeTaker)))),
                makerAsset: Address.wrap(uint256(uint160(address(fotToken)))),
                takerAsset: Address.wrap(uint256(uint160(address(weth)))),
                makingAmount: 100e18,
                takingAmount: 1e15,
                makerTraits: _buildMakerTraits(uint40(block.timestamp + 1 days), 0, 0, true, true, true, true, true, false)
            });
            (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), fotOrder, EOA_MAKER_PK);
            bytes memory swapData = abi.encodeCall(
                InvMockRouter.swap, (fotToken, 100e18, weth, 2e15, address(filler))
            );
            AchLimitFiller.FillParams memory p = AchLimitFiller.FillParams({
                order: fotOrder,
                r: r,
                vs: vs,
                amount: 100e18,
                isMakingAmount: true,
                skipMakerPermit: true,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: swapData,
                minSurplus: 0,
                surplusRecipient: surplusSink
            });
            vm.prank(keeper1);
            try filler.fillOrder(p) {
                ghostAttackSucceeded = true;
            } catch {}
            // Pre-existing FoT dust untouched!
            if (fotToken.balanceOf(address(filler)) != dustBefore) {
                ghostAttackSucceeded = true;
            }
        }
    }
}

contract LimitOrdersExecutionInvariantTest is StdInvariant, Test {
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant DEPLOYER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    LimitOrdersExecHandler internal handler;

    function setUp() public {
        InvMockERC20 usdc = new InvMockERC20("USD Coin", "USDC", 6);
        InvMockWETH weth = new InvMockWETH();
        InvMockFoTERC20 fotToken = new InvMockFoTERC20();
        InvMockRouter achExecutor = new InvMockRouter();
        InvMockRouter kyberRouter = new InvMockRouter();
        InvMockRouter forbiddenRouter = new InvMockRouter();

        address keeper1 = makeAddr("invKeeper1");
        address keeper2 = makeAddr("invKeeper2");
        address[] memory keepers = new address[](2);
        keepers[0] = keeper1;
        keepers[1] = keeper2;

        vm.startPrank(DEPLOYER);
        AchLimitOrderProtocol lop = new AchLimitOrderProtocol(IWETH(address(weth)), SAFE);
        AchFeeTakerV2 feeTaker = new AchFeeTakerV2(address(lop), IERC20(address(0)), address(weth), SAFE, DEPLOYER, 10);
        AchLimitFiller filler = new AchLimitFiller(
            address(lop), address(achExecutor), address(kyberRouter), keepers, DEPLOYER, SAFE
        );
        vm.stopPrank();

        handler = new LimitOrdersExecHandler(
            SAFE,
            DEPLOYER,
            lop,
            feeTaker,
            filler,
            usdc,
            weth,
            fotToken,
            achExecutor,
            kyberRouter,
            forbiddenRouter,
            keeper1,
            keeper2
        );

        targetContract(address(handler));
    }

    function invariant_FillerZeroResidualAllowances() public view {
        AchLimitFiller filler = handler.filler();
        InvMockERC20 usdc = handler.usdc();
        InvMockWETH weth = handler.weth();
        assertEq(usdc.allowance(address(filler), address(handler.achExecutor())), 0);
        assertEq(usdc.allowance(address(filler), address(handler.kyberRouter())), 0);
        assertEq(usdc.allowance(address(filler), address(handler.lop())), 0);
        assertEq(weth.allowance(address(filler), address(handler.achExecutor())), 0);
        assertEq(weth.allowance(address(filler), address(handler.kyberRouter())), 0);
        assertEq(weth.allowance(address(filler), address(handler.lop())), 0);
    }

    function invariant_FillerStrictDustPreservationAndZeroStrayFunds() public view {
        AchLimitFiller filler = handler.filler();
        assertEq(handler.usdc().balanceOf(address(filler)), handler.ghostFillerUsdcDust());
        assertEq(handler.weth().balanceOf(address(filler)), handler.ghostFillerWethDust());
        assertEq(address(filler).balance, 0);
    }

    function invariant_FeeTakerZeroRestingFundsBeyondExplicitDonations() public view {
        AchFeeTakerV2 feeTaker = handler.feeTaker();
        assertEq(handler.usdc().balanceOf(address(feeTaker)), handler.ghostFeeTakerUsdcDust());
        assertEq(handler.weth().balanceOf(address(feeTaker)), handler.ghostFeeTakerWethDust());
        assertEq(address(feeTaker).balance, 0);
    }

    function invariant_MakerSignedPriceAlwaysProtected() public view {
        assertEq(handler.ghostMakerRateViolations(), 0, "maker received below signed net rate");
    }

    function invariant_ExactGrossTakingConservation() public view {
        assertEq(
            handler.ghostTotalMakerReceived() + handler.ghostTotalSafeFees(),
            handler.ghostTotalFilledTaking(),
            "gross taking != maker + safe fees"
        );
    }

    function invariant_ZeroPrivilegeEscalationOrAdversarialBypass() public view {
        assertFalse(handler.ghostOperatorEscalated(), "operator escalated privileges");
        assertFalse(handler.ghostAttackSucceeded(), "adversarial attack succeeded");
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// 3. Deep Stateless Fuzz Suite (Taking-Amount Mode, Partial Fills, Whitelist Cap, Dust)
// ═══════════════════════════════════════════════════════════════════════════════

contract LimitOrdersStatelessFuzzTest is LimitOrderTestHelper {
    using Math for uint256;

    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant DEPLOYER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;
    uint256 internal constant MAKER_PK = 0xA11CE;

    address internal maker;
    address internal publicBot = makeAddr("fuzzBot");
    address internal keeper = makeAddr("fuzzKeeper");
    address internal surplusSink = makeAddr("fuzzSurplus");

    InvMockERC20 internal usdc;
    InvMockWETH internal weth;
    InvMockRouter internal achExecutor;
    InvMockRouter internal kyberRouter;
    AchLimitOrderProtocol internal lop;
    AchFeeTakerV2 internal feeTaker;
    AchLimitFiller internal filler;

    function setUp() public {
        maker = vm.addr(MAKER_PK);
        usdc = new InvMockERC20("USD Coin", "USDC", 6);
        weth = new InvMockWETH();
        achExecutor = new InvMockRouter();
        kyberRouter = new InvMockRouter();

        address[] memory keepers = new address[](1);
        keepers[0] = keeper;

        vm.startPrank(DEPLOYER);
        lop = new AchLimitOrderProtocol(IWETH(address(weth)), SAFE);
        feeTaker = new AchFeeTakerV2(address(lop), IERC20(address(0)), address(weth), SAFE, DEPLOYER, 10);
        filler = new AchLimitFiller(
            address(lop), address(achExecutor), address(kyberRouter), keepers, DEPLOYER, SAFE
        );
        vm.stopPrank();

        usdc.mint(maker, 1_000_000_000e6);
        vm.deal(publicBot, 50_000 ether);
        vm.prank(publicBot);
        weth.deposit{value: 25_000 ether}();
        vm.deal(address(achExecutor), 50_000 ether);
        vm.prank(address(achExecutor));
        weth.deposit{value: 25_000 ether}();

        vm.prank(maker);
        usdc.approve(address(lop), type(uint256).max);
        vm.prank(publicBot);
        weth.approve(address(lop), type(uint256).max);
    }

    function _setLiveFee(AchFeeTakerV2 ft, uint16 fee1e5) internal {
        uint16 cur = ft.protocolFee1e5();
        if (fee1e5 == cur) return;
        if (fee1e5 < cur) {
            vm.prank(DEPLOYER);
            ft.requestFeeChange(fee1e5);
        } else {
            vm.prank(DEPLOYER);
            ft.requestFeeChange(fee1e5);
            vm.prank(SAFE);
            ft.approveFeeIncrease(fee1e5);
            vm.warp(block.timestamp + 48 hours);
            vm.prank(DEPLOYER);
            ft.releaseFeeIncrease();
        }
    }

    function _makeOpenOrder(
        uint96 entropy,
        uint256 makingAmt,
        uint256 takingAmt,
        uint16 signedFeeHint,
        bool unwrapWeth
    ) internal view returns (IOrderMixin.Order memory order, bytes memory ext) {
        ext = _buildAchFeeExtension(address(feeTaker), SAFE, signedFeeHint, hex"00", "");
        order = IOrderMixin.Order({
            salt: _saltWithExtension(entropy, ext),
            maker: Address.wrap(uint256(uint160(maker))),
            receiver: Address.wrap(uint256(uint160(address(feeTaker)))),
            makerAsset: Address.wrap(uint256(uint160(address(usdc)))),
            takerAsset: Address.wrap(uint256(uint160(address(weth)))),
            makingAmount: makingAmt,
            takingAmount: takingAmt,
            makerTraits: _buildMakerTraits(
                uint40(block.timestamp + 30 days), 0, 0, true, true, true, true, true, unwrapWeth
            )
        });
    }

    /// @notice Fuzz taking-amount mode (`isMakingAmount = false`) across ALL fees 0..500 & arbitrary prime ratios,
    ///         including partial fills AND over-supplied takingAmount capped to full remainingMakingAmount!
    function testFuzz_TakingAmountMode_AllFeesAndRatios_GuaranteesMakerRate(
        uint16 fee1e5,
        uint64 rawMaking,
        uint64 rawTaking,
        uint64 rawFillTaking,
        bool unwrapWeth
    ) public {
        fee1e5 = uint16(bound(fee1e5, 0, 500));
        uint256 makingAmt = bound(uint256(rawMaking), 1e3, 1_000_000e6);
        uint256 takingAmt = bound(uint256(rawTaking), 1e4, 100 ether);
        uint256 maxGross = takingAmt.mulDiv(100_000 + uint256(fee1e5), 100_000, Math.Rounding.Ceil);
        // Include amounts slightly above maxGross to exercise LOP's remainingMakingAmount cap + recalc!
        uint256 fillTaking = bound(uint256(rawFillTaking), 1, maxGross + (maxGross / 10) + 100);

        _setLiveFee(feeTaker, fee1e5);

        (IOrderMixin.Order memory order, bytes memory ext) =
            _makeOpenOrder(1, makingAmt, takingAmt, 10, unwrapWeth);
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(false, ext);

        uint256 makerBefore = unwrapWeth ? maker.balance : weth.balanceOf(maker);
        uint256 safeBefore = unwrapWeth ? SAFE.balance : weth.balanceOf(SAFE);

        vm.prank(publicBot);
        try lop.fillOrderArgs(order, r, vs, fillTaking, traits, args) returns (
            uint256 filledM, uint256 filledT, bytes32
        ) {
            uint256 makerGot = (unwrapWeth ? maker.balance : weth.balanceOf(maker)) - makerBefore;
            uint256 safeGot = (unwrapWeth ? SAFE.balance : weth.balanceOf(SAFE)) - safeBefore;

            assertEq(makerGot + safeGot, filledT, "100% conservation");
            assertGe(makerGot * makingAmt, filledM * takingAmt, "maker rate violated in taking-amount mode");
            if (filledM == makingAmt) {
                assertGe(makerGot, takingAmt, "full fill maker net < signed takingAmount");
            }
            assertEq(weth.balanceOf(address(feeTaker)), 0);
            assertEq(address(feeTaker).balance, 0);
        } catch {
            // Only legitimate revert here is SwapWithZeroAmount when fillTaking is tiny enough that filledM == 0.
            uint256 expectedM =
                fillTaking.mulDiv(makingAmt, takingAmt).mulDiv(100_000, 100_000 + uint256(fee1e5));
            assertEq(expectedM, 0, "unexpected revert when filledMaking > 0");
        }
    }

    /// @notice Fuzz 2-step partial fills where live fee CHANGES between fill #1 and fill #2.
    function testFuzz_MultiStepPartialFills_WithLiveFeeChangeMidOrder(
        uint16 fee1,
        uint16 fee2,
        uint64 rawMaking,
        uint64 rawTaking,
        uint16 splitBps
    ) public {
        fee1 = uint16(bound(fee1, 0, 500));
        fee2 = uint16(bound(fee2, 0, 500));
        uint256 makingAmt = bound(uint256(rawMaking), 1e4, 1_000_000e6);
        uint256 takingAmt = bound(uint256(rawTaking), 1e6, 50 ether);
        uint256 part1 = bound((makingAmt * bound(uint256(splitBps), 1, 9999)) / 10_000, 1, makingAmt - 1);
        uint256 part2 = makingAmt - part1;

        _setLiveFee(feeTaker, fee1);
        (IOrderMixin.Order memory order, bytes memory ext) =
            _makeOpenOrder(2, makingAmt, takingAmt, 10, false);
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        uint256 makerBefore = weth.balanceOf(maker);
        uint256 safeBefore = weth.balanceOf(SAFE);

        vm.prank(publicBot);
        (uint256 m1, uint256 t1,) = lop.fillOrderArgs(order, r, vs, part1, traits, args);
        uint256 makerAfter1 = weth.balanceOf(maker);
        assertGe((makerAfter1 - makerBefore) * makingAmt, m1 * takingAmt, "part1 maker rate violated");

        // Change live governed fee while order is partially filled!
        _setLiveFee(feeTaker, fee2);

        vm.prank(publicBot);
        (uint256 m2, uint256 t2,) = lop.fillOrderArgs(order, r, vs, part2, traits, args);
        uint256 makerAfter2 = weth.balanceOf(maker);
        uint256 safeAfter2 = weth.balanceOf(SAFE);

        assertEq(m1 + m2, makingAmt);
        assertGe((makerAfter2 - makerAfter1) * makingAmt, m2 * takingAmt, "part2 maker rate violated");
        assertGe(makerAfter2 - makerBefore, takingAmt, "cumulative maker net < signed takingAmount");
        assertEq((makerAfter2 - makerBefore) + (safeAfter2 - safeBefore), t1 + t2, "total conservation");
        assertEq(weth.balanceOf(address(feeTaker)), 0);
    }

    /// @notice Fuzz non-open (whitelisted) orders with resolverFee, whitelist discount, integratorShare, and 0.50% cap.
    function testFuzz_NonOpenOrder_WhitelistResolverFeeAndCap(
        uint16 protoFee,
        uint16 resolverFee,
        uint8 discountNum,
        uint8 integratorShare,
        uint64 rawTaking,
        bool takerWhitelisted
    ) public {
        protoFee = uint16(bound(protoFee, 0, 500));
        resolverFee = uint16(bound(resolverFee, 0, 1000));
        discountNum = uint8(bound(discountNum, 0, 100));
        integratorShare = uint8(bound(integratorShare, 0, 100));
        uint256 makingAmt = 1_000e6;
        uint256 takingAmt = bound(uint256(rawTaking), 1e6, 50 ether);

        _setLiveFee(feeTaker, protoFee);

        address wlAddr = takerWhitelisted ? publicBot : makeAddr("otherResolver");
        bytes memory whitelist = abi.encodePacked(uint8(1), bytes10(uint80(uint160(wlAddr))));
        address protoRecip = makeAddr("protoRecip");

        bytes memory getterData = abi.encodePacked(
            address(feeTaker), uint16(10), integratorShare, resolverFee, discountNum, whitelist
        );
        bytes memory postData = abi.encodePacked(
            address(feeTaker),
            bytes1(0x00),
            SAFE,
            protoRecip,
            uint16(10),
            integratorShare,
            resolverFee,
            discountNum,
            whitelist
        );
        bytes memory ext = _packExtension("", "", getterData, getterData, "", "", "", postData);

        IOrderMixin.Order memory order = IOrderMixin.Order({
            salt: _saltWithExtension(3, ext),
            maker: Address.wrap(uint256(uint160(maker))),
            receiver: Address.wrap(uint256(uint160(address(feeTaker)))),
            makerAsset: Address.wrap(uint256(uint160(address(usdc)))),
            takerAsset: Address.wrap(uint256(uint160(address(weth)))),
            makingAmount: makingAmt,
            takingAmount: takingAmt,
            makerTraits: _buildMakerTraits(uint40(block.timestamp + 30 days), 0, 0, true, true, true, true, true, false)
        });
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        uint256 effResolverFee = takerWhitelisted ? (uint256(resolverFee) * uint256(discountNum)) / 100 : resolverFee;
        bool exceedsCap = uint256(protoFee) + effResolverFee > 500;

        uint256 makerBefore = weth.balanceOf(maker);
        uint256 safeBefore = weth.balanceOf(SAFE);
        uint256 protoBefore = weth.balanceOf(protoRecip);

        vm.prank(publicBot);
        if (exceedsCap) {
            vm.expectRevert(AchFeeTakerV2.FeeTooHigh.selector);
            lop.fillOrderArgs(order, r, vs, makingAmt, traits, args);
        } else if (!takerWhitelisted) {
            vm.expectRevert(FeeTaker.OnlyWhitelistOrAccessToken.selector);
            lop.fillOrderArgs(order, r, vs, makingAmt, traits, args);
        } else {
            (, uint256 filledT,) = lop.fillOrderArgs(order, r, vs, makingAmt, traits, args);
            uint256 makerGot = weth.balanceOf(maker) - makerBefore;
            uint256 safeGot = weth.balanceOf(SAFE) - safeBefore;
            uint256 protoGot = weth.balanceOf(protoRecip) - protoBefore;
            assertGe(makerGot, takingAmt);
            assertEq(makerGot + safeGot + protoGot, filledT);
            assertEq(weth.balanceOf(address(feeTaker)), 0);
        }
    }

    /// @notice Fuzz AchLimitFiller with random dust, partial input spend, random surplus, and minSurplus boundary.
    function testFuzz_AchLimitFiller_DustSurplusLeftoverAndZeroAllowances(
        uint16 fee1e5,
        uint64 rawMaking,
        uint64 rawTaking,
        uint64 dustMaker,
        uint64 dustTaker,
        uint64 surplusAmt,
        uint64 unspentMaker
    ) public {
        fee1e5 = uint16(bound(fee1e5, 0, 500));
        uint256 makingAmt = bound(uint256(rawMaking), 1e4, 500_000e6);
        uint256 takingAmt = bound(uint256(rawTaking), 1e6, 50 ether);
        uint256 preM = bound(uint256(dustMaker), 0, 10_000e6);
        uint256 preT = bound(uint256(dustTaker), 0, 5 ether);
        uint256 surplus = bound(uint256(surplusAmt), 0, 5 ether);
        uint256 leftover = bound(uint256(unspentMaker), 0, makingAmt - 1);

        _setLiveFee(feeTaker, fee1e5);

        if (preM > 0) usdc.mint(address(filler), preM);
        if (preT > 0) {
            vm.deal(address(this), preT);
            weth.deposit{value: preT}();
            weth.transfer(address(filler), preT);
        }

        (IOrderMixin.Order memory order, bytes memory ext) =
            _makeOpenOrder(4, makingAmt, takingAmt, 10, false);
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);

        uint256 grossTaking = takingAmt.mulDiv(100_000 + uint256(fee1e5), 100_000, Math.Rounding.Ceil);
        bytes memory swapData = abi.encodeCall(
            InvMockRouter.swap, (usdc, makingAmt - leftover, weth, grossTaking + surplus, address(filler))
        );

        // minSurplus = surplus + 1 MUST revert!
        AchLimitFiller.FillParams memory badMin = AchLimitFiller.FillParams({
            order: order,
            r: r,
            vs: vs,
            amount: makingAmt,
            isMakingAmount: true,
            skipMakerPermit: true,
            threshold: 0,
            extension: ext,
            swapTarget: address(achExecutor),
            swapCalldata: swapData,
            minSurplus: surplus + 1,
            surplusRecipient: surplusSink
        });
        vm.prank(keeper);
        vm.expectRevert(AchLimitFiller.InsufficientSurplus.selector);
        filler.fillOrder(badMin);

        // Exact minSurplus succeeds, preserves pre-existing dust, sweeps leftover maker & surplus, resets allowances.
        badMin.minSurplus = surplus;
        uint256 makerBefore = weth.balanceOf(maker);
        uint256 safeBefore = weth.balanceOf(SAFE);

        vm.prank(keeper);
        (uint256 fm, uint256 ft,, uint256 paidSurplus) = filler.fillOrder(badMin);

        assertEq(fm, makingAmt);
        assertEq(ft, grossTaking);
        assertEq(paidSurplus, surplus);
        assertEq(weth.balanceOf(surplusSink), surplus, "surplus swept to recipient");
        assertEq(usdc.balanceOf(surplusSink), leftover, "unspent maker input swept to recipient");
        assertEq(usdc.balanceOf(address(filler)), preM, "pre-existing maker dust strictly preserved");
        assertEq(weth.balanceOf(address(filler)), preT, "pre-existing taker dust strictly preserved");
        assertEq(usdc.allowance(address(filler), address(achExecutor)), 0, "zero residual router allowance");
        assertEq(weth.allowance(address(filler), address(lop)), 0, "zero residual LOP allowance");
        assertGe(weth.balanceOf(maker) - makerBefore, takingAmt, "maker net guaranteed");
        assertEq((weth.balanceOf(maker) - makerBefore) + (weth.balanceOf(SAFE) - safeBefore), grossTaking);
    }
}
