// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchForteAdapterBase} from "../src/adapters/AchForteAdapterBase.sol";
import {MockERC20, MockWETH9, MockPermit2Witness} from "./mocks/BaseTestMocks.sol";

contract MockForteLPToken {
    mapping(address => bool) public isPoolAllowed;

    function setPoolAllowed(address pool, bool allowed) external {
        isPoolAllowed[pool] = allowed;
    }
}

contract MockFortePool {
    address public lpToken;
    address public xToken;
    address public yToken;
    uint256 public rateXToYBps = 15_000; // 1.5x
    uint256 public rateYToXBps = 6_600; // 0.66x
    bool public paused;
    bool public zeroOut;
    bool public shortPay;
    bool public leaveInput;
    bool public reenter;
    address public adapterToReenter;

    error EnforcedPause();
    error ZeroValueNotAllowed();
    error TransactionExpired();

    constructor(address lpToken_, address xToken_, address yToken_) {
        lpToken = lpToken_;
        xToken = xToken_;
        yToken = yToken_;
    }

    function setBehavior(bool paused_, bool zero_, bool short_, bool leave_, bool reent_, address reentTarget_) external {
        paused = paused_;
        zeroOut = zero_;
        shortPay = short_;
        leaveInput = leave_;
        reenter = reent_;
        adapterToReenter = reentTarget_;
    }

    function setLpToken(address lp_) external {
        lpToken = lp_;
    }

    function swap(address _tokenIn, uint256 _amountIn, uint256 _minOut, address _recipient, uint256 _expires)
        external
        returns (uint256 amountOut, uint256 lpFeeAmount, uint256 protocolFeeAmount)
    {
        if (paused) revert EnforcedPause();
        if (_expires < block.timestamp) revert TransactionExpired();
        if (_minOut == 0) revert ZeroValueNotAllowed();

        bool sellingX = _tokenIn == xToken;
        address pullToken = sellingX ? xToken : yToken;
        address outToken = sellingX ? yToken : xToken;

        uint256 pullAmount = leaveInput && _amountIn > 1 ? _amountIn - 1 : _amountIn;
        IERC20(pullToken).transferFrom(msg.sender, address(this), pullAmount);

        if (reenter && adapterToReenter != address(0)) {
            AchForteAdapterBase(adapterToReenter).swap(_tokenIn, outToken, _amountIn, abi.encodePacked(address(this)));
        }

        if (zeroOut) {
            return (0, 0, 0);
        }

        amountOut = sellingX ? (_amountIn * rateXToYBps) / 10_000 : (_amountIn * rateYToXBps) / 10_000;
        uint256 actualSend = shortPay && amountOut > 0 ? amountOut - 1 : amountOut;
        if (actualSend > 0) {
            IERC20(outToken).transfer(_recipient == address(0) ? msg.sender : _recipient, actualSend);
        }
        return (amountOut, 0, 0);
    }
}

contract AchForteAdapterBaseTest is Test {
    address internal constant SAFE = address(0x5AFE);
    address internal constant OPERATOR = address(0x09E8);
    address internal constant USER = address(0xBEEF);

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    MockERC20 internal tokenX;
    MockERC20 internal tokenY;
    MockERC20 internal otherToken;

    AchRouteExecutorBase internal executor;
    MockForteLPToken internal lpToken;
    AchForteAdapterBase internal adapter;
    MockFortePool internal pool;

    function setUp() public {
        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        tokenX = new MockERC20("Wrapped Ether", "WETH", 18);
        tokenY = new MockERC20("USD Coin", "USDC", 6);
        otherToken = new MockERC20("Other", "OTH", 18);

        executor = new AchRouteExecutorBase(SAFE, OPERATOR, SAFE, 0, address(weth), address(permit2));
        lpToken = new MockForteLPToken();
        adapter = new AchForteAdapterBase(address(executor), address(lpToken));
        pool = new MockFortePool(address(lpToken), address(tokenX), address(tokenY));
        lpToken.setPoolAllowed(address(pool), true);

        vm.startPrank(OPERATOR);
        executor.addInitialAdapter(27, address(adapter));
        executor.activate();
        vm.stopPrank();

        tokenX.mint(address(pool), 1_000 ether);
        tokenY.mint(address(pool), 1_000_000e6);
        tokenX.mint(USER, 100 ether);
        tokenY.mint(USER, 100_000e6);
        otherToken.mint(USER, 100 ether);
    }

    function _linearRoute(uint128 amountIn, address tokenOut, bytes memory stepData) internal pure returns (bytes memory) {
        return abi.encodePacked(
            uint8(3), // ROUTE_VERSION_LINEAR
            uint8(1), // FLAG_SINGLE_PULL
            uint8(1), // 1 branch
            amountIn,
            uint8(1), // 1 step
            uint16(27),
            tokenOut,
            uint16(stepData.length),
            stepData
        );
    }

    function _execSwap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, bytes memory stepData)
        internal
        returns (uint256 netOut)
    {
        bytes memory route = _linearRoute(uint128(amountIn), tokenOut, stepData);
        vm.startPrank(USER);
        IERC20(tokenIn).approve(address(executor), amountIn);
        netOut = executor.execute(
            AchRouteExecutorBase.SwapRequest({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                recipient: USER,
                amountIn: amountIn,
                minNetAmountOut: minOut,
                deadline: block.timestamp + 60,
                feeConfigVersion: 1
            }),
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0}),
            route
        );
        vm.stopPrank();
    }

    function _execSwapExpectRevert(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOut,
        bytes memory stepData,
        bytes4 expectedErr
    ) internal {
        bytes memory route = _linearRoute(uint128(amountIn), tokenOut, stepData);
        vm.startPrank(USER);
        IERC20(tokenIn).approve(address(executor), amountIn);
        vm.expectRevert(expectedErr);
        executor.execute(
            AchRouteExecutorBase.SwapRequest({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                recipient: USER,
                amountIn: amountIn,
                minNetAmountOut: minOut,
                deadline: block.timestamp + 60,
                feeConfigVersion: 1
            }),
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0}),
            route
        );
        vm.stopPrank();
    }

    function test_swap_xToY_compact20BytePayload() public {
        uint256 out = _execSwap(address(tokenX), address(tokenY), 10_000, 1, abi.encodePacked(address(pool)));
        assertEq(out, 15_000);
        assertEq(tokenX.allowance(address(adapter), address(pool)), 0);
        assertEq(tokenX.balanceOf(address(adapter)), 0);
        assertEq(tokenY.balanceOf(address(executor)), 0);
    }

    function test_swap_yToX_abi32BytePayload() public {
        uint256 out = _execSwap(address(tokenY), address(tokenX), 10_000, 1, abi.encode(address(pool)));
        assertEq(out, 6_600);
        assertEq(tokenY.allowance(address(adapter), address(pool)), 0);
        assertEq(tokenY.balanceOf(address(adapter)), 0);
        assertEq(tokenX.balanceOf(address(executor)), 0);
    }

    function test_swap_preservesStrayDonationsOnAdapter() public {
        tokenX.mint(address(adapter), 777);
        uint256 out = _execSwap(address(tokenX), address(tokenY), 10_000, 1, abi.encodePacked(address(pool)));
        assertEq(out, 15_000);
        assertEq(tokenX.balanceOf(address(adapter)), 777);
        assertEq(tokenX.allowance(address(adapter), address(pool)), 0);
    }

    function test_constructor_revertsOnInvalidDependency() public {
        vm.expectRevert(AchForteAdapterBase.InvalidDependency.selector);
        new AchForteAdapterBase(address(executor), address(0));
        vm.expectRevert(AchForteAdapterBase.InvalidDependency.selector);
        new AchForteAdapterBase(address(executor), address(0x1234)); // EOA
        vm.expectRevert(AchForteAdapterBase.InvalidDependency.selector);
        new AchForteAdapterBase(address(executor), address(executor));
    }

    function test_swap_revertsOnUnauthorizedCaller() public {
        vm.prank(USER);
        vm.expectRevert(bytes4(keccak256("NotExecutor()")));
        adapter.swap(address(tokenX), address(tokenY), 100, abi.encodePacked(address(pool)));
    }

    function test_swap_revertsOnInvalidPayloadLength() public {
        _execSwapExpectRevert(
            address(tokenX), address(tokenY), 10_000, 1, hex"1234", AchForteAdapterBase.InvalidPayload.selector
        );
    }

    function test_swap_revertsOnUnregisteredPool() public {
        MockFortePool rogue = new MockFortePool(address(lpToken), address(tokenX), address(tokenY));
        tokenY.mint(address(rogue), 100_000);
        _execSwapExpectRevert(
            address(tokenX),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(rogue)),
            AchForteAdapterBase.PoolNotFound.selector
        );
    }

    function test_swap_revertsOnMismatchedLpToken() public {
        pool.setLpToken(address(0x9999));
        _execSwapExpectRevert(
            address(tokenX),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(pool)),
            AchForteAdapterBase.InvalidPool.selector
        );
    }

    function test_swap_revertsOnWrongTokenPair() public {
        _execSwapExpectRevert(
            address(otherToken),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(pool)),
            AchForteAdapterBase.InvalidTokens.selector
        );
    }

    function test_swap_revertsOnPausedPool() public {
        pool.setBehavior(true, false, false, false, false, address(0));
        _execSwapExpectRevert(
            address(tokenX),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(pool)),
            MockFortePool.EnforcedPause.selector
        );
    }

    function test_swap_revertsOnZeroOutput() public {
        pool.setBehavior(false, true, false, false, false, address(0));
        _execSwapExpectRevert(
            address(tokenX),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(pool)),
            AchForteAdapterBase.ZeroOutput.selector
        );
    }

    function test_swap_revertsOnOutputShortfall() public {
        pool.setBehavior(false, false, true, false, false, address(0));
        _execSwapExpectRevert(
            address(tokenX),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(pool)),
            AchForteAdapterBase.OutputShortfall.selector
        );
    }

    function test_swap_revertsOnLeftoverInput() public {
        pool.setBehavior(false, false, false, true, false, address(0));
        _execSwapExpectRevert(
            address(tokenX),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(pool)),
            AchForteAdapterBase.LeftoverInput.selector
        );
    }

    function test_swap_revertsOnReentrancy() public {
        // Reentering adapter directly from pool fails NotExecutor; reentering via executor fails ReentrancyGuardTransient
        pool.setBehavior(false, false, false, false, true, address(adapter));
        _execSwapExpectRevert(
            address(tokenX),
            address(tokenY),
            10_000,
            1,
            abi.encodePacked(address(pool)),
            bytes4(keccak256("NotExecutor()"))
        );
    }

    function test_swap_revertsOnDirtyUpperBitsIn32BytePayload() public {
        bytes memory dirty = abi.encodePacked(uint96(1), address(pool));
        assertEq(dirty.length, 32);
        bytes memory route = _linearRoute(10_000, address(tokenY), dirty);
        vm.startPrank(USER);
        tokenX.approve(address(executor), 10_000);
        vm.expectRevert();
        executor.execute(
            AchRouteExecutorBase.SwapRequest({
                tokenIn: address(tokenX),
                tokenOut: address(tokenY),
                recipient: USER,
                amountIn: 10_000,
                minNetAmountOut: 1,
                deadline: block.timestamp + 60,
                feeConfigVersion: 1
            }),
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0}),
            route
        );
        vm.stopPrank();
    }

    function test_swap_twoBranchSplitUsingAdapter27TwiceInOneTx() public {
        MockFortePool pool2 = new MockFortePool(address(lpToken), address(tokenX), address(tokenY));
        lpToken.setPoolAllowed(address(pool2), true);
        tokenY.mint(address(pool2), 1_000_000e6);

        bytes memory d1 = abi.encodePacked(address(pool));
        bytes memory d2 = abi.encodePacked(address(pool2));
        bytes memory route = abi.encodePacked(
            uint8(3), // ROUTE_VERSION_LINEAR
            uint8(1), // FLAG_SINGLE_PULL
            uint8(2), // 2 branches
            uint128(6_000),
            uint8(1),
            uint16(27),
            address(tokenY),
            uint16(d1.length),
            d1,
            uint128(4_000),
            uint8(1),
            uint16(27),
            address(tokenY),
            uint16(d2.length),
            d2
        );

        vm.startPrank(USER);
        tokenX.approve(address(executor), 10_000);
        uint256 netOut = executor.execute(
            AchRouteExecutorBase.SwapRequest({
                tokenIn: address(tokenX),
                tokenOut: address(tokenY),
                recipient: USER,
                amountIn: 10_000,
                minNetAmountOut: 15_000,
                deadline: block.timestamp + 60,
                feeConfigVersion: 1
            }),
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0}),
            route
        );
        vm.stopPrank();

        assertEq(netOut, 15_000);
        assertEq(tokenX.allowance(address(adapter), address(pool)), 0);
        assertEq(tokenX.allowance(address(adapter), address(pool2)), 0);
        assertEq(tokenX.balanceOf(address(adapter)), 0);
    }
}
