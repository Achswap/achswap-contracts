// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "@1inch/solidity-utils/contracts/interfaces/IWETH.sol";
import {Address} from "@1inch/solidity-utils/contracts/libraries/AddressLib.sol";

import {AchLimitOrderProtocol} from "../src/AchLimitOrderProtocol.sol";
import {AchFeeTaker} from "../src/AchFeeTaker.sol";
import {AchLimitFiller} from "../src/AchLimitFiller.sol";
import {IOrderMixin} from "../src/vendor/1inch/interfaces/IOrderMixin.sol";
import {MakerTraits} from "../src/vendor/1inch/libraries/MakerTraitsLib.sol";
import {TakerTraits} from "../src/vendor/1inch/libraries/TakerTraitsLib.sol";
import {OrderLib} from "../src/vendor/1inch/OrderLib.sol";
import {FeeTaker} from "../src/vendor/1inch/extensions/FeeTaker.sol";
import {LimitOrderTestHelper} from "./helpers/LimitOrderTestHelper.sol";

contract MockERC20 is ERC20 {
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

contract MockWETH is ERC20, IWETH {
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

contract MockFeeOnTransferERC20 is ERC20 {
    constructor() ERC20("Tax Token", "TAX") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 tax = value / 100; // 1% transfer tax
            super._update(from, address(0xdead), tax);
            super._update(from, to, value - tax);
        } else {
            super._update(from, to, value);
        }
    }
}

contract MockRouter {
    function swap(
        IERC20 tokenIn,
        uint256 amountIn,
        IERC20 tokenOut,
        uint256 amountOut,
        address recipient
    ) external {
        require(tokenIn.transferFrom(msg.sender, address(this), amountIn), "pull fail");
        require(tokenOut.transfer(recipient, amountOut), "push fail");
    }

    function swapPartialInput(
        IERC20 tokenIn,
        uint256 spendIn,
        IERC20 tokenOut,
        uint256 amountOut,
        address recipient
    ) external {
        require(tokenIn.transferFrom(msg.sender, address(this), spendIn), "pull fail");
        require(tokenOut.transfer(recipient, amountOut), "push fail");
    }

    function revertBomb() external pure {
        assembly {
            revert(0x80, 65536) // 64 KB zero-filled return-data bomb
        }
    }
}

contract MockEip1271Wallet {
    address public immutable signer;
    bytes4 private constant MAGIC = 0x1626ba7e;

    constructor(address signer_) {
        signer = signer_;
    }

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

contract LimitOrdersUnitTest is LimitOrderTestHelper {
    address internal constant SAFE = 0x0dbd33291b0bc85e75465d0d7F261b4cF758BCf0;
    address internal constant DEPLOYER = 0x5820cdcEE868F395eB26fA9b00123f4b7530DC11;

    uint256 internal constant MAKER_PK = 0xA11CE;
    address internal maker;
    address internal keeper = makeAddr("fallbackKeeper1");
    address internal keeper2 = makeAddr("fallbackKeeper2");
    address internal operator = DEPLOYER;
    address internal surplusSink = makeAddr("surplusSink");
    address internal publicBot1 = makeAddr("publicBot1");
    address internal publicBot2 = makeAddr("publicBot2");
    address internal publicBot3 = makeAddr("publicBot3");
    address internal attacker = makeAddr("attacker");

    MockERC20 internal usdc;
    MockWETH internal weth;
    MockRouter internal achExecutor;
    MockRouter internal kyberRouter;
    MockRouter internal lifiForbidden;

    AchLimitOrderProtocol internal lop;
    AchFeeTaker internal feeTaker;
    AchLimitFiller internal filler;

    function setUp() public {
        maker = vm.addr(MAKER_PK);

        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockWETH();
        achExecutor = new MockRouter();
        kyberRouter = new MockRouter();
        lifiForbidden = new MockRouter();

        vm.prank(DEPLOYER);
        lop = new AchLimitOrderProtocol(IWETH(address(weth)), SAFE);

        vm.prank(DEPLOYER);
        feeTaker = new AchFeeTaker(address(lop), IERC20(address(0)), address(weth), SAFE);

        address[] memory initialKeepers = new address[](2);
        initialKeepers[0] = keeper;
        initialKeepers[1] = keeper2;

        vm.prank(DEPLOYER);
        filler = new AchLimitFiller(
            address(lop), address(achExecutor), address(kyberRouter), initialKeepers, operator, SAFE
        );

        // Fund maker, public bots, and mock routers.
        usdc.mint(maker, 1_000_000e6);
        vm.deal(publicBot1, 100 ether);
        vm.deal(publicBot2, 100 ether);
        vm.deal(publicBot3, 100 ether);
        vm.deal(address(achExecutor), 100 ether);
        vm.deal(address(kyberRouter), 100 ether);
        vm.deal(address(lifiForbidden), 100 ether);

        vm.prank(publicBot1);
        weth.deposit{value: 50 ether}();
        vm.prank(publicBot2);
        weth.deposit{value: 50 ether}();
        vm.prank(publicBot3);
        weth.deposit{value: 50 ether}();
        vm.prank(address(achExecutor));
        weth.deposit{value: 50 ether}();
        vm.prank(address(kyberRouter));
        weth.deposit{value: 50 ether}();
        vm.prank(address(lifiForbidden));
        weth.deposit{value: 50 ether}();

        // Maker approves ONLY audited LOP v4 (never filler, never keeper, never routers).
        vm.prank(maker);
        usdc.approve(address(lop), type(uint256).max);
    }

    function test_AtomicSafeOwnership_AndRenounceDisabled() public {
        assertEq(lop.owner(), SAFE);
        assertEq(feeTaker.owner(), SAFE);
        assertEq(filler.owner(), SAFE);

        vm.prank(SAFE);
        vm.expectRevert(AchLimitOrderProtocol.RenounceOwnershipDisabled.selector);
        lop.renounceOwnership();

        vm.prank(SAFE);
        vm.expectRevert(AchFeeTaker.RenounceOwnershipDisabled.selector);
        feeTaker.renounceOwnership();

        vm.prank(SAFE);
        vm.expectRevert(AchLimitFiller.RenounceOwnershipDisabled.selector);
        filler.renounceOwnership();

        // Deployer has zero owner privileges from block 0.
        vm.prank(DEPLOYER);
        vm.expectRevert();
        lop.pause();

        // M-03: AchFeeTaker enforces Ownable2Step (transferOwnership does NOT change owner until acceptOwnership).
        address newSafe = makeAddr("newSafe");
        vm.prank(SAFE);
        feeTaker.transferOwnership(newSafe);
        assertEq(feeTaker.owner(), SAFE, "owner stays SAFE until 2nd step");
        assertEq(feeTaker.pendingOwner(), newSafe);
        vm.prank(newSafe);
        feeTaker.acceptOwnership();
        assertEq(feeTaker.owner(), newSafe);
        // Restore SAFE for cleanliness.
        vm.prank(newSafe);
        feeTaker.transferOwnership(SAFE);
        vm.prank(SAFE);
        feeTaker.acceptOwnership();
        assertEq(feeTaker.owner(), SAFE);
    }

    function test_PermissionlessPublicFill_T0_PaysExact005BpsToSafe() public {
        uint256 makingAmount = 2_000e6; // 2,000 USDC
        uint256 takingAmount = 1 ether; // 1.0000 WETH net to maker
        uint40 expiry = uint40(block.timestamp + 1 days);

        (IOrderMixin.Order memory order, bytes memory extension) = _buildPublicAchOrder(
            1, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            makingAmount, takingAmount, expiry, 0, false, ""
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, extension);

        // Random unknown EOA fills at t = 0s with zero whitelist / zero access token.
        vm.startPrank(publicBot1);
        weth.approve(address(lop), type(uint256).max);
        (uint256 filledMaking, uint256 filledTaking,) =
            lop.fillOrderArgs(order, r, vs, makingAmount, traits, args);
        vm.stopPrank();

        uint256 expectedFee = 0.0005 ether; // 0.05% of 1 ether
        assertEq(filledMaking, makingAmount);
        assertEq(filledTaking, takingAmount + expectedFee);
        assertEq(weth.balanceOf(maker), takingAmount, "maker must receive exact net takingAmount");
        assertEq(weth.balanceOf(SAFE), expectedFee, "Safe must receive exact 0.05%");
        assertEq(weth.balanceOf(address(feeTaker)), 0, "FeeTaker must hold 0 at rest");
        assertEq(usdc.balanceOf(publicBot1), makingAmount);
    }

    function test_FeeStripOrTamperAttempt_RevertsInvalidExtensionHash() public {
        uint256 makingAmount = 2_000e6;
        uint256 takingAmount = 1 ether;
        uint40 expiry = uint40(block.timestamp + 1 days);

        (IOrderMixin.Order memory order,) = _buildPublicAchOrder(
            2, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            makingAmount, takingAmount, expiry, 0, false, ""
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);

        // Attack 1: strip extension completely.
        vm.startPrank(attacker);
        weth.approve(address(lop), type(uint256).max);
        vm.expectRevert(OrderLib.MissingOrderExtension.selector);
        lop.fillOrder(order, r, vs, makingAmount, TakerTraits.wrap(_TAKER_MAKER_AMOUNT_FLAG));

        // Attack 2: forge extension with 0% fee (or redirect fee to attacker).
        bytes memory forgedExt = _buildAchFeeExtension(address(feeTaker), attacker, 0, hex"00", "");
        (TakerTraits forgedTraits, bytes memory forgedArgs) = _buildPublicTakerArgs(true, forgedExt);
        vm.expectRevert(OrderLib.InvalidExtensionHash.selector);
        lop.fillOrderArgs(order, r, vs, makingAmount, forgedTraits, forgedArgs);
        vm.stopPrank();
    }

    function test_PartialFills_MultiStep_AndRoundingFavorsMaker() public {
        // Odd numbers to stress ceil/floor rounding across 3 separate public bots.
        uint256 makingAmount = 1_000e6;
        uint256 takingAmount = 1_000_000_000_000_000_003; // prime-ish wei
        uint40 expiry = uint40(block.timestamp + 7 days);

        (IOrderMixin.Order memory order, bytes memory extension) = _buildPublicAchOrder(
            3, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            makingAmount, takingAmount, expiry, 0, false, ""
        );
        (bytes32 r, bytes32 vs, bytes32 orderHash) =
            _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, extension);

        // Chunk 1: 333 USDC by publicBot1
        vm.startPrank(publicBot1);
        weth.approve(address(lop), type(uint256).max);
        lop.fillOrderArgs(order, r, vs, 333e6, traits, args);
        vm.stopPrank();
        assertEq(lop.remainingInvalidatorForOrder(maker, orderHash), 667e6);

        // Chunk 2: 333 USDC by publicBot2
        vm.startPrank(publicBot2);
        weth.approve(address(lop), type(uint256).max);
        lop.fillOrderArgs(order, r, vs, 333e6, traits, args);
        vm.stopPrank();
        assertEq(lop.remainingInvalidatorForOrder(maker, orderHash), 334e6);

        // Chunk 3: 334 USDC by publicBot3
        vm.startPrank(publicBot3);
        weth.approve(address(lop), type(uint256).max);
        lop.fillOrderArgs(order, r, vs, 334e6, traits, args);
        vm.stopPrank();

        assertGe(weth.balanceOf(maker), takingAmount, "maker must NEVER lose 1 wei to partial rounding");
        assertGt(weth.balanceOf(SAFE), 0, "Safe must collect 0.05% across partial fills");
        assertEq(weth.balanceOf(address(feeTaker)), 0, "FeeTaker resting balance must be 0");

        // Chunk 4 must revert (already fully filled).
        vm.prank(publicBot1);
        vm.expectRevert(IOrderMixin.InvalidatedOrder.selector);
        lop.fillOrderArgs(order, r, vs, 1e6, traits, args);
    }

    function test_SingleCancel_And_EpochBulkCancel() public {
        uint40 expiry = uint40(block.timestamp + 1 days);
        (IOrderMixin.Order memory o1, bytes memory ext1) = _buildPublicAchOrder(
            10, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            500e6, 0.25 ether, expiry, 0, false, ""
        );
        (IOrderMixin.Order memory o2, bytes memory ext2) = _buildPublicAchOrder(
            11, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            500e6, 0.25 ether, expiry, 0, false, ""
        );
        (IOrderMixin.Order memory o3, bytes memory ext3) = _buildPublicAchOrder(
            12, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            500e6, 0.25 ether, expiry, 0, false, ""
        );

        (bytes32 r1, bytes32 vs1, bytes32 h1) = _signOrderCompact(IOrderMixin(address(lop)), o1, MAKER_PK);
        (bytes32 r2, bytes32 vs2,) = _signOrderCompact(IOrderMixin(address(lop)), o2, MAKER_PK);
        (bytes32 r3, bytes32 vs3,) = _signOrderCompact(IOrderMixin(address(lop)), o3, MAKER_PK);

        // Single on-chain cancel of o1.
        vm.prank(maker);
        lop.cancelOrder(o1.makerTraits, h1);

        vm.startPrank(publicBot1);
        weth.approve(address(lop), type(uint256).max);
        (TakerTraits t1, bytes memory a1) = _buildPublicTakerArgs(true, ext1);
        vm.expectRevert(IOrderMixin.InvalidatedOrder.selector);
        lop.fillOrderArgs(o1, r1, vs1, 500e6, t1, a1);
        vm.stopPrank();

        // 1-tx bulk "Cancel All" via increaseEpoch(0) invalidates BOTH o2 and o3 immediately.
        vm.prank(maker);
        lop.increaseEpoch(0);
        assertEq(lop.epoch(maker, 0), 1);

        vm.startPrank(publicBot1);
        (TakerTraits t2, bytes memory a2) = _buildPublicTakerArgs(true, ext2);
        vm.expectRevert(IOrderMixin.WrongSeriesNonce.selector);
        lop.fillOrderArgs(o2, r2, vs2, 500e6, t2, a2);

        (TakerTraits t3, bytes memory a3) = _buildPublicTakerArgs(true, ext3);
        vm.expectRevert(IOrderMixin.WrongSeriesNonce.selector);
        lop.fillOrderArgs(o3, r3, vs3, 500e6, t3, a3);
        vm.stopPrank();

        // New order signed at epoch = 1 fills cleanly.
        (IOrderMixin.Order memory oNew, bytes memory extNew) = _buildPublicAchOrder(
            13, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            500e6, 0.25 ether, expiry, 1, false, ""
        );
        (bytes32 rn, bytes32 vsn,) = _signOrderCompact(IOrderMixin(address(lop)), oNew, MAKER_PK);
        (TakerTraits tn, bytes memory an) = _buildPublicTakerArgs(true, extNew);
        vm.prank(publicBot1);
        lop.fillOrderArgs(oNew, rn, vsn, 500e6, tn, an);
        assertEq(weth.balanceOf(maker), 0.25 ether);
    }

    function test_Expiration_And_EmergencyPauseAllowsCancels() public {
        uint40 expiry = uint40(block.timestamp + 1 hours);
        (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
            20, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            1_000e6, 0.5 ether, expiry, 0, false, ""
        );
        (bytes32 r, bytes32 vs, bytes32 h) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        // Safe pauses LOP -> fill blocked, maker cancel STILL works!
        vm.prank(SAFE);
        lop.pause();

        vm.startPrank(publicBot1);
        weth.approve(address(lop), type(uint256).max);
        vm.expectRevert();
        lop.fillOrderArgs(order, r, vs, 1_000e6, traits, args);
        vm.stopPrank();

        vm.prank(maker);
        lop.cancelOrder(order.makerTraits, h);

        vm.prank(SAFE);
        lop.unpause();

        // Separate order tests expiry.
        (IOrderMixin.Order memory expOrder, bytes memory expExt) = _buildPublicAchOrder(
            21, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            1_000e6, 0.5 ether, expiry, 0, false, ""
        );
        (bytes32 re, bytes32 vse,) = _signOrderCompact(IOrderMixin(address(lop)), expOrder, MAKER_PK);
        (TakerTraits te, bytes memory ae) = _buildPublicTakerArgs(true, expExt);
        vm.warp(expiry + 1);
        vm.prank(publicBot1);
        vm.expectRevert(IOrderMixin.OrderExpired.selector);
        lop.fillOrderArgs(expOrder, re, vse, 1_000e6, te, ae);
    }

    function test_WethUnwrapNativeEthPayout_PaysSafeAndMakerInEth() public {
        uint256 makingAmount = 2_000e6;
        uint256 takingAmount = 1 ether;
        uint40 expiry = uint40(block.timestamp + 1 days);

        (IOrderMixin.Order memory order, bytes memory extension) = _buildPublicAchOrder(
            30, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            makingAmount, takingAmount, expiry, 0, true, "" // unwrapWeth = true
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, extension);

        uint256 makerEthBefore = maker.balance;
        uint256 safeEthBefore = SAFE.balance;

        vm.startPrank(publicBot1);
        weth.approve(address(lop), type(uint256).max);
        lop.fillOrderArgs(order, r, vs, makingAmount, traits, args);
        vm.stopPrank();

        assertEq(maker.balance - makerEthBefore, 1 ether, "maker receives exact 1.0 ETH");
        assertEq(SAFE.balance - safeEthBefore, 0.0005 ether, "Safe receives exact 0.05% ETH");
        assertEq(address(feeTaker).balance, 0, "FeeTaker holds 0 ETH at rest");
    }

    function test_WhitelistedOrder_BlocksNonWhitelistedTaker() public {
        bytes memory wl = abi.encodePacked(uint8(1), bytes10(uint80(uint160(publicBot2))));
        bytes memory ext = _buildAchFeeExtension(address(feeTaker), SAFE, ACH_FEE_1E5, wl, "");
        IOrderMixin.Order memory order = IOrderMixin.Order({
            salt: _saltWithExtension(31, ext),
            maker: Address.wrap(uint256(uint160(maker))),
            receiver: Address.wrap(uint256(uint160(address(feeTaker)))),
            makerAsset: Address.wrap(uint256(uint160(address(usdc)))),
            takerAsset: Address.wrap(uint256(uint160(address(weth)))),
            makingAmount: 1_000e6,
            takingAmount: 0.5 ether,
            makerTraits: _buildMakerTraits(
                uint40(block.timestamp + 1 days), 0, 0, true, true, true, true, true, false
            )
        });
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        (TakerTraits traits, bytes memory args) = _buildPublicTakerArgs(true, ext);

        vm.startPrank(publicBot1);
        weth.approve(address(lop), type(uint256).max);
        vm.expectRevert(FeeTaker.OnlyWhitelistOrAccessToken.selector);
        lop.fillOrderArgs(order, r, vs, 1_000e6, traits, args);
        vm.stopPrank();

        vm.startPrank(publicBot2);
        weth.approve(address(lop), type(uint256).max);
        lop.fillOrderArgs(order, r, vs, 1_000e6, traits, args);
        vm.stopPrank();
        assertEq(weth.balanceOf(maker), 0.5 ether);
    }

    // ── AchLimitFiller Security & Execution Tests ────────────────────────────

    function test_Filler_AtomicFlashFill_AchAndKyber_ZeroRestingState() public {
        uint256 makingAmount = 2_000e6;
        uint256 takingAmount = 1 ether;
        uint40 expiry = uint40(block.timestamp + 1 days);

        // 1) Fill via ACH_ROUTE_EXECUTOR
        (IOrderMixin.Order memory o1, bytes memory ext1) = _buildPublicAchOrder(
            40, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            makingAmount, takingAmount, expiry, 0, false, ""
        );
        (bytes32 r1, bytes32 vs1,) = _signOrderCompact(IOrderMixin(address(lop)), o1, MAKER_PK);

        bytes memory swapData1 = abi.encodeCall(
            MockRouter.swap, (usdc, makingAmount, weth, 1.001 ether, address(filler))
        );
        vm.prank(keeper);
        (,, , uint256 surplus1) = filler.fillOrder(
            AchLimitFiller.FillParams({
                order: o1,
                r: r1,
                vs: vs1,
                amount: makingAmount,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext1,
                swapTarget: address(achExecutor),
                swapCalldata: swapData1,
                minSurplus: 0.0004 ether,
                surplusRecipient: surplusSink
            })
        );

        assertEq(surplus1, 0.0005 ether); // 1.001 - 1.0005 (maker + 0.05% fee)
        assertEq(weth.balanceOf(maker), 1 ether);
        assertEq(weth.balanceOf(SAFE), 0.0005 ether);
        assertEq(weth.balanceOf(surplusSink), 0.0005 ether);
        assertEq(weth.balanceOf(address(filler)), 0, "filler must hold 0 WETH");
        assertEq(usdc.balanceOf(address(filler)), 0, "filler must hold 0 USDC");
        assertEq(usdc.allowance(address(filler), address(achExecutor)), 0, "0 router allowance");
        assertEq(weth.allowance(address(filler), address(lop)), 0, "0 LOP allowance");

        // 2) Fill via KYBER_ROUTER
        (IOrderMixin.Order memory o2, bytes memory ext2) = _buildPublicAchOrder(
            41, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            makingAmount, takingAmount, expiry, 0, false, ""
        );
        (bytes32 r2, bytes32 vs2,) = _signOrderCompact(IOrderMixin(address(lop)), o2, MAKER_PK);
        bytes memory swapData2 = abi.encodeCall(
            MockRouter.swap, (usdc, makingAmount, weth, 1.0008 ether, address(filler))
        );
        vm.prank(keeper);
        (,,, uint256 surplus2) = filler.fillOrder(
            AchLimitFiller.FillParams({
                order: o2,
                r: r2,
                vs: vs2,
                amount: makingAmount,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext2,
                swapTarget: address(kyberRouter),
                swapCalldata: swapData2,
                minSurplus: 0.0002 ether,
                surplusRecipient: surplusSink
            })
        );
        assertEq(surplus2, 0.0003 ether);
        assertEq(usdc.allowance(address(filler), address(kyberRouter)), 0);
        assertEq(weth.allowance(address(filler), address(lop)), 0);
    }

    function test_Filler_RejectsUnauthorizedTarget_LikeLiFiOrArbitrary() public {
        (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
            50, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            1_000e6, 0.5 ether, uint40(block.timestamp + 1 days), 0, false, ""
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        bytes memory swapData = abi.encodeCall(
            MockRouter.swap, (usdc, 1_000e6, weth, 0.6 ether, address(filler))
        );

        vm.prank(keeper);
        vm.expectRevert(AchLimitFiller.TargetNotAllowed.selector);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 1_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(lifiForbidden),
                swapCalldata: swapData,
                minSurplus: 0,
                surplusRecipient: surplusSink
            })
        );
    }

    function test_Filler_RejectsNonKeeper_AndDirectCallbackHijack() public {
        (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
            51, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            1_000e6, 0.5 ether, uint40(block.timestamp + 1 days), 0, false, ""
        );
        (bytes32 r, bytes32 vs, bytes32 orderHash) =
            _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);
        bytes memory swapData = abi.encodeCall(
            MockRouter.swap, (usdc, 1_000e6, weth, 0.6 ether, address(filler))
        );

        // Non-keeper calling fillOrder -> reverts OnlyKeeper.
        vm.prank(attacker);
        vm.expectRevert(AchLimitFiller.OnlyKeeper.selector);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 1_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: swapData,
                minSurplus: 0,
                surplusRecipient: attacker
            })
        );

        // Direct call to takerInteraction -> reverts OnlyLimitOrderProtocol.
        vm.prank(attacker);
        vm.expectRevert(AchLimitFiller.OnlyLimitOrderProtocol.selector);
        filler.takerInteraction(order, ext, orderHash, attacker, 1_000e6, 0.5 ether, 1_000e6, "");

        // Attacker tries hijacking AchLimitFiller as takerInteraction callback inside their OWN fillOrderArgs!
        bytes memory hijackInteraction = abi.encodePacked(address(filler), address(achExecutor), swapData);
        uint256 rawTraits = _TAKER_MAKER_AMOUNT_FLAG
            | _TAKER_ARGS_HAS_TARGET
            | (ext.length << _TAKER_EXT_LEN_OFFSET)
            | (hijackInteraction.length << _TAKER_INT_LEN_OFFSET);
        bytes memory hijackArgs = abi.encodePacked(address(filler), ext, hijackInteraction);

        vm.prank(attacker);
        vm.expectRevert(AchLimitFiller.OnlySelfTaker.selector);
        lop.fillOrderArgs(order, r, vs, 1_000e6, TakerTraits.wrap(rawTraits), hijackArgs);
    }

    function test_Filler_InsufficientSurplus_AndPreExistingDustIsolation() public {
        // Pre-seed accidental dust directly into filler BEFORE fill.
        vm.prank(publicBot1);
        weth.transfer(address(filler), 1 ether);

        (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
            52, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            2_000e6, 1 ether, uint40(block.timestamp + 1 days), 0, false, ""
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);

        // Router outputs exact 1.0005 ether (0 surplus) — pre-existing 1 WETH dust MUST NOT spoof minSurplus!
        bytes memory zeroSurplusSwap = abi.encodeCall(
            MockRouter.swap, (usdc, 2_000e6, weth, 1.0005 ether, address(filler))
        );
        vm.prank(keeper);
        vm.expectRevert(AchLimitFiller.InsufficientSurplus.selector);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 2_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: zeroSurplusSwap,
                minSurplus: 0.0001 ether,
                surplusRecipient: surplusSink
            })
        );

        // Profitable fill sweeps ONLY the new surplus (0.0005), NOT the pre-existing 1 WETH dust.
        bytes memory profitableSwap = abi.encodeCall(
            MockRouter.swap, (usdc, 2_000e6, weth, 1.001 ether, address(filler))
        );
        vm.prank(keeper);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 2_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: profitableSwap,
                minSurplus: 0.0004 ether,
                surplusRecipient: surplusSink
            })
        );
        assertEq(weth.balanceOf(surplusSink), 0.0005 ether, "only new surplus swept");
        assertEq(weth.balanceOf(address(filler)), 1 ether, "pre-existing dust untouched by keeper");

        // Only Safe can rescue pre-existing dust.
        vm.prank(keeper);
        vm.expectRevert();
        filler.rescueTokens(weth, keeper, 1 ether);

        vm.prank(SAFE);
        filler.rescueTokens(weth, SAFE, 1 ether);
        assertEq(weth.balanceOf(address(filler)), 0);
    }

    function test_Filler_SafeCanRotateOrPauseKeeper_AndRevertBombIsCapped() public {
        (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
            53, maker, address(feeTaker), SAFE, address(usdc), address(weth),
            1_000e6, 0.5 ether, uint40(block.timestamp + 1 days), 0, false, ""
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);

        // Return-data bomb (64 KB) is capped to 512 bytes cleanly.
        bytes memory bombData = abi.encodeCall(MockRouter.revertBomb, ());
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AchLimitFiller.SwapCallFailed.selector, new bytes(512)));
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 1_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: bombData,
                minSurplus: 0,
                surplusRecipient: surplusSink
            })
        );

        // H-02: Containment operator can IMMEDIATELY remove a compromised keeper & pause (1 tx, no Safe delay),
        // but operator can NEVER add a keeper, unpause, or rescue tokens!
        vm.prank(operator);
        filler.removeKeeper(keeper);
        assertFalse(filler.isKeeper(keeper));
        assertTrue(filler.isKeeper(keeper2));

        bytes memory okSwap = abi.encodeCall(
            MockRouter.swap, (usdc, 1_000e6, weth, 0.6 ether, address(filler))
        );
        vm.prank(keeper);
        vm.expectRevert(AchLimitFiller.OnlyKeeper.selector);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 1_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: okSwap,
                minSurplus: 0,
                surplusRecipient: surplusSink
            })
        );

        // Operator pauses -> even keeper2 is blocked immediately.
        vm.prank(operator);
        filler.pause();
        vm.prank(keeper2);
        vm.expectRevert(AchLimitFiller.ContractPaused.selector);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 1_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: okSwap,
                minSurplus: 0,
                surplusRecipient: surplusSink
            })
        );

        // Operator CANNOT addKeeper or unpause (strictly Safe only).
        vm.prank(operator);
        vm.expectRevert();
        filler.addKeeper(attacker);

        vm.prank(operator);
        vm.expectRevert();
        filler.unpause();

        // Safe unpauses -> keeper2 fills cleanly!
        vm.prank(SAFE);
        filler.unpause();
        vm.prank(keeper2);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 1_000e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: okSwap,
                minSurplus: 0,
                surplusRecipient: surplusSink
            })
        );
        assertEq(weth.balanceOf(maker), 0.5 ether);
    }

    function test_FeeOnTransferToken_CannotDrainPreExistingDust_AndRejectsSameAsset() public {
        MockFeeOnTransferERC20 taxToken = new MockFeeOnTransferERC20();
        taxToken.mint(maker, 100_000e18);
        // M-01 regression: pre-seed 100e18 accidental TAX dust inside filler BEFORE fill.
        taxToken.mint(address(filler), 100e18);
        assertEq(taxToken.balanceOf(address(filler)), 100e18);

        vm.prank(maker);
        taxToken.approve(address(lop), type(uint256).max);

        (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
            60, maker, address(feeTaker), SAFE, address(taxToken), address(weth),
            10_000e18, 0.5 ether, uint40(block.timestamp + 1 days), 0, false, ""
        );
        (bytes32 r, bytes32 vs,) = _signOrderCompact(IOrderMixin(address(lop)), order, MAKER_PK);

        // Even though filler holds 100e18 pre-existing dust (so total balance after 1% tax would be 10,000e18),
        // `takerInteraction` measures actual delta (9,900 < 10,000) and reverts `FeeOnTransferUnsupported`!
        bytes memory swapData = abi.encodeCall(
            MockRouter.swap, (taxToken, 10_000e18, weth, 0.6 ether, address(filler))
        );
        vm.prank(keeper);
        vm.expectRevert(AchLimitFiller.FeeOnTransferUnsupported.selector);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: order,
                r: r,
                vs: vs,
                amount: 10_000e18,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: swapData,
                minSurplus: 0,
                surplusRecipient: surplusSink
            })
        );
        assertEq(taxToken.balanceOf(address(filler)), 100e18, "pre-existing FoT dust preserved 100%");

        // SameAsset order reverts upfront.
        (IOrderMixin.Order memory sameOrd, bytes memory sameExt) = _buildPublicAchOrder(
            61, maker, address(feeTaker), SAFE, address(usdc), address(usdc),
            100e6, 100e6, uint40(block.timestamp + 1 days), 0, false, ""
        );
        (bytes32 sr, bytes32 svs,) = _signOrderCompact(IOrderMixin(address(lop)), sameOrd, MAKER_PK);
        vm.prank(keeper);
        vm.expectRevert(AchLimitFiller.SameAsset.selector);
        filler.fillOrder(
            AchLimitFiller.FillParams({
                order: sameOrd,
                r: sr,
                vs: svs,
                amount: 100e6,
                isMakingAmount: true,
                skipMakerPermit: false,
                threshold: 0,
                extension: sameExt,
                swapTarget: address(achExecutor),
                swapCalldata: "",
                minSurplus: 0,
                surplusRecipient: surplusSink
            })
        );
    }

    function test_Filler_FillContractOrder_EIP1271SmartWallet() public {
        // H-01 regression: Coinbase Smart Wallet / Safe / Circle Smart Wallet EIP-1271 maker!
        MockEip1271Wallet smartWallet = new MockEip1271Wallet(maker);
        usdc.mint(address(smartWallet), 5_000e6);
        smartWallet.approveToken(usdc, address(lop), type(uint256).max);

        uint256 makingAmount = 2_000e6;
        uint256 takingAmount = 1 ether;
        (IOrderMixin.Order memory order, bytes memory ext) = _buildPublicAchOrder(
            70, address(smartWallet), address(feeTaker), SAFE, address(usdc), address(weth),
            makingAmount, takingAmount, uint40(block.timestamp + 1 days), 0, false, ""
        );
        bytes32 orderHash = lop.hashOrder(order);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(MAKER_PK, orderHash);
        bytes memory sig65 = abi.encodePacked(r, s, v);

        bytes memory swapData = abi.encodeCall(
            MockRouter.swap, (usdc, makingAmount, weth, 1.001 ether, address(filler))
        );
        vm.prank(keeper);
        (uint256 filledM, uint256 filledT, bytes32 retHash, uint256 surplus) = filler.fillContractOrder(
            AchLimitFiller.FillContractParams({
                order: order,
                signature: sig65,
                amount: makingAmount,
                isMakingAmount: true,
                skipMakerPermit: true,
                threshold: 0,
                extension: ext,
                swapTarget: address(achExecutor),
                swapCalldata: swapData,
                minSurplus: 0.0004 ether,
                surplusRecipient: surplusSink
            })
        );

        assertEq(retHash, orderHash);
        assertEq(filledM, makingAmount);
        assertEq(filledT, 1.0005 ether);
        assertEq(surplus, 0.0005 ether);
        assertEq(weth.balanceOf(address(smartWallet)), 1 ether, "smart wallet receives exact net takingAmount");
        assertEq(weth.balanceOf(SAFE), 0.0005 ether, "Safe receives exact 0.05%");
        assertEq(weth.balanceOf(address(filler)), 0);
        assertEq(usdc.allowance(address(filler), address(achExecutor)), 0);
        assertEq(weth.allowance(address(filler), address(lop)), 0);
    }
}
