// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "@1inch/solidity-utils/contracts/interfaces/IWETH.sol";
import {Address} from "@1inch/solidity-utils/contracts/libraries/AddressLib.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AchLimitOrderProtocol} from "../src/AchLimitOrderProtocol.sol";
import {AchFeeTakerV2} from "../src/AchFeeTakerV2.sol";
import {IOrderMixin} from "../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {TakerTraits} from "../src/vendor/1inch/libraries/TakerTraitsLib.sol";
import {LimitOrderTestHelper} from "./helpers/LimitOrderTestHelper.sol";

contract MockTokenV2 is ERC20 {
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

contract MockWETHV2 is ERC20, IWETH {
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

contract AchFeeTakerV2Test is LimitOrderTestHelper {
    using Math for uint256;

    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant DEPLOYER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    uint256 internal constant MAKER_PK = 0xA11CE;
    address internal maker;
    address internal publicBot = makeAddr("publicBot");
    address internal attacker = makeAddr("attacker");

    MockTokenV2 internal usdc;
    MockWETHV2 internal weth;
    AchLimitOrderProtocol internal lop;
    AchFeeTakerV2 internal feeTaker;

    function setUp() public {
        maker = vm.addr(MAKER_PK);
        usdc = new MockTokenV2("USD Coin", "USDC", 6);
        weth = new MockWETHV2();

        vm.prank(DEPLOYER);
        lop = new AchLimitOrderProtocol(IWETH(address(weth)), SAFE);

        vm.prank(DEPLOYER);
        feeTaker = new AchFeeTakerV2(
            address(lop),
            IERC20(address(0)),
            address(weth),
            SAFE,
            DEPLOYER,
            10 // 0.01% (1 bp)
        );

        usdc.mint(maker, 10_000_000e6);
        vm.deal(publicBot, 500 ether);
        vm.prank(publicBot);
        weth.deposit{value: 200 ether}();

        vm.prank(maker);
        usdc.approve(address(lop), type(uint256).max);
        vm.prank(publicBot);
        weth.approve(address(lop), type(uint256).max);
    }

    function _buildV2PublicOrder(
        uint96 entropy,
        uint256 makingAmount,
        uint256 takingAmount,
        uint16 encodedFee1e5,
        bool unwrapWeth
    ) internal view returns (IOrderMixin.Order memory order, bytes memory extension) {
        extension = _buildAchFeeExtension(address(feeTaker), SAFE, encodedFee1e5, hex"00", "");
        order = IOrderMixin.Order({
            salt: _saltWithExtension(entropy, extension),
            maker: _wrapAddr(maker),
            receiver: _wrapAddr(address(feeTaker)),
            makerAsset: _wrapAddr(address(usdc)),
            takerAsset: _wrapAddr(address(weth)),
            makingAmount: makingAmount,
            takingAmount: takingAmount,
            makerTraits: _buildMakerTraits(
                uint40(block.timestamp + 7 days),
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
    }

    function _wrapAddr(address a) internal pure returns (Address) {
        return Address.wrap(uint256(uint160(a)));
    }

    /// @dev Outside of the test itself: a deployment that reverts here would end the test as passed.
    function deployFeeTaker(address lop_, address proposer, uint16 fee) external returns (AchFeeTakerV2) {
        return new AchFeeTakerV2(lop_, IERC20(address(0)), address(weth), SAFE, proposer, fee);
    }

    function test_InitialState_001Pct_Cap050Pct_SafeAndDeployerRoles() public {
        assertEq(feeTaker.owner(), SAFE);
        assertEq(feeTaker.feeProposer(), DEPLOYER);
        assertEq(feeTaker.protocolFee1e5(), 10);
        assertEq(feeTaker.protocolFeeBps(), 1);
        assertEq(feeTaker.MAX_FEE_1E5(), 500);
        assertEq(feeTaker.MAX_FEE_BPS(), 50);
        assertEq(feeTaker.FEE_INCREASE_DELAY(), 48 hours);
        assertEq(feeTaker.feeConfigVersion(), 1);

        // Constructor rejects > 500 (0.50%), zero LOP, or zero proposer.
        vm.expectRevert(AchFeeTakerV2.FeeTooHigh.selector);
        this.deployFeeTaker(address(lop), DEPLOYER, 501);
        vm.expectRevert(AchFeeTakerV2.ZeroProposer.selector);
        this.deployFeeTaker(address(lop), address(0), 10);
        vm.expectRevert(AchFeeTakerV2.ZeroLimitOrderProtocol.selector);
        this.deployFeeTaker(address(0), DEPLOYER, 10);

        // Renounce disabled.
        vm.prank(SAFE);
        vm.expectRevert(AchFeeTakerV2.RenounceOwnershipDisabled.selector);
        feeTaker.renounceOwnership();
    }

    function test_DefaultFill_TakesExact001PctToSafe() public {
        uint256 makingAmount = 2_000e6;
        uint256 takingAmount = 1 ether;
        (IOrderMixin.Order memory order, bytes memory ext) =
            _buildV2PublicOrder(1, makingAmount, takingAmount, 10, false);
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        vm.prank(publicBot);
        (uint256 filledMaking, uint256 filledTaking,) =
            lop.fillOrderArgs(order, r, vs, makingAmount, traits, args);

        uint256 expectedFee = 0.0001 ether; // 0.01% of 1 ether
        assertEq(filledMaking, makingAmount);
        assertEq(filledTaking, takingAmount + expectedFee);
        assertEq(weth.balanceOf(maker), takingAmount);
        assertEq(weth.balanceOf(SAFE), expectedFee);
        assertEq(weth.balanceOf(address(feeTaker)), 0);
    }

    function test_DeployerCanLowerFeeToZeroImmediately() public {
        vm.prank(DEPLOYER);
        feeTaker.requestFeeChange(0);

        assertEq(feeTaker.protocolFee1e5(), 0);
        assertEq(feeTaker.protocolFeeBps(), 0);
        assertEq(feeTaker.feeConfigVersion(), 2);

        uint256 makingAmount = 1_000e6;
        uint256 takingAmount = 1 ether;
        (IOrderMixin.Order memory order, bytes memory ext) =
            _buildV2PublicOrder(2, makingAmount, takingAmount, 10, false);
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        vm.prank(publicBot);
        (uint256 filledMaking, uint256 filledTaking,) =
            lop.fillOrderArgs(order, r, vs, makingAmount, traits, args);

        assertEq(filledMaking, makingAmount);
        assertEq(filledTaking, takingAmount, "0% fee requires exact net takingAmount");
        assertEq(weth.balanceOf(maker), takingAmount);
        assertEq(weth.balanceOf(SAFE), 0, "Safe receives 0 at 0% fee");
        assertEq(weth.balanceOf(address(feeTaker)), 0);
    }

    function test_FeeIncrease_RequiresSafeApprovalAnd48hCooldownAndRelease() public {
        // 1. Unauthorized cannot request.
        vm.prank(attacker);
        vm.expectRevert(AchFeeTakerV2.Unauthorized.selector);
        feeTaker.requestFeeChange(250);

        // 2. Above 0.50% cap (501) always reverts.
        vm.prank(DEPLOYER);
        vm.expectRevert(AchFeeTakerV2.FeeTooHigh.selector);
        feeTaker.requestFeeChange(501);

        // 3. Deployer requests increase to 0.50% (500).
        vm.prank(DEPLOYER);
        feeTaker.requestFeeChange(500);
        assertEq(feeTaker.protocolFee1e5(), 10, "fee must NOT increase on request");

        // 4. Cannot release before Safe approves — even after 100 days.
        vm.warp(block.timestamp + 100 days);
        vm.prank(DEPLOYER);
        vm.expectRevert(AchFeeTakerV2.FeeIncreaseNotApproved.selector);
        feeTaker.releaseFeeIncrease();

        // 5. Deployer CANNOT approve its own request (strictly Safe onlyOwner).
        vm.prank(DEPLOYER);
        vm.expectRevert();
        feeTaker.approveFeeIncrease(500);

        // 6. Safe calling approve with mismatched expected fee reverts (front-run guard).
        vm.prank(SAFE);
        vm.expectRevert(AchFeeTakerV2.ProposedFeeMismatch.selector);
        feeTaker.approveFeeIncrease(250);

        // 7. Safe approves unlock -> starts 48h cooldown.
        uint256 approveTs = block.timestamp;
        vm.prank(SAFE);
        feeTaker.approveFeeIncrease(500);

        (,,,, uint16 pendingFee,, uint48 approvedAt, uint48 unlockAt, bool active) = feeTaker.feeConfig();
        assertTrue(active);
        assertEq(pendingFee, 500);
        assertEq(approvedAt, approveTs);
        assertEq(unlockAt, approveTs + 48 hours);

        // Double approval reverts.
        vm.prank(SAFE);
        vm.expectRevert(AchFeeTakerV2.FeeIncreaseAlreadyApproved.selector);
        feeTaker.approveFeeIncrease(500);

        // 8. Cannot release 1 second before 48h elapses.
        vm.warp(approveTs + 48 hours - 1);
        vm.prank(SAFE);
        vm.expectRevert(AchFeeTakerV2.TimelockNotElapsed.selector);
        feeTaker.releaseFeeIncrease();

        // 9. Attacker cannot release even after 48h.
        vm.warp(approveTs + 48 hours);
        vm.prank(attacker);
        vm.expectRevert(AchFeeTakerV2.Unauthorized.selector);
        feeTaker.releaseFeeIncrease();

        // 10. Release succeeds at exact 48h mark!
        vm.prank(DEPLOYER);
        feeTaker.releaseFeeIncrease();
        assertEq(feeTaker.protocolFee1e5(), 500);
        assertEq(feeTaker.protocolFeeBps(), 50);
        assertEq(feeTaker.feeConfigVersion(), 2);

        // Pending state cleared; re-release reverts.
        vm.prank(SAFE);
        vm.expectRevert(AchFeeTakerV2.NoPendingFeeIncrease.selector);
        feeTaker.releaseFeeIncrease();

        // 11. Fill now collects exact 0.50% to Safe and delivers exact net to maker.
        uint256 makingAmount = 2_000e6;
        uint256 takingAmount = 1 ether;
        (IOrderMixin.Order memory order, bytes memory ext) =
            _buildV2PublicOrder(3, makingAmount, takingAmount, 10, false);
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        vm.prank(publicBot);
        (uint256 filledMaking, uint256 filledTaking,) =
            lop.fillOrderArgs(order, r, vs, makingAmount, traits, args);

        assertEq(filledMaking, makingAmount);
        assertEq(filledTaking, 1.005 ether);
        assertEq(weth.balanceOf(maker), 1 ether);
        assertEq(weth.balanceOf(SAFE), 0.005 ether);
        assertEq(weth.balanceOf(address(feeTaker)), 0);

        // 12. Lowering back from 0.50% -> 0.01% is immediate again!
        vm.prank(DEPLOYER);
        feeTaker.decreaseFee(10);
        assertEq(feeTaker.protocolFee1e5(), 10);
        assertEq(feeTaker.feeConfigVersion(), 3);
    }

    function test_OverwritingApprovedRequest_ResetsApprovalAndCooldown() public {
        vm.prank(DEPLOYER);
        feeTaker.requestFeeChange(100);

        vm.prank(SAFE);
        feeTaker.approveFeeIncrease(100);

        vm.warp(block.timestamp + 47 hours);

        // Deployer tries to swap the approved 0.10% request to 0.50% right before unlock:
        // must clear Safe approval and reset unlockAt to 0!
        vm.prank(DEPLOYER);
        feeTaker.requestFeeChange(500);

        (,,,, uint16 pendingFee,, uint48 approvedAt, uint48 unlockAt, bool active) = feeTaker.feeConfig();
        assertTrue(active);
        assertEq(pendingFee, 500);
        assertEq(approvedAt, 0);
        assertEq(unlockAt, 0);

        vm.warp(block.timestamp + 10 hours);
        vm.prank(DEPLOYER);
        vm.expectRevert(AchFeeTakerV2.FeeIncreaseNotApproved.selector);
        feeTaker.releaseFeeIncrease();
    }

    function test_ImmediateDecrease_CancelsPendingIncrease() public {
        vm.prank(DEPLOYER);
        feeTaker.requestFeeChange(200);
        vm.prank(SAFE);
        feeTaker.approveFeeIncrease(200);

        vm.prank(DEPLOYER);
        feeTaker.requestFeeChange(5); // immediate decrease cancels pending 200

        assertEq(feeTaker.protocolFee1e5(), 5);
        (,,,,,,,, bool active) = feeTaker.feeConfig();
        assertFalse(active);

        vm.warp(block.timestamp + 48 hours);
        vm.prank(SAFE);
        vm.expectRevert(AchFeeTakerV2.NoPendingFeeIncrease.selector);
        feeTaker.releaseFeeIncrease();
    }

    function test_CancelFeeIncrease_AndSetFeeProposer() public {
        vm.prank(DEPLOYER);
        feeTaker.requestFeeChange(150);

        vm.prank(SAFE);
        feeTaker.cancelFeeIncrease();
        (,,,,,,,, bool active) = feeTaker.feeConfig();
        assertFalse(active);

        address newProposer = makeAddr("newProposer");
        vm.prank(DEPLOYER);
        vm.expectRevert();
        feeTaker.setFeeProposer(newProposer);

        vm.prank(SAFE);
        feeTaker.setFeeProposer(newProposer);
        assertEq(feeTaker.feeProposer(), newProposer);

        // Old deployer loses proposer permissions immediately.
        vm.prank(DEPLOYER);
        vm.expectRevert(AchFeeTakerV2.Unauthorized.selector);
        feeTaker.requestFeeChange(0);

        vm.prank(newProposer);
        feeTaker.requestFeeChange(0);
        assertEq(feeTaker.protocolFee1e5(), 0);
    }

    function test_TakingAmountMode_AndUnwrapWeth_Parity() public {
        // Fill specifying takingAmount (`isMakingAmount = false`) + WETH unwrap -> native ETH.
        uint256 makingAmount = 2_000e6;
        uint256 takingAmount = 1 ether;
        (IOrderMixin.Order memory order, bytes memory ext) =
            _buildV2PublicOrder(4, makingAmount, takingAmount, 10, true);
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(false, ext);

        uint256 grossTaking = 1.0001 ether;
        uint256 makerEthBefore = maker.balance;
        uint256 safeEthBefore = SAFE.balance;

        vm.prank(publicBot);
        (uint256 filledMaking, uint256 filledTaking,) =
            lop.fillOrderArgs(order, r, vs, grossTaking, traits, args);

        assertEq(filledMaking, makingAmount);
        assertEq(filledTaking, grossTaking);
        assertEq(maker.balance - makerEthBefore, takingAmount);
        assertEq(SAFE.balance - safeEthBefore, 0.0001 ether);
        assertEq(address(feeTaker).balance, 0);
        assertEq(weth.balanceOf(address(feeTaker)), 0);
    }

    function testFuzz_AllFeesInRange_0To500_GuaranteeMakerNetAndZeroDust(uint16 fee1e5, uint64 rawTake) public {
        fee1e5 = uint16(bound(fee1e5, 0, 500));
        uint256 takingAmount = bound(uint256(rawTake), 1e4, 50 ether);
        uint256 makingAmount = 1_000e6;

        // Deploy fresh instance at the fuzzed fee.
        AchFeeTakerV2 ft = new AchFeeTakerV2(
            address(lop), IERC20(address(0)), address(weth), SAFE, DEPLOYER, fee1e5
        );

        bytes memory ext = _buildAchFeeExtension(address(ft), SAFE, 10, hex"00", "");
        IOrderMixin.Order memory order = IOrderMixin.Order({
            salt: _saltWithExtension(uint96(fee1e5) + 100, ext),
            maker: _wrapAddr(maker),
            receiver: _wrapAddr(address(ft)),
            makerAsset: _wrapAddr(address(usdc)),
            takerAsset: _wrapAddr(address(weth)),
            makingAmount: makingAmount,
            takingAmount: takingAmount,
            makerTraits: _buildMakerTraits(uint40(block.timestamp + 1 days), 0, 0, true, true, true, true, true, false)
        });
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        uint256 makerBefore = weth.balanceOf(maker);
        uint256 safeBefore = weth.balanceOf(SAFE);

        vm.prank(publicBot);
        (, uint256 filledTaking,) = lop.fillOrderArgs(order, r, vs, makingAmount, traits, args);

        uint256 makerGot = weth.balanceOf(maker) - makerBefore;
        uint256 safeGot = weth.balanceOf(SAFE) - safeBefore;
        uint256 expectedGross = takingAmount.mulDiv(100_000 + uint256(fee1e5), 100_000, Math.Rounding.Ceil);
        uint256 expectedFee = expectedGross.mulDiv(uint256(fee1e5), 100_000 + uint256(fee1e5));

        assertEq(filledTaking, expectedGross);
        assertEq(safeGot, expectedFee);
        assertGe(makerGot, takingAmount, "maker must NEVER receive less than signed net takingAmount");
        assertEq(makerGot + safeGot, filledTaking, "100% of takingAmount must be distributed");
        assertEq(weth.balanceOf(address(ft)), 0, "zero resting balance");
    }
}
