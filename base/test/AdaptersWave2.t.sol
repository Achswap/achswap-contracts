// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchIziSwapAdapterBase} from "../src/adapters/AchIziSwapAdapterBase.sol";
import {AchEulerSwapV2AdapterBase} from "../src/adapters/AchEulerSwapV2AdapterBase.sol";
import {AchLiquidityBookAdapterBase, ILBFactoryV2Base} from "../src/adapters/AchLiquidityBookAdapterBase.sol";
import {AchMantaPropAdapterBase} from "../src/adapters/AchMantaPropAdapterBase.sol";
import {MockERC20, MockWETH9, MockPermit2Witness} from "./mocks/BaseTestMocks.sol";

// ── Mocks for Wave-2 Unit & Security Tests ──────────────────────────────────────────────────

contract MockIziFactory {
    mapping(bytes32 => address) public pools;

    function setPool(address tokenA, address tokenB, uint24 fee, address p) external {
        (address tx_, address ty_) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        pools[keccak256(abi.encodePacked(tx_, ty_, fee))] = p;
    }

    function pool(address tokenX, address tokenY, uint24 fee) external view returns (address) {
        return pools[keccak256(abi.encodePacked(tokenX, tokenY, fee))];
    }
}

contract MockIziPool {
    address public tokenX;
    address public tokenY;
    uint256 public rateBps = 20000;
    bool public skipCallback;
    bool public wrongDirection;
    uint256 public dustShortfall;
    bool public zeroOut;
    bool public reenter;

    constructor(address x, address y) {
        tokenX = x;
        tokenY = y;
    }

    function setBehavior(bool skipCb, bool wrongDir, uint256 shortfall_, bool zero_, bool reent) external {
        skipCallback = skipCb;
        wrongDirection = wrongDir;
        dustShortfall = shortfall_;
        zeroOut = zero_;
        reenter = reent;
    }

    function swapX2Y(address recipient, uint128 amount, int24, bytes calldata)
        external
        returns (uint256 amountX, uint256 amountY)
    {
        amountX = dustShortfall > 0 && dustShortfall < amount ? uint256(amount) - dustShortfall : uint256(amount);
        amountY = zeroOut ? 0 : (amountX * rateBps) / 10000;
        if (amountY > 0) IERC20(tokenY).transfer(recipient, amountY);
        if (!skipCallback) {
            if (wrongDirection) {
                AchIziSwapAdapterBase(msg.sender).swapY2XCallback(amountY, amountX, "");
            } else {
                AchIziSwapAdapterBase(msg.sender).swapX2YCallback(amountX, amountY, "");
            }
        }
        if (reenter) {
            AchIziSwapAdapterBase(msg.sender).swapX2YCallback(amountX, amountY, "");
        }
    }

    function swapY2X(address recipient, uint128 amount, int24, bytes calldata)
        external
        returns (uint256 amountX, uint256 amountY)
    {
        amountY = dustShortfall > 0 && dustShortfall < amount ? uint256(amount) - dustShortfall : uint256(amount);
        amountX = zeroOut ? 0 : (amountY * rateBps) / 10000;
        if (amountX > 0) IERC20(tokenX).transfer(recipient, amountX);
        if (!skipCallback) {
            if (wrongDirection) {
                AchIziSwapAdapterBase(msg.sender).swapX2YCallback(amountY, amountX, "");
            } else {
                AchIziSwapAdapterBase(msg.sender).swapY2XCallback(amountX, amountY, "");
            }
        }
    }
}

contract MockEulerFactory {
    mapping(address => bool) public deployedPools;

    function setDeployed(address p, bool ok) external {
        deployedPools[p] = ok;
    }
}

contract MockEulerPool {
    address public asset0;
    address public asset1;
    address public sink = address(0xDEAD1);
    uint256 public rateBps = 15000;
    bool public shortPay;
    bool public leaveInput;
    bool public zeroQuote;

    constructor(address a0, address a1) {
        asset0 = a0;
        asset1 = a1;
    }

    function setBehavior(bool short_, bool leave_, bool zero_) external {
        shortPay = short_;
        leaveInput = leave_;
        zeroQuote = zero_;
    }

    function getAssets() external view returns (address, address) {
        return (asset0, asset1);
    }

    function computeQuote(address, address, uint256 amount, bool) external view returns (uint256) {
        if (zeroQuote) return 0;
        return (amount * rateBps) / 10000;
    }

    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata) external {
        if (amount0Out > 0) {
            uint256 pay0 = shortPay ? amount0Out - 1 : amount0Out;
            MockERC20(asset0).mint(to, pay0);
            if (!leaveInput) IERC20(asset1).transfer(sink, IERC20(asset1).balanceOf(address(this)));
        }
        if (amount1Out > 0) {
            uint256 pay1 = shortPay ? amount1Out - 1 : amount1Out;
            MockERC20(asset1).mint(to, pay1);
            if (!leaveInput) IERC20(asset0).transfer(sink, IERC20(asset0).balanceOf(address(this)));
        }
    }
}

contract MockLBFactoryV2 {
    mapping(bytes32 => address) public pairs;

    function setPair(address tA, address tB, uint16 binStep, address p) external {
        (address t0, address t1) = tA < tB ? (tA, tB) : (tB, tA);
        pairs[keccak256(abi.encodePacked(t0, t1, binStep))] = p;
    }

    function getLBPairInformation(address tA, address tB, uint256 binStep)
        external
        view
        returns (ILBFactoryV2Base.LBPairInformation memory info)
    {
        (address t0, address t1) = tA < tB ? (tA, tB) : (tB, tA);
        info.binStep = uint16(binStep);
        info.LBPair = pairs[keccak256(abi.encodePacked(t0, t1, uint16(binStep)))];
        info.createdByOwner = true;
    }
}

contract MockUmbraeFactory {
    mapping(bytes32 => address) public pairs;

    function setPair(address tx_, address ty_, uint16 binStep, uint16 baseFactor, address p) external {
        (address t0, address t1) = tx_ < ty_ ? (tx_, ty_) : (ty_, tx_);
        pairs[keccak256(abi.encodePacked(t0, t1, binStep, baseFactor))] = p;
    }

    function getPair(address tx_, address ty_, uint16 binStep, uint16 baseFactor) external view returns (address) {
        (address t0, address t1) = tx_ < ty_ ? (tx_, ty_) : (ty_, tx_);
        return pairs[keccak256(abi.encodePacked(t0, t1, binStep, baseFactor))];
    }
}

contract MockLBPairV20 {
    address public tokenX;
    address public tokenY;
    uint256 public reserveX;
    uint256 public reserveY;
    bool public zeroOut;

    constructor(address x, address y) {
        tokenX = x;
        tokenY = y;
    }

    function sync() external {
        reserveX = IERC20(tokenX).balanceOf(address(this));
        reserveY = IERC20(tokenY).balanceOf(address(this));
    }

    function setZeroOut(bool z) external {
        zeroOut = z;
    }

    function swap(bool swapForY, address to) external returns (uint256 outX, uint256 outY) {
        if (swapForY) {
            uint256 amtIn = IERC20(tokenX).balanceOf(address(this)) - reserveX;
            outY = zeroOut ? 0 : (amtIn * 11000) / 10000;
            if (outY > 0) IERC20(tokenY).transfer(to, outY);
        } else {
            uint256 amtIn = IERC20(tokenY).balanceOf(address(this)) - reserveY;
            outX = zeroOut ? 0 : (amtIn * 11000) / 10000;
            if (outX > 0) IERC20(tokenX).transfer(to, outX);
        }
        reserveX = IERC20(tokenX).balanceOf(address(this));
        reserveY = IERC20(tokenY).balanceOf(address(this));
    }
}

contract MockLBPairV21 {
    address internal _tokenX;
    address internal _tokenY;
    uint256 public reserveX;
    uint256 public reserveY;

    constructor(address x, address y) {
        _tokenX = x;
        _tokenY = y;
    }

    function getTokenX() external view returns (address) {
        return _tokenX;
    }

    function getTokenY() external view returns (address) {
        return _tokenY;
    }

    function sync() external {
        reserveX = IERC20(_tokenX).balanceOf(address(this));
        reserveY = IERC20(_tokenY).balanceOf(address(this));
    }

    function swap(bool swapForY, address to) external returns (bytes32 packed) {
        if (swapForY) {
            uint256 amtIn = IERC20(_tokenX).balanceOf(address(this)) - reserveX;
            uint128 outY = uint128((amtIn * 12000) / 10000);
            IERC20(_tokenY).transfer(to, outY);
            packed = bytes32(uint256(outY) << 128);
        } else {
            uint256 amtIn = IERC20(_tokenY).balanceOf(address(this)) - reserveY;
            uint128 outX = uint128((amtIn * 12000) / 10000);
            IERC20(_tokenX).transfer(to, outX);
            packed = bytes32(uint256(outX));
        }
        reserveX = IERC20(_tokenX).balanceOf(address(this));
        reserveY = IERC20(_tokenY).balanceOf(address(this));
    }
}

contract MockUmbraePair {
    address public tokenX;
    address public tokenY;
    uint256 public reserveX;
    uint256 public reserveY;

    constructor(address x, address y) {
        tokenX = x;
        tokenY = y;
    }

    function sync() external {
        reserveX = IERC20(tokenX).balanceOf(address(this));
        reserveY = IERC20(tokenY).balanceOf(address(this));
    }

    function swap(bool swapForY, address to, uint256 amountIn, uint256 amountOutMin)
        external
        returns (uint256 amountOut)
    {
        if (swapForY) {
            require(IERC20(tokenX).balanceOf(address(this)) - reserveX >= amountIn, "short");
            amountOut = (amountIn * 13000) / 10000;
            require(amountOut >= amountOutMin, "min");
            IERC20(tokenY).transfer(to, amountOut);
        } else {
            require(IERC20(tokenY).balanceOf(address(this)) - reserveY >= amountIn, "short");
            amountOut = (amountIn * 13000) / 10000;
            require(amountOut >= amountOutMin, "min");
            IERC20(tokenX).transfer(to, amountOut);
        }
        reserveX = IERC20(tokenX).balanceOf(address(this));
        reserveY = IERC20(tokenY).balanceOf(address(this));
    }
}

contract MockMantaPropRouter {
    address public vault = address(0xDEAD2);
    bool public active = true;
    bool public leaveInput;
    bool public zeroOut;
    bool public shortPay;
    uint256 public rateBps = 14000;

    function setBehavior(bool active_, bool leave_, bool zero_, bool short_) external {
        active = active_;
        leaveInput = leave_;
        zeroOut = zero_;
        shortPay = short_;
    }

    function isActive(address, address) external view returns (bool) {
        return active;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256, address recipient, uint256 deadline)
        external
        returns (uint256 amountOut)
    {
        require(block.timestamp <= deadline, "expired");
        if (!leaveInput) IERC20(tokenIn).transfer(vault, amountIn);
        amountOut = zeroOut ? 0 : (amountIn * rateBps) / 10000;
        uint256 payAmt = shortPay && amountOut > 0 ? amountOut - 1 : amountOut;
        if (payAmt > 0) IERC20(tokenOut).transfer(recipient, payAmt);
    }
}

// ── Test Suite ──────────────────────────────────────────────────────────────────────────────

contract AdaptersWave2Test is Test {
    address internal safe = address(0x5AFE);
    address internal op = address(0x0F01);
    address internal user = address(0xA11CE);

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    AchRouteExecutorBase internal exec;
    MockERC20 internal tok0;
    MockERC20 internal tok1;

    MockIziFactory internal iziFactory;
    MockIziPool internal iziPool;
    AchIziSwapAdapterBase internal iziAdapter;

    MockEulerFactory internal eulerFactory;
    MockEulerPool internal eulerPool;
    AchEulerSwapV2AdapterBase internal eulerAdapter;

    MockLBFactoryV2 internal s1Factory;
    MockLBFactoryV2 internal e3Factory;
    MockUmbraeFactory internal umbraeFactory;
    MockLBPairV20 internal s1Pair;
    MockLBPairV21 internal e3Pair;
    MockUmbraePair internal umbraePair;
    AchLiquidityBookAdapterBase internal lbAdapter;

    MockMantaPropRouter internal mantaRouter;
    MockMantaPropRouter internal syntropiaRouter;
    AchMantaPropAdapterBase internal mantaAdapter;

    function setUp() public {
        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        exec = new AchRouteExecutorBase(safe, op, safe, 0, address(weth), address(permit2));

        MockERC20 a = new MockERC20("T0", "T0", 18);
        MockERC20 b = new MockERC20("T1", "T1", 18);
        (tok0, tok1) = address(a) < address(b) ? (a, b) : (b, a);

        // Adapter 23: iZiSwap
        iziFactory = new MockIziFactory();
        iziPool = new MockIziPool(address(tok0), address(tok1));
        iziFactory.setPool(address(tok0), address(tok1), 3000, address(iziPool));
        tok0.mint(address(iziPool), 1_000_000e18);
        tok1.mint(address(iziPool), 1_000_000e18);
        iziAdapter = new AchIziSwapAdapterBase(address(exec), address(iziFactory));

        // Adapter 24: EulerSwap V2 (zero on-pool balance, mirrors real EVault withdraw/deposit)
        eulerFactory = new MockEulerFactory();
        eulerPool = new MockEulerPool(address(tok0), address(tok1));
        eulerFactory.setDeployed(address(eulerPool), true);
        eulerAdapter = new AchEulerSwapV2AdapterBase(address(exec), address(eulerFactory));

        // Adapter 25: Liquidity Book (v2.0, v2.1, Umbrae v2)
        s1Factory = new MockLBFactoryV2();
        e3Factory = new MockLBFactoryV2();
        umbraeFactory = new MockUmbraeFactory();

        s1Pair = new MockLBPairV20(address(tok0), address(tok1));
        tok0.mint(address(s1Pair), 1_000_000e18);
        tok1.mint(address(s1Pair), 1_000_000e18);
        s1Pair.sync();
        s1Factory.setPair(address(tok0), address(tok1), 15, address(s1Pair));

        e3Pair = new MockLBPairV21(address(tok0), address(tok1));
        tok0.mint(address(e3Pair), 1_000_000e18);
        tok1.mint(address(e3Pair), 1_000_000e18);
        e3Pair.sync();
        e3Factory.setPair(address(tok0), address(tok1), 5, address(e3Pair));

        umbraePair = new MockUmbraePair(address(tok1), address(tok0)); // intentionally reversed tokenX/tokenY!
        tok0.mint(address(umbraePair), 1_000_000e18);
        tok1.mint(address(umbraePair), 1_000_000e18);
        umbraePair.sync();
        umbraeFactory.setPair(address(tok1), address(tok0), 10, 5000, address(umbraePair));

        address[] memory lbF = new address[](3);
        uint8[] memory lbM = new uint8[](3);
        lbF[0] = address(s1Factory);
        lbM[0] = 1;
        lbF[1] = address(e3Factory);
        lbM[1] = 2;
        lbF[2] = address(umbraeFactory);
        lbM[2] = 3;
        lbAdapter = new AchLiquidityBookAdapterBase(address(exec), lbF, lbM);

        // Adapter 26: Manta / Syntropia Prop-AMM
        mantaRouter = new MockMantaPropRouter();
        syntropiaRouter = new MockMantaPropRouter();
        tok0.mint(address(mantaRouter), 1_000_000e18);
        tok1.mint(address(mantaRouter), 1_000_000e18);
        tok0.mint(address(syntropiaRouter), 1_000_000e18);
        tok1.mint(address(syntropiaRouter), 1_000_000e18);
        mantaAdapter =
            new AchMantaPropAdapterBase(address(exec), safe, op, address(mantaRouter), address(syntropiaRouter));

        vm.startPrank(op);
        exec.addInitialAdapter(23, address(iziAdapter));
        exec.addInitialAdapter(24, address(eulerAdapter));
        exec.addInitialAdapter(25, address(lbAdapter));
        exec.addInitialAdapter(26, address(mantaAdapter));
        exec.activate();
        vm.stopPrank();

        tok0.mint(user, 10_000e18);
        tok1.mint(user, 10_000e18);
        vm.startPrank(user);
        tok0.approve(address(exec), type(uint256).max);
        tok1.approve(address(exec), type(uint256).max);
        vm.stopPrank();
    }

    function _exec(uint16 id, address tokenIn, address tokenOut, uint256 amountIn, bytes memory payload)
        internal
        returns (uint256)
    {
        bytes memory route = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(amountIn), uint8(1), id, tokenOut, uint16(payload.length), payload
        );
        AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            recipient: user,
            amountIn: amountIn,
            minNetAmountOut: 1,
            deadline: block.timestamp + 60,
            feeConfigVersion: 1
        });
        AchRouteExecutorBase.PartnerFeeConfig memory partner = AchRouteExecutorBase.PartnerFeeConfig(address(0), 0);
        vm.prank(user);
        return exec.execute(req, partner, route);
    }

    // ── Adapter 23: iZiSwap Tests ───────────────────────────────────────────────────────────

    function test_iziSwap_twoWayAndOptionalLimit() public {
        bytes memory p3 = abi.encodePacked(uint24(3000));
        assertEq(_exec(23, address(tok0), address(tok1), 10e18, p3), 20e18);
        assertEq(_exec(23, address(tok1), address(tok0), 10e18, p3), 20e18);

        bytes memory p6 = abi.encodePacked(uint24(3000), int24(-10000));
        assertEq(_exec(23, address(tok0), address(tok1), 5e18, p6), 10e18);
        assertEq(iziAdapter.poolFor(address(tok0), address(tok1), 3000), address(iziPool));
    }

    function test_iziSwap_securityReverts() public {
        // Unsolicited callback rejected
        vm.expectRevert(AchIziSwapAdapterBase.InvalidCallbackSender.selector);
        iziAdapter.swapX2YCallback(1, 1, "");
        vm.expectRevert(AchIziSwapAdapterBase.InvalidCallbackSender.selector);
        iziAdapter.swapY2XCallback(1, 1, "");

        // Bad payload length / invalid point limit / missing pool
        vm.expectRevert(AchIziSwapAdapterBase.InvalidPayload.selector);
        _exec(23, address(tok0), address(tok1), 1e18, abi.encodePacked(uint16(3000)));
        vm.expectRevert(AchIziSwapAdapterBase.InvalidPointLimit.selector);
        _exec(23, address(tok0), address(tok1), 1e18, abi.encodePacked(uint24(3000), int24(-800001)));
        vm.expectRevert(AchIziSwapAdapterBase.PoolNotFound.selector);
        _exec(23, address(tok0), address(tok1), 1e18, abi.encodePacked(uint24(500)));

        // H-01 regression: discrete-point rounding dust (e.g. 25,117 wei on 0.01e18 = 0.00025%) succeeds cleanly
        iziPool.setBehavior(false, false, 25_117, false, false);
        uint256 dustedOut = _exec(23, address(tok0), address(tok1), 0.01 ether, abi.encodePacked(uint24(3000)));
        assertGt(dustedOut, 0.0199 ether);

        // Wrong callback direction rejected
        iziPool.setBehavior(false, true, 0, false, false);
        vm.expectRevert(AchIziSwapAdapterBase.InvalidCallbackDirection.selector);
        _exec(23, address(tok0), address(tok1), 1e18, abi.encodePacked(uint24(3000)));

        // Genuine partial fill (> 1 bps short) rejected
        iziPool.setBehavior(false, false, 2e14, false, false);
        vm.expectRevert(AchIziSwapAdapterBase.PartialFill.selector);
        _exec(23, address(tok0), address(tok1), 1e18, abi.encodePacked(uint24(3000)));

        // Missing callback rejected
        iziPool.setBehavior(true, false, 0, false, false);
        vm.expectRevert(AchIziSwapAdapterBase.MissingCallback.selector);
        _exec(23, address(tok0), address(tok1), 1e18, abi.encodePacked(uint24(3000)));

        // Second/reentrant callback rejected
        iziPool.setBehavior(false, false, 0, false, true);
        vm.expectRevert(AchIziSwapAdapterBase.InvalidCallbackSender.selector);
        _exec(23, address(tok0), address(tok1), 1e18, abi.encodePacked(uint24(3000)));
    }

    // ── Adapter 24: EulerSwap V2 Tests ──────────────────────────────────────────────────────

    function test_eulerSwap_twoWayAndLegacyPayload() public {
        bytes memory p20 = abi.encodePacked(address(eulerPool));
        assertEq(_exec(24, address(tok0), address(tok1), 10e18, p20), 15e18);
        assertEq(_exec(24, address(tok1), address(tok0), 10e18, abi.encode(address(eulerPool))), 15e18);
    }

    function test_eulerSwap_securityReverts() public {
        // Spoofed/unregistered pool rejected
        MockEulerPool rogue = new MockEulerPool(address(tok0), address(tok1));
        vm.expectRevert(AchEulerSwapV2AdapterBase.PoolNotFound.selector);
        _exec(24, address(tok0), address(tok1), 1e18, abi.encodePacked(address(rogue)));

        // Short output rejected
        eulerPool.setBehavior(true, false, false);
        vm.expectRevert(AchEulerSwapV2AdapterBase.OutputShortfall.selector);
        _exec(24, address(tok0), address(tok1), 1e18, abi.encodePacked(address(eulerPool)));

        // Stranded input rejected
        eulerPool.setBehavior(false, true, false);
        vm.expectRevert(AchEulerSwapV2AdapterBase.LeftoverInput.selector);
        _exec(24, address(tok0), address(tok1), 1e18, abi.encodePacked(address(eulerPool)));

        // Zero quote rejected
        eulerPool.setBehavior(false, false, true);
        vm.expectRevert(AchEulerSwapV2AdapterBase.ZeroOutput.selector);
        _exec(24, address(tok0), address(tok1), 1e18, abi.encodePacked(address(eulerPool)));
    }

    // ── Adapter 25: Liquidity Book Tests ────────────────────────────────────────────────────

    function test_liquidityBook_allThreeModesBothDirections() public {
        // SectorOne v2.0
        bytes memory pS1 = abi.encodePacked(address(s1Factory), uint16(15));
        assertEq(_exec(25, address(tok0), address(tok1), 10e18, pS1), 11e18);
        assertEq(_exec(25, address(tok1), address(tok0), 10e18, pS1), 11e18);

        // E3 v2.1
        bytes memory pE3 = abi.encodePacked(address(e3Factory), uint16(5));
        assertEq(_exec(25, address(tok0), address(tok1), 10e18, pE3), 12e18);
        assertEq(_exec(25, address(tok1), address(tok0), 10e18, pE3), 12e18);

        // Umbrae v2 (reversed tokenX/tokenY lookup works seamlessly!)
        bytes memory pUm = abi.encodePacked(address(umbraeFactory), uint16(10), uint16(5000));
        assertEq(_exec(25, address(tok0), address(tok1), 10e18, pUm), 13e18);
        assertEq(_exec(25, address(tok1), address(tok0), 10e18, pUm), 13e18);
    }

    function test_liquidityBook_securityReverts() public {
        // Unknown factory rejected
        vm.expectRevert(AchLiquidityBookAdapterBase.UnknownFactory.selector);
        _exec(25, address(tok0), address(tok1), 1e18, abi.encodePacked(address(0x1234), uint16(15)));

        // Wrong payload length for mode (24B for v2.0, 22B for Umbrae)
        vm.expectRevert(AchLiquidityBookAdapterBase.InvalidPayload.selector);
        _exec(25, address(tok0), address(tok1), 1e18, abi.encodePacked(address(s1Factory), uint16(15), uint16(100)));
        vm.expectRevert(AchLiquidityBookAdapterBase.InvalidPayload.selector);
        _exec(25, address(tok0), address(tok1), 1e18, abi.encodePacked(address(umbraeFactory), uint16(10)));

        // Nonexistent binStep
        vm.expectRevert(AchLiquidityBookAdapterBase.PoolNotFound.selector);
        _exec(25, address(tok0), address(tok1), 1e18, abi.encodePacked(address(s1Factory), uint16(99)));

        // Zero output rejected
        s1Pair.setZeroOut(true);
        vm.expectRevert(AchLiquidityBookAdapterBase.ZeroOutput.selector);
        _exec(25, address(tok0), address(tok1), 1e18, abi.encodePacked(address(s1Factory), uint16(15)));
    }

    // ── Adapter 26: Manta / Syntropia Prop-AMM Tests ────────────────────────────────────────

    function test_mantaProp_bothVenuesBothDirections() public {
        assertEq(_exec(26, address(tok0), address(tok1), 10e18, abi.encodePacked(uint8(0))), 14e18);
        assertEq(_exec(26, address(tok1), address(tok0), 10e18, abi.encodePacked(uint8(0))), 14e18);
        assertEq(_exec(26, address(tok0), address(tok1), 10e18, abi.encodePacked(uint8(1))), 14e18);
        assertEq(_exec(26, address(tok1), address(tok0), 10e18, abi.encodePacked(uint8(1))), 14e18);
    }

    function test_mantaProp_securityReverts() public {
        // Invalid venue / payload
        vm.expectRevert(AchMantaPropAdapterBase.InvalidVenue.selector);
        _exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(2)));
        vm.expectRevert(AchMantaPropAdapterBase.InvalidPayload.selector);
        _exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint16(0)));

        // Inactive pair rejected before transfer
        mantaRouter.setBehavior(false, false, false, false);
        vm.expectRevert(AchMantaPropAdapterBase.PairInactive.selector);
        _exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(0)));

        // Leftover input on target rejected
        mantaRouter.setBehavior(true, true, false, false);
        vm.expectRevert(AchMantaPropAdapterBase.LeftoverInput.selector);
        _exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(0)));

        // Zero output rejected
        mantaRouter.setBehavior(true, false, true, false);
        vm.expectRevert(AchMantaPropAdapterBase.ZeroOutput.selector);
        _exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(0)));

        // L-02 regression: reported output > actual delivered output reverts OutputShortfall
        mantaRouter.setBehavior(true, false, false, true);
        vm.expectRevert(AchMantaPropAdapterBase.OutputShortfall.selector);
        _exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(0)));
        mantaRouter.setBehavior(true, false, false, false);

        // L-02 regression: Operator can disable a single venue while the other stays live; only Safe can re-enable
        vm.prank(op);
        mantaAdapter.disableVenue(0);
        vm.expectRevert(AchMantaPropAdapterBase.VenueDisabled.selector);
        _exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(0)));
        // Syntropia (venue 1) still works cleanly!
        assertEq(_exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(1))), 1.4e18);

        // Operator cannot re-enable
        vm.prank(op);
        vm.expectRevert();
        mantaAdapter.setVenueDisabled(0, false);

        // Safe can re-enable
        vm.prank(safe);
        mantaAdapter.setVenueDisabled(0, false);
        assertEq(_exec(26, address(tok0), address(tok1), 1e18, abi.encodePacked(uint8(0))), 1.4e18);
    }
}
