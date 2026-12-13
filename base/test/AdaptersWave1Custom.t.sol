// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {RouteAdapterBase} from "../src/adapters/RouteAdapterBase.sol";
import {AchCurveAdapterBase, ICurveFactoryBase, ICurvePoolBase} from "../src/adapters/AchCurveAdapterBase.sol";
import {
    AchFluidDexT1AdapterBase,
    IFluidDexFactory,
    IFluidDexT1,
    IFluidDexCallback
} from "../src/adapters/AchFluidDexT1AdapterBase.sol";
import {AchWooFiV2AdapterBase, IWooPPV2} from "../src/adapters/AchWooFiV2AdapterBase.sol";
import {AchDodoV2AdapterBase, IDODOFactory, IDODOPool} from "../src/adapters/AchDodoV2AdapterBase.sol";
import {
    AchMaverickV2AdapterBase,
    IMaverickV2Factory,
    IMaverickV2Pool,
    IMaverickV2SwapCallback
} from "../src/adapters/AchMaverickV2AdapterBase.sol";
import {AchSkyPSM3AdapterBase, ISparkPSM3} from "../src/adapters/AchSkyPSM3AdapterBase.sol";
import {MockERC20, MockWETH9, MockPermit2Witness} from "./mocks/BaseTestMocks.sol";

// ── Custom Protocol Mocks (Wave 1 Custom Adapters 11-16) ────────────────────────────────────

contract MockCurveFactory is ICurveFactoryBase {
    address[] private _pools;

    function addPool(address pool) external returns (uint256 idx) {
        idx = _pools.length;
        _pools.push(pool);
    }

    function pool_list(uint256 index) external view override returns (address) {
        if (index >= _pools.length) return address(0);
        return _pools[index];
    }
}

contract MockCurvePool is ICurvePoolBase {
    mapping(uint256 => address) private _coins;
    // 0=normal, 1=partial pull (leftover input), 2=empty returndata (Vyper), 3=return 0,
    // 4=custom revert, 5=empty revert, 6=short 4B returndata
    uint8 public mode;
    bool public lastUseEth;

    error CustomCurveRevert();

    constructor(address coin0, address coin1) {
        _coins[0] = coin0;
        _coins[1] = coin1;
    }

    function setCoin(uint256 index, address coin) external {
        _coins[index] = coin;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function coins(uint256 index) external view override returns (address) {
        return _coins[index];
    }

    function exchange(int128 i, int128 j, uint256 dx, uint256 minDy, address receiver) external returns (uint256) {
        return _exec(uint256(int256(i)), uint256(int256(j)), dx, minDy, receiver);
    }

    function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy, address receiver) external returns (uint256) {
        return _exec(i, j, dx, minDy, receiver);
    }

    function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy, bool useEth, address receiver)
        external
        returns (uint256)
    {
        require(!useEth, "use_eth must be false");
        lastUseEth = useEth;
        return _exec(i, j, dx, minDy, receiver);
    }

    function _exec(uint256 i, uint256 j, uint256 dx, uint256 minDy, address receiver) private returns (uint256) {
        if (mode == 4) revert CustomCurveRevert();
        if (mode == 5) {
            assembly ("memory-safe") {
                revert(0, 0)
            }
        }
        address tokenIn = _coins[i];
        address tokenOut = _coins[j];
        uint256 pullAmt = mode == 1 ? dx - 1 : dx;
        require(IERC20(tokenIn).transferFrom(msg.sender, address(this), pullAmt), "pull failed");
        uint256 dy = mode == 3 ? 0 : dx * 2;
        if (mode != 3) {
            require(dy >= minDy, "slippage");
            require(IERC20(tokenOut).transfer(receiver, dy), "send failed");
        }
        if (mode == 2) {
            assembly ("memory-safe") {
                return(0, 0)
            }
        }
        if (mode == 6) {
            assembly ("memory-safe") {
                mstore(0, 0xdeadbeef00000000000000000000000000000000000000000000000000000000)
                return(0, 4)
            }
        }
        return dy;
    }
}

contract MockFluidLiquidity {
    address public constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    function transferOut(address token, address to, uint256 amount) external {
        if (token == NATIVE_TOKEN) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "eth send failed");
        } else {
            require(IERC20(token).transfer(to, amount), "erc20 send failed");
        }
    }

    receive() external payable {}
}

contract MockFluidDexFactory is IFluidDexFactory {
    mapping(uint256 => address) private _dexById;
    mapping(address => bool) private _isDex;

    function register(uint256 dexId, address dex) external {
        _dexById[dexId] = dex;
        _isDex[dex] = true;
    }

    function setIsDex(address dex, bool active) external {
        _isDex[dex] = active;
    }

    function getDexAddress(uint256 dexId_) external view override returns (address) {
        return _dexById[dexId_];
    }

    function isDex(address dex_) external view override returns (bool) {
        return _isDex[dex_];
    }
}

contract MockFluidDexT1 is IFluidDexT1 {
    address public constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    uint256 public dexId;
    address public liquidityAddr;
    address public factoryAddr;
    address public token0Addr;
    address public token1Addr;
    // 0=normal, 1=skip cb, 2=wrong token in cb, 3=wrong amount in cb, 4=replay cb,
    // 5=return 0 out, 6=nativeOut sends 0 ETH
    uint8 public mode;

    constructor(uint256 dexId_, address liquidity_, address factory_, address token0_, address token1_) {
        dexId = dexId_;
        liquidityAddr = liquidity_;
        factoryAddr = factory_;
        token0Addr = token0_;
        token1Addr = token1_;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function setLiquidity(address liq) external {
        liquidityAddr = liq;
    }

    function setDexId(uint256 id) external {
        dexId = id;
    }

    function constantsView() external view override returns (ConstantViews memory) {
        return ConstantViews({
            dexId: dexId,
            liquidity: liquidityAddr,
            factory: factoryAddr,
            implementations: Implementations({
                shift: address(0x111111),
                admin: address(0x222222),
                colOperations: address(0x333333),
                debtOperations: address(0x444444),
                perfectOperationsAndSwapOut: address(0x555555)
            }),
            deployerContract: address(0x666666),
            token0: token0Addr,
            token1: token1Addr,
            supplyToken0Slot: bytes32(uint256(1)),
            borrowToken0Slot: bytes32(uint256(2)),
            supplyToken1Slot: bytes32(uint256(3)),
            borrowToken1Slot: bytes32(uint256(4)),
            exchangePriceToken0Slot: bytes32(uint256(5)),
            exchangePriceToken1Slot: bytes32(uint256(6)),
            oracleMapping: 1024
        });
    }

    function swapIn(bool swap0to1_, uint256 amountIn_, uint256 amountOutMin_, address to_)
        external
        payable
        override
        returns (uint256 amountOut_)
    {
        address tokenIn = swap0to1_ ? token0Addr : token1Addr;
        address tokenOut = swap0to1_ ? token1Addr : token0Addr;
        require(tokenIn == NATIVE_TOKEN && msg.value == amountIn_, "bad native in");

        (bool ok,) = liquidityAddr.call{value: msg.value}("");
        require(ok, "liq eth deposit failed");

        amountOut_ = mode == 5 ? 0 : amountIn_ * 2;
        if (mode != 5) {
            require(amountOut_ >= amountOutMin_, "slippage");
            MockFluidLiquidity(payable(liquidityAddr)).transferOut(tokenOut, to_, amountOut_);
        }
    }

    function swapInWithCallback(bool swap0to1_, uint256 amountIn_, uint256 amountOutMin_, address to_)
        external
        override
        returns (uint256 amountOut_)
    {
        address tokenIn = swap0to1_ ? token0Addr : token1Addr;
        address tokenOut = swap0to1_ ? token1Addr : token0Addr;
        require(tokenIn != NATIVE_TOKEN, "use swapIn for native");

        uint256 balBefore = IERC20(tokenIn).balanceOf(liquidityAddr);
        if (mode == 2) {
            IFluidDexCallback(msg.sender).dexCallback(tokenOut, amountIn_);
        } else if (mode == 3) {
            IFluidDexCallback(msg.sender).dexCallback(tokenIn, amountIn_ - 1);
        } else if (mode == 4) {
            IFluidDexCallback(msg.sender).dexCallback(tokenIn, amountIn_);
            IFluidDexCallback(msg.sender).dexCallback(tokenIn, amountIn_);
        } else if (mode != 1) {
            IFluidDexCallback(msg.sender).dexCallback(tokenIn, amountIn_);
            require(IERC20(tokenIn).balanceOf(liquidityAddr) - balBefore == amountIn_, "liq unpaid");
        }

        amountOut_ = mode == 5 ? 0 : amountIn_ * 2;
        if (mode != 5) {
            require(amountOut_ >= amountOutMin_, "slippage");
            if (mode != 6) {
                MockFluidLiquidity(payable(liquidityAddr)).transferOut(tokenOut, to_, amountOut_);
            }
        }
    }
}

contract MockWooPPV2 is IWooPPV2 {
    mapping(address => uint256) public reserve;
    uint8 public mode; // 0=normal, 1=return 0

    function sync(address token) external {
        reserve[token] = IERC20(token).balanceOf(address(this));
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function swap(
        address fromToken,
        address toToken,
        uint256 fromAmount,
        uint256 minToAmount,
        address to,
        address
    ) external override returns (uint256 realToAmount) {
        uint256 bal = IERC20(fromToken).balanceOf(address(this));
        require(bal >= reserve[fromToken] + fromAmount, "unpushed input");
        reserve[fromToken] = bal;

        realToAmount = mode == 1 ? 0 : fromAmount * 2;
        if (mode != 1) {
            require(realToAmount >= minToAmount, "slippage");
            require(IERC20(toToken).transfer(to, realToAmount), "send failed");
            reserve[toToken] = IERC20(toToken).balanceOf(address(this));
        }
    }
}

contract MockDodoFactory is IDODOFactory {
    mapping(address => mapping(address => address[])) private _reg;

    function addPool(address base, address quote, address pool) external returns (uint256 idx) {
        idx = _reg[base][quote].length;
        _reg[base][quote].push(pool);
    }

    function _REGISTRY_(address baseToken, address quoteToken, uint256 index)
        external
        view
        override
        returns (address)
    {
        address[] storage list = _reg[baseToken][quoteToken];
        if (index >= list.length) return address(0);
        return list[index];
    }
}

contract MockDodoPool is IDODOPool {
    address public immutable baseToken;
    address public immutable quoteToken;
    uint256 public baseReserve;
    uint256 public quoteReserve;
    uint8 public mode; // 0=normal, 1=return 0

    constructor(address base_, address quote_) {
        baseToken = base_;
        quoteToken = quote_;
    }

    function sync() external {
        baseReserve = IERC20(baseToken).balanceOf(address(this));
        quoteReserve = IERC20(quoteToken).balanceOf(address(this));
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function sellBase(address to) external override returns (uint256 receiveQuoteAmount) {
        uint256 bal = IERC20(baseToken).balanceOf(address(this));
        uint256 delta = bal - baseReserve;
        require(delta > 0, "no base pushed");
        baseReserve = bal;

        receiveQuoteAmount = mode == 1 ? 0 : delta * 2;
        if (mode != 1) {
            require(IERC20(quoteToken).transfer(to, receiveQuoteAmount), "quote transfer failed");
            quoteReserve = IERC20(quoteToken).balanceOf(address(this));
        }
    }

    function sellQuote(address to) external override returns (uint256 receiveBaseAmount) {
        uint256 bal = IERC20(quoteToken).balanceOf(address(this));
        uint256 delta = bal - quoteReserve;
        require(delta > 0, "no quote pushed");
        quoteReserve = bal;

        receiveBaseAmount = mode == 1 ? 0 : delta * 2;
        if (mode != 1) {
            require(IERC20(baseToken).transfer(to, receiveBaseAmount), "base transfer failed");
            baseReserve = IERC20(baseToken).balanceOf(address(this));
        }
    }
}

contract MockMaverickV2Factory is IMaverickV2Factory {
    mapping(address => bool) public override isFactoryPool;

    function setFactoryPool(address pool, bool valid) external {
        isFactoryPool[pool] = valid;
    }
}

contract MockMaverickV2Pool is IMaverickV2Pool {
    address public immutable override tokenA;
    address public immutable override tokenB;
    int32 public lastTickLimit;
    // 0=normal, 1=partial fill in callback, 2=partial fill in return, 3=skip callback,
    // 4=wrong cb token, 5=zero cb output, 6=replay callback
    uint8 public mode;

    constructor(address tokenA_, address tokenB_) {
        tokenA = tokenA_;
        tokenB = tokenB_;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function swap(address recipient, SwapParams calldata params, bytes calldata data)
        external
        override
        returns (uint256 amountIn, uint256 amountOut)
    {
        require(!params.exactOutput, "exactOutput unsupported");
        lastTickLimit = params.tickLimit;

        address tIn = params.tokenAIn ? tokenA : tokenB;
        address tOut = params.tokenAIn ? tokenB : tokenA;

        amountIn = mode == 1 ? params.amount / 2 : params.amount;
        amountOut = mode == 5 ? 0 : amountIn * 2;

        uint256 balBefore = IERC20(tIn).balanceOf(address(this));
        require(data.length > 0, "callback skipped on empty data");
        if (mode == 4) {
            IMaverickV2SwapCallback(msg.sender).maverickV2SwapCallback(tOut, amountIn, amountOut, data);
        } else if (mode == 6) {
            IMaverickV2SwapCallback(msg.sender).maverickV2SwapCallback(tIn, amountIn, amountOut, data);
            IMaverickV2SwapCallback(msg.sender).maverickV2SwapCallback(tIn, amountIn, amountOut, data);
        } else if (mode != 3) {
            IMaverickV2SwapCallback(msg.sender).maverickV2SwapCallback(tIn, amountIn, amountOut, data);
            require(IERC20(tIn).balanceOf(address(this)) - balBefore == amountIn, "unpaid");
        }

        if (amountOut > 0) {
            require(IERC20(tOut).transfer(recipient, amountOut), "out transfer failed");
        }
        if (mode == 2) {
            amountIn = params.amount / 2;
        }
    }
}

contract MockSparkPSM3 is ISparkPSM3 {
    address public override usdc;
    address public override usds;
    address public override susds;
    // 0=normal, 1=partial pull (leftover input), 2=return 0
    uint8 public mode;

    constructor(address usdc_, address usds_, address susds_) {
        usdc = usdc_;
        usds = usds_;
        susds = susds_;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function swapExactIn(
        address assetIn,
        address assetOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address receiver,
        uint256 referralCode
    ) external override returns (uint256 amountOut) {
        require(referralCode == 0, "unexpected referral");
        uint256 pullAmt = mode == 1 ? amountIn - 1 : amountIn;
        require(IERC20(assetIn).transferFrom(msg.sender, address(this), pullAmt), "pull failed");
        amountOut = mode == 2 ? 0 : amountIn;
        if (mode != 2) {
            require(amountOut >= minAmountOut, "slippage");
            require(IERC20(assetOut).transfer(receiver, amountOut), "send failed");
        }
    }
}

// ── Comprehensive Unit Tests for Wave 1 Custom Adapters (11-16) ─────────────────────────────

contract AdaptersWave1CustomTest is Test {
    address internal safe = address(0x5AFE);
    address internal op = address(0x0F01);
    address internal user = address(0x1111);
    address internal stranger = address(0xBAD);
    address internal constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    AchRouteExecutorBase internal executor;

    MockERC20 internal tok0;
    MockERC20 internal tok1;
    MockERC20 internal usdc;
    MockERC20 internal usds;
    MockERC20 internal susds;

    // Adapter 11: Curve
    MockCurveFactory internal curveStableFactory;
    MockCurveFactory internal curveTwoCryptoFactory;
    MockCurveFactory internal curveTriCryptoFactory;
    AchCurveAdapterBase internal curveAdapter;

    // Adapter 12: Fluid DEX T1
    MockFluidLiquidity internal fluidLiquidity;
    MockFluidDexFactory internal fluidFactory;
    AchFluidDexT1AdapterBase internal fluidAdapter;

    // Adapter 13: WOOFi V2.2
    MockWooPPV2 internal wooPP;
    AchWooFiV2AdapterBase internal woofiAdapter;

    // Adapter 14: DODO V2
    MockDodoFactory internal dodoDppFactory;
    MockDodoFactory internal dodoDvmFactory;
    AchDodoV2AdapterBase internal dodoAdapter;

    // Adapter 15: Maverick V2
    MockMaverickV2Factory internal mavFactory;
    AchMaverickV2AdapterBase internal mavAdapter;

    // Adapter 16: Sky / Spark PSM3
    MockSparkPSM3 internal psm3;
    AchSkyPSM3AdapterBase internal psm3Adapter;

    function setUp() public {
        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        executor = new AchRouteExecutorBase(safe, op, safe, 0, address(weth), address(permit2));

        tok0 = new MockERC20("Token 0", "TK0", 18);
        tok1 = new MockERC20("Token 1", "TK1", 18);
        usdc = new MockERC20("USD Coin", "USDC", 18);
        usds = new MockERC20("USDS", "USDS", 18);
        susds = new MockERC20("sUSDS", "sUSDS", 18);

        // Adapter 11: Curve (3 factory modes)
        curveStableFactory = new MockCurveFactory();
        curveTwoCryptoFactory = new MockCurveFactory();
        curveTriCryptoFactory = new MockCurveFactory();
        AchCurveAdapterBase.FactorySpec[] memory curveSpecs = new AchCurveAdapterBase.FactorySpec[](3);
        curveSpecs[0] = AchCurveAdapterBase.FactorySpec(address(curveStableFactory), 1);
        curveSpecs[1] = AchCurveAdapterBase.FactorySpec(address(curveTwoCryptoFactory), 2);
        curveSpecs[2] = AchCurveAdapterBase.FactorySpec(address(curveTriCryptoFactory), 3);
        curveAdapter = new AchCurveAdapterBase(address(executor), curveSpecs);

        // Adapter 12: Fluid DEX T1
        fluidLiquidity = new MockFluidLiquidity();
        fluidFactory = new MockFluidDexFactory();
        fluidAdapter = new AchFluidDexT1AdapterBase(
            address(executor), address(fluidFactory), address(fluidLiquidity), address(weth)
        );

        // Adapter 13: WOOFi V2.2
        wooPP = new MockWooPPV2();
        woofiAdapter = new AchWooFiV2AdapterBase(address(executor), address(wooPP));

        // Adapter 14: DODO V2
        dodoDppFactory = new MockDodoFactory();
        dodoDvmFactory = new MockDodoFactory();
        address[] memory dodoFactories = new address[](2);
        dodoFactories[0] = address(dodoDppFactory);
        dodoFactories[1] = address(dodoDvmFactory);
        dodoAdapter = new AchDodoV2AdapterBase(address(executor), dodoFactories);

        // Adapter 15: Maverick V2
        mavFactory = new MockMaverickV2Factory();
        mavAdapter = new AchMaverickV2AdapterBase(address(executor), address(mavFactory));

        // Adapter 16: Sky / Spark PSM3
        psm3 = new MockSparkPSM3(address(usdc), address(usds), address(susds));
        psm3Adapter = new AchSkyPSM3AdapterBase(address(executor), address(psm3));

        vm.startPrank(safe);
        executor.addInitialAdapter(11, address(curveAdapter));
        executor.addInitialAdapter(12, address(fluidAdapter));
        executor.addInitialAdapter(13, address(woofiAdapter));
        executor.addInitialAdapter(14, address(dodoAdapter));
        executor.addInitialAdapter(15, address(mavAdapter));
        executor.addInitialAdapter(16, address(psm3Adapter));
        executor.activate();
        vm.stopPrank();

        vm.deal(user, 100 ether);
        vm.deal(stranger, 10 ether);
        tok0.mint(user, 1_000_000e18);
        tok1.mint(user, 1_000_000e18);
        usdc.mint(user, 1_000_000e18);
        usds.mint(user, 1_000_000e18);
        susds.mint(user, 1_000_000e18);

        vm.startPrank(user);
        tok0.approve(address(executor), type(uint256).max);
        tok1.approve(address(executor), type(uint256).max);
        usdc.approve(address(executor), type(uint256).max);
        usds.approve(address(executor), type(uint256).max);
        susds.approve(address(executor), type(uint256).max);
        weth.approve(address(executor), type(uint256).max);
        vm.stopPrank();
    }

    function _route1(uint16 adapterId, uint128 amt, address tokenOut, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(3), uint8(0), uint8(1), amt, uint8(1), adapterId, tokenOut, uint16(data.length), data);
    }

    function _req(address tokenIn, address tokenOut, uint256 amt)
        internal
        view
        returns (AchRouteExecutorBase.SwapRequest memory)
    {
        return AchRouteExecutorBase.SwapRequest({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            recipient: user,
            amountIn: amt,
            minNetAmountOut: 1,
            deadline: block.timestamp + 1 hours,
            feeConfigVersion: 1
        });
    }

    function _noPartner() internal pure returns (AchRouteExecutorBase.PartnerFeeConfig memory) {
        return AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0});
    }

    // ── Adapter 11: Curve Tests ─────────────────────────────────────────────────────────────

    function test_adapter11_curveConstructorValidations() public {
        assertEq(curveAdapter.factoryCount(), 3);
        assertEq(curveAdapter.factoryAt(0), address(curveStableFactory));
        assertEq(curveAdapter.factoryAt(1), address(curveTwoCryptoFactory));
        assertEq(curveAdapter.factoryAt(2), address(curveTriCryptoFactory));
        assertEq(curveAdapter.factoryMode(address(curveStableFactory)), 1);
        assertEq(curveAdapter.factoryMode(address(curveTwoCryptoFactory)), 2);
        assertEq(curveAdapter.factoryMode(address(curveTriCryptoFactory)), 3);

        AchCurveAdapterBase.FactorySpec[] memory empty = new AchCurveAdapterBase.FactorySpec[](0);
        vm.expectRevert(AchCurveAdapterBase.InvalidConfigLength.selector);
        new AchCurveAdapterBase(address(executor), empty);

        AchCurveAdapterBase.FactorySpec[] memory eoaSpec = new AchCurveAdapterBase.FactorySpec[](1);
        eoaSpec[0] = AchCurveAdapterBase.FactorySpec(stranger, 1);
        vm.expectRevert(AchCurveAdapterBase.InvalidFactory.selector);
        new AchCurveAdapterBase(address(executor), eoaSpec);

        AchCurveAdapterBase.FactorySpec[] memory execSpec = new AchCurveAdapterBase.FactorySpec[](1);
        execSpec[0] = AchCurveAdapterBase.FactorySpec(address(executor), 1);
        vm.expectRevert(AchCurveAdapterBase.InvalidFactory.selector);
        new AchCurveAdapterBase(address(executor), execSpec);

        AchCurveAdapterBase.FactorySpec[] memory badMode = new AchCurveAdapterBase.FactorySpec[](1);
        badMode[0] = AchCurveAdapterBase.FactorySpec(address(curveStableFactory), 4);
        vm.expectRevert(AchCurveAdapterBase.InvalidMode.selector);
        new AchCurveAdapterBase(address(executor), badMode);

        AchCurveAdapterBase.FactorySpec[] memory dupSpec = new AchCurveAdapterBase.FactorySpec[](2);
        dupSpec[0] = AchCurveAdapterBase.FactorySpec(address(curveStableFactory), 1);
        dupSpec[1] = AchCurveAdapterBase.FactorySpec(address(curveStableFactory), 2);
        vm.expectRevert(AchCurveAdapterBase.DuplicateFactory.selector);
        new AchCurveAdapterBase(address(executor), dupSpec);
    }

    function test_adapter11_curveAllThreeModesApprovalResetAndErrors() public {
        MockCurvePool pStable = new MockCurvePool(address(tok0), address(tok1));
        MockCurvePool pTwo = new MockCurvePool(address(tok0), address(tok1));
        MockCurvePool pTri = new MockCurvePool(address(tok0), address(tok1));

        uint24 idx0 = uint24(curveStableFactory.addPool(address(pStable)));
        uint24 idx1 = uint24(curveTwoCryptoFactory.addPool(address(pTwo)));
        uint24 idx2 = uint24(curveTriCryptoFactory.addPool(address(pTri)));

        MockCurvePool[3] memory pools = [pStable, pTwo, pTri];
        address[3] memory facs = [address(curveStableFactory), address(curveTwoCryptoFactory), address(curveTriCryptoFactory)];
        uint24[3] memory idxs = [idx0, idx1, idx2];

        for (uint256 k; k < 3; ++k) {
            tok0.mint(address(pools[k]), 100_000e18);
            tok1.mint(address(pools[k]), 100_000e18);

            // Forward 0 -> 1
            bytes memory payloadFwd = abi.encodePacked(facs[k], idxs[k], uint8(0), uint8(1));
            vm.prank(user);
            uint256 outFwd = executor.execute(
                _req(address(tok0), address(tok1), 10e18),
                _noPartner(),
                _route1(11, 10e18, address(tok1), payloadFwd)
            );
            assertEq(outFwd, 20e18);
            assertEq(tok0.allowance(address(curveAdapter), address(pools[k])), 0);
            assertEq(tok0.balanceOf(address(curveAdapter)), 0);

            // Reverse 1 -> 0
            bytes memory payloadRev = abi.encodePacked(facs[k], idxs[k], uint8(1), uint8(0));
            vm.prank(user);
            uint256 outRev = executor.execute(
                _req(address(tok1), address(tok0), 10e18),
                _noPartner(),
                _route1(11, 10e18, address(tok0), payloadRev)
            );
            assertEq(outRev, 20e18);
            assertEq(tok1.allowance(address(curveAdapter), address(pools[k])), 0);
            assertEq(tok1.balanceOf(address(curveAdapter)), 0);
        }

        // Vyper empty return data succeeds
        pStable.setMode(2);
        bytes memory p0 = abi.encodePacked(address(curveStableFactory), idx0, uint8(0), uint8(1));
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 5e18), _noPartner(), _route1(11, 5e18, address(tok1), p0)),
            10e18
        );
        assertEq(tok0.allowance(address(curveAdapter), address(pStable)), 0);

        // Partial pull -> LeftoverInput
        pStable.setMode(1);
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.LeftoverInput.selector);
        executor.execute(_req(address(tok0), address(tok1), 5e18), _noPartner(), _route1(11, 5e18, address(tok1), p0));

        // Zero output -> ZeroOutput
        pStable.setMode(3);
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.ZeroOutput.selector);
        executor.execute(_req(address(tok0), address(tok1), 5e18), _noPartner(), _route1(11, 5e18, address(tok1), p0));

        // Custom revert bubbled verbatim
        pStable.setMode(4);
        vm.prank(user);
        vm.expectRevert(MockCurvePool.CustomCurveRevert.selector);
        executor.execute(_req(address(tok0), address(tok1), 5e18), _noPartner(), _route1(11, 5e18, address(tok1), p0));

        // Empty revert -> ExchangeFailed
        pStable.setMode(5);
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.ExchangeFailed.selector);
        executor.execute(_req(address(tok0), address(tok1), 5e18), _noPartner(), _route1(11, 5e18, address(tok1), p0));

        // Malformed 4-byte return -> InvalidReturnData
        pStable.setMode(6);
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.InvalidReturnData.selector);
        executor.execute(_req(address(tok0), address(tok1), 5e18), _noPartner(), _route1(11, 5e18, address(tok1), p0));
        pStable.setMode(0);

        // Unknown factory rejected
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.UnknownFactory.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 5e18),
            _noPartner(),
            _route1(11, 5e18, address(tok1), abi.encodePacked(stranger, uint24(0), uint8(0), uint8(1)))
        );

        // Invalid coin index (i == j, i >= 8)
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.InvalidCoinIndex.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 5e18),
            _noPartner(),
            _route1(11, 5e18, address(tok1), abi.encodePacked(address(curveStableFactory), idx0, uint8(0), uint8(0)))
        );
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.InvalidCoinIndex.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 5e18),
            _noPartner(),
            _route1(11, 5e18, address(tok1), abi.encodePacked(address(curveStableFactory), idx0, uint8(0), uint8(8)))
        );

        // Missing pool index -> PoolNotFound
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.PoolNotFound.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 5e18),
            _noPartner(),
            _route1(11, 5e18, address(tok1), abi.encodePacked(address(curveStableFactory), uint24(99), uint8(0), uint8(1)))
        );

        // Swapped coin indices mismatch tokenIn/tokenOut -> InvalidTokens
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 5e18),
            _noPartner(),
            _route1(11, 5e18, address(tok1), abi.encodePacked(address(curveStableFactory), idx0, uint8(1), uint8(0)))
        );

        // Wrong payload length -> InvalidPayload
        vm.prank(user);
        vm.expectRevert(AchCurveAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 5e18),
            _noPartner(),
            _route1(11, 5e18, address(tok1), hex"deadbeef")
        );

        // Non-executor call rejected
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        curveAdapter.swap(address(tok0), address(tok1), 1e18, p0);
    }

    // ── Adapter 12: Fluid DEX T1 Tests ──────────────────────────────────────────────────────

    function test_adapter12_fluidConstructorValidations() public {
        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidDependency.selector);
        new AchFluidDexT1AdapterBase(address(executor), stranger, address(fluidLiquidity), address(weth));

        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidDependency.selector);
        new AchFluidDexT1AdapterBase(address(executor), address(fluidFactory), address(fluidFactory), address(weth));

        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidDependency.selector);
        new AchFluidDexT1AdapterBase(address(executor), address(fluidFactory), address(fluidLiquidity), address(executor));
    }

    function test_adapter12_fluidErc20AndNativeEthPathsAndSecurityGuards() public {
        tok0.mint(address(fluidLiquidity), 100_000e18);
        tok1.mint(address(fluidLiquidity), 100_000e18);
        vm.deal(address(fluidLiquidity), 100 ether);

        // Pool 1: ERC20 / ERC20
        MockFluidDexT1 dexErc =
            new MockFluidDexT1(1, address(fluidLiquidity), address(fluidFactory), address(tok0), address(tok1));
        fluidFactory.register(1, address(dexErc));

        // Pool 2: tok1 / NATIVE_TOKEN (like Base wstETH/ETH & weETH/ETH)
        MockFluidDexT1 dexEth1 =
            new MockFluidDexT1(2, address(fluidLiquidity), address(fluidFactory), address(tok1), NATIVE_TOKEN);
        fluidFactory.register(2, address(dexEth1));

        // Pool 3: NATIVE_TOKEN / tok0
        MockFluidDexT1 dexEth0 =
            new MockFluidDexT1(3, address(fluidLiquidity), address(fluidFactory), NATIVE_TOKEN, address(tok0));
        fluidFactory.register(3, address(dexEth0));

        // 1. ERC20 -> ERC20 both directions (zero approvals!)
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(tok0), address(tok1), 10e18),
                _noPartner(),
                _route1(12, 10e18, address(tok1), abi.encodePacked(uint16(1)))
            ),
            20e18
        );
        assertEq(tok0.allowance(address(fluidAdapter), address(dexErc)), 0);
        assertEq(tok0.allowance(address(fluidAdapter), address(fluidLiquidity)), 0);

        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(tok1), address(tok0), 10e18),
                _noPartner(),
                _route1(12, 10e18, address(tok0), abi.encodePacked(uint16(1)))
            ),
            20e18
        );

        // 2a. Native ETH in -> tok1 out (pool 2, token1 == NATIVE_TOKEN, swap0to1 = false)
        uint256 tok1Before = tok1.balanceOf(user);
        vm.prank(user);
        uint256 outTok1 = executor.execute{value: 1 ether}(
            _req(address(0), address(tok1), 1 ether),
            _noPartner(),
            _route1(12, 1 ether, address(tok1), abi.encodePacked(uint16(2)))
        );
        assertEq(outTok1, 2 ether);
        assertEq(tok1.balanceOf(user) - tok1Before, 2 ether);
        assertEq(address(fluidAdapter).balance, 0);

        // 2b. tok1 in -> Native ETH out (pool 2, token1 == NATIVE_TOKEN, swap0to1 = true)
        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 outEth = executor.execute(
            _req(address(tok1), address(0), 1 ether),
            _noPartner(),
            _route1(12, 1 ether, address(weth), abi.encodePacked(uint16(2)))
        );
        assertEq(outEth, 2 ether);
        assertEq(user.balance - ethBefore, 2 ether);
        assertEq(address(fluidAdapter).balance, 0);
        assertEq(weth.balanceOf(address(fluidAdapter)), 0);

        // 3a. Native ETH in -> tok0 out (pool 3, token0 == NATIVE_TOKEN, swap0to1 = true)
        vm.prank(user);
        assertEq(
            executor.execute{value: 1 ether}(
                _req(address(0), address(tok0), 1 ether),
                _noPartner(),
                _route1(12, 1 ether, address(tok0), abi.encodePacked(uint16(3)))
            ),
            2 ether
        );

        // 3b. tok0 in -> Native ETH out (pool 3, token0 == NATIVE_TOKEN, swap0to1 = false)
        ethBefore = user.balance;
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(tok0), address(0), 1 ether),
                _noPartner(),
                _route1(12, 1 ether, address(weth), abi.encodePacked(uint16(3)))
            ),
            2 ether
        );
        assertEq(user.balance - ethBefore, 2 ether);

        // Rejections: dexId == 0, bad length, unknown dexId, isDex == false
        vm.prank(user);
        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 1e18),
            _noPartner(),
            _route1(12, 1e18, address(tok1), abi.encodePacked(uint16(0)))
        );

        vm.prank(user);
        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 1e18),
            _noPartner(),
            _route1(12, 1e18, address(tok1), hex"000102")
        );

        vm.prank(user);
        vm.expectRevert(AchFluidDexT1AdapterBase.PoolNotFound.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 1e18),
            _noPartner(),
            _route1(12, 1e18, address(tok1), abi.encodePacked(uint16(99)))
        );

        fluidFactory.setIsDex(address(dexErc), false);
        vm.prank(user);
        vm.expectRevert(AchFluidDexT1AdapterBase.PoolNotFound.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 1e18),
            _noPartner(),
            _route1(12, 1e18, address(tok1), abi.encodePacked(uint16(1)))
        );
        fluidFactory.setIsDex(address(dexErc), true);

        // Liquidity mismatch -> InvalidLiquidity
        dexErc.setLiquidity(stranger);
        vm.prank(user);
        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidLiquidity.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 1e18),
            _noPartner(),
            _route1(12, 1e18, address(tok1), abi.encodePacked(uint16(1)))
        );
        dexErc.setLiquidity(address(fluidLiquidity));

        // Token mismatch -> InvalidTokens
        vm.prank(user);
        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(usdc), address(tok1), 1e18),
            _noPartner(),
            _route1(12, 1e18, address(tok1), abi.encodePacked(uint16(1)))
        );

        // Spoofed dexCallback outside swap -> InvalidCallbackSender
        vm.prank(address(dexErc));
        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidCallbackSender.selector);
        fluidAdapter.dexCallback(address(tok0), 1e18);

        vm.prank(stranger);
        vm.expectRevert(AchFluidDexT1AdapterBase.InvalidCallbackSender.selector);
        fluidAdapter.dexCallback(address(tok0), 1e18);

        // Adversarial dex callback modes: 1=missing cb, 2=wrong token, 3=wrong amount, 4=replay cb, 5=zero out
        bytes4[5] memory expectedErrs = [
            AchFluidDexT1AdapterBase.MissingCallback.selector,
            AchFluidDexT1AdapterBase.InvalidCallbackData.selector,
            AchFluidDexT1AdapterBase.InvalidCallbackData.selector,
            AchFluidDexT1AdapterBase.InvalidCallbackSender.selector,
            AchFluidDexT1AdapterBase.ZeroOutput.selector
        ];
        for (uint8 m = 1; m <= 5; ++m) {
            dexErc.setMode(m);
            vm.prank(user);
            vm.expectRevert(expectedErrs[m - 1]);
            executor.execute(
                _req(address(tok0), address(tok1), 1e18),
                _noPartner(),
                _route1(12, 1e18, address(tok1), abi.encodePacked(uint16(1)))
            );
        }
        dexErc.setMode(0);

        // Native output sends 0 ETH -> ZeroOutput
        dexEth1.setMode(6);
        vm.prank(user);
        vm.expectRevert(AchFluidDexT1AdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(tok1), address(0), 1 ether),
            _noPartner(),
            _route1(12, 1 ether, address(weth), abi.encodePacked(uint16(2)))
        );
        dexEth1.setMode(0);

        // Stray ETH from unauthorized sender rejected
        vm.prank(stranger);
        (bool okEth,) = address(fluidAdapter).call{value: 1 ether}("");
        assertFalse(okEth);

        // Non-executor call rejected
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        fluidAdapter.swap(address(tok0), address(tok1), 1e18, abi.encodePacked(uint16(1)));
    }

    // ── Adapter 13: WOOFi V2.2 Tests ────────────────────────────────────────────────────────

    function test_adapter13_woofiPushSwapAndErrors() public {
        vm.expectRevert(AchWooFiV2AdapterBase.InvalidDependency.selector);
        new AchWooFiV2AdapterBase(address(executor), stranger);

        vm.expectRevert(AchWooFiV2AdapterBase.InvalidDependency.selector);
        new AchWooFiV2AdapterBase(address(executor), address(executor));

        tok0.mint(address(wooPP), 100_000e18);
        tok1.mint(address(wooPP), 100_000e18);
        wooPP.sync(address(tok0));
        wooPP.sync(address(tok1));

        // Happy paths both directions, 0-byte payload, zero approvals
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(13, 10e18, address(tok1), "")),
            20e18
        );
        assertEq(tok0.allowance(address(woofiAdapter), address(wooPP)), 0);

        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(13, 10e18, address(tok0), "")),
            20e18
        );

        // Non-empty payload rejected
        vm.prank(user);
        vm.expectRevert(AchWooFiV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(13, 10e18, address(tok1), hex"01")
        );

        // Zero output rejected
        wooPP.setMode(1);
        vm.prank(user);
        vm.expectRevert(AchWooFiV2AdapterBase.ZeroOutput.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(13, 10e18, address(tok1), ""));
        wooPP.setMode(0);

        // Direct InvalidSwap checks + onlyExecutor
        vm.prank(address(executor));
        vm.expectRevert(AchWooFiV2AdapterBase.InvalidSwap.selector);
        woofiAdapter.swap(address(tok0), address(tok0), 1e18, "");

        vm.prank(address(executor));
        vm.expectRevert(AchWooFiV2AdapterBase.InvalidSwap.selector);
        woofiAdapter.swap(address(tok0), address(tok1), 0, "");

        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        woofiAdapter.swap(address(tok0), address(tok1), 1e18, "");
    }

    // ── Adapter 14: DODO V2 Tests ───────────────────────────────────────────────────────────

    function test_adapter14_dodoConstructorAndSwapsAndErrors() public {
        assertEq(dodoAdapter.factoryCount(), 2);
        assertEq(dodoAdapter.factoryAt(0), address(dodoDppFactory));
        assertEq(dodoAdapter.factoryAt(1), address(dodoDvmFactory));
        assertTrue(dodoAdapter.isFactory(address(dodoDppFactory)));
        assertTrue(dodoAdapter.isFactory(address(dodoDvmFactory)));

        address[] memory empty = new address[](0);
        vm.expectRevert(AchDodoV2AdapterBase.InvalidConfigLength.selector);
        new AchDodoV2AdapterBase(address(executor), empty);

        address[] memory eoaArr = new address[](1);
        eoaArr[0] = stranger;
        vm.expectRevert(AchDodoV2AdapterBase.InvalidFactory.selector);
        new AchDodoV2AdapterBase(address(executor), eoaArr);

        address[] memory dupArr = new address[](2);
        dupArr[0] = address(dodoDppFactory);
        dupArr[1] = address(dodoDppFactory);
        vm.expectRevert(AchDodoV2AdapterBase.DuplicateFactory.selector);
        new AchDodoV2AdapterBase(address(executor), dupArr);

        // Register two pools for (tok0, tok1) on DPP factory so we also test poolIndex == 1
        MockDodoPool pool0 = new MockDodoPool(address(tok0), address(tok1));
        MockDodoPool pool1 = new MockDodoPool(address(tok0), address(tok1));
        tok0.mint(address(pool0), 100_000e18);
        tok1.mint(address(pool0), 100_000e18);
        pool0.sync();
        tok0.mint(address(pool1), 100_000e18);
        tok1.mint(address(pool1), 100_000e18);
        pool1.sync();

        dodoDppFactory.addPool(address(tok0), address(tok1), address(pool0));
        dodoDppFactory.addPool(address(tok0), address(tok1), address(pool1));

        // sellBase (flags = 0x01) on poolIndex = 0
        bytes memory sellBasePayload = abi.encodePacked(address(dodoDppFactory), uint8(0x01), uint16(0));
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(tok0), address(tok1), 10e18),
                _noPartner(),
                _route1(14, 10e18, address(tok1), sellBasePayload)
            ),
            20e18
        );
        assertEq(tok0.allowance(address(dodoAdapter), address(pool0)), 0);

        // sellQuote (flags = 0x00) on poolIndex = 1
        bytes memory sellQuotePayload = abi.encodePacked(address(dodoDppFactory), uint8(0x00), uint16(1));
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(tok1), address(tok0), 10e18),
                _noPartner(),
                _route1(14, 10e18, address(tok0), sellQuotePayload)
            ),
            20e18
        );

        // Unknown factory rejected
        vm.prank(user);
        vm.expectRevert(AchDodoV2AdapterBase.UnknownFactory.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(14, 10e18, address(tok1), abi.encodePacked(stranger, uint8(0x01), uint16(0)))
        );

        // Non-zero reserved flag bits -> InvalidPayload
        vm.prank(user);
        vm.expectRevert(AchDodoV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(14, 10e18, address(tok1), abi.encodePacked(address(dodoDppFactory), uint8(0x02), uint16(0)))
        );

        // Wrong payload length -> InvalidPayload
        vm.prank(user);
        vm.expectRevert(AchDodoV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(14, 10e18, address(tok1), abi.encodePacked(address(dodoDppFactory), uint8(0x01)))
        );

        // Out-of-bounds poolIndex -> PoolNotFound
        vm.prank(user);
        vm.expectRevert(AchDodoV2AdapterBase.PoolNotFound.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(14, 10e18, address(tok1), abi.encodePacked(address(dodoDppFactory), uint8(0x01), uint16(5)))
        );

        // Zero output -> ZeroOutput
        pool0.setMode(1);
        vm.prank(user);
        vm.expectRevert(AchDodoV2AdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(14, 10e18, address(tok1), sellBasePayload)
        );
        pool0.setMode(0);

        // Non-executor rejected
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        dodoAdapter.swap(address(tok0), address(tok1), 1e18, sellBasePayload);
    }

    // ── Adapter 15: Maverick V2 Tests ───────────────────────────────────────────────────────

    function test_adapter15_maverickV2CompactTickLimitAndAdversarialCallbacks() public {
        // Pin exact Maverick V2 callback selector 0x67ca7c91
        assertEq(IMaverickV2SwapCallback.maverickV2SwapCallback.selector, bytes4(0x67ca7c91));

        vm.expectRevert(AchMaverickV2AdapterBase.InvalidDependency.selector);
        new AchMaverickV2AdapterBase(address(executor), stranger);

        MockMaverickV2Pool mavPool = new MockMaverickV2Pool(address(tok0), address(tok1));
        MockMaverickV2Pool roguePool = new MockMaverickV2Pool(address(tok0), address(tok1));
        tok0.mint(address(mavPool), 100_000e18);
        tok1.mint(address(mavPool), 100_000e18);
        tok0.mint(address(roguePool), 100_000e18);
        tok1.mint(address(roguePool), 100_000e18);
        mavFactory.setFactoryPool(address(mavPool), true);

        // 20-byte compact payload: tokenAIn = true -> type(int32).max
        bytes memory p20 = abi.encodePacked(address(mavPool));
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(15, 10e18, address(tok1), p20)),
            20e18
        );
        assertEq(mavPool.lastTickLimit(), type(int32).max);

        // 20-byte compact payload: tokenAIn = false -> type(int32).min
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(15, 10e18, address(tok0), p20)),
            20e18
        );
        assertEq(mavPool.lastTickLimit(), type(int32).min);

        // 24-byte payload with explicit negative int32 tickLimit
        int32 customTick = -12345;
        bytes memory p24 = abi.encodePacked(address(mavPool), uint32(customTick));
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(15, 10e18, address(tok0), p24)),
            20e18
        );
        assertEq(mavPool.lastTickLimit(), customTick);

        // Non-factory pool rejected -> PoolNotFound
        vm.prank(user);
        vm.expectRevert(AchMaverickV2AdapterBase.PoolNotFound.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(15, 10e18, address(tok1), abi.encodePacked(address(roguePool)))
        );

        // Token mismatch -> InvalidTokens
        vm.prank(user);
        vm.expectRevert(AchMaverickV2AdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(usdc), address(tok1), 10e18), _noPartner(), _route1(15, 10e18, address(tok1), p20)
        );

        // Bad payload length -> InvalidPayload
        vm.prank(user);
        vm.expectRevert(AchMaverickV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(15, 10e18, address(tok1), abi.encodePacked(address(mavPool), uint8(1)))
        );

        // Spoofed callback outside swap -> InvalidCallbackSender
        vm.prank(address(mavPool));
        vm.expectRevert(AchMaverickV2AdapterBase.InvalidCallbackSender.selector);
        mavAdapter.maverickV2SwapCallback(address(tok0), 10e18, 20e18, "");

        vm.prank(stranger);
        vm.expectRevert(AchMaverickV2AdapterBase.InvalidCallbackSender.selector);
        mavAdapter.maverickV2SwapCallback(address(tok0), 10e18, 20e18, "");

        // Adversarial pool modes:
        // 1=partial fill in cb, 2=partial fill in return, 3=missing cb, 4=wrong cb token, 5=zero cb out, 6=replay cb
        bytes4[6] memory expectedErrs = [
            AchMaverickV2AdapterBase.PartialFill.selector,
            AchMaverickV2AdapterBase.PartialFill.selector,
            AchMaverickV2AdapterBase.MissingCallback.selector,
            AchMaverickV2AdapterBase.InvalidCallbackData.selector,
            AchMaverickV2AdapterBase.ZeroOutput.selector,
            AchMaverickV2AdapterBase.InvalidCallbackSender.selector
        ];
        for (uint8 m = 1; m <= 6; ++m) {
            mavPool.setMode(m);
            vm.prank(user);
            vm.expectRevert(expectedErrs[m - 1]);
            executor.execute(
                _req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(15, 10e18, address(tok1), p20)
            );
        }
        mavPool.setMode(0);

        // Non-executor call rejected
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        mavAdapter.swap(address(tok0), address(tok1), 1e18, p20);
    }

    // ── Adapter 16: Sky / Spark PSM3 Tests ──────────────────────────────────────────────────

    function test_adapter16_skyPsm3AllPairsApprovalResetAndErrors() public {
        assertEq(psm3Adapter.USDC(), address(usdc));
        assertEq(psm3Adapter.USDS(), address(usds));
        assertEq(psm3Adapter.SUSDS(), address(susds));

        // Constructor rejections
        vm.expectRevert(AchSkyPSM3AdapterBase.InvalidDependency.selector);
        new AchSkyPSM3AdapterBase(address(executor), stranger);

        MockSparkPSM3 dupPsm = new MockSparkPSM3(address(usdc), address(usdc), address(susds));
        vm.expectRevert(AchSkyPSM3AdapterBase.InvalidDependency.selector);
        new AchSkyPSM3AdapterBase(address(executor), address(dupPsm));

        MockSparkPSM3 zeroPsm = new MockSparkPSM3(address(0), address(usds), address(susds));
        vm.expectRevert(AchSkyPSM3AdapterBase.InvalidDependency.selector);
        new AchSkyPSM3AdapterBase(address(executor), address(zeroPsm));

        usdc.mint(address(psm3), 100_000e18);
        usds.mint(address(psm3), 100_000e18);
        susds.mint(address(psm3), 100_000e18);

        // Test all 6 ordered pairs among {USDC, USDS, SUSDS}
        address[3] memory stables = [address(usdc), address(usds), address(susds)];
        for (uint256 a; a < 3; ++a) {
            for (uint256 b; b < 3; ++b) {
                if (a == b) continue;
                vm.prank(user);
                uint256 out = executor.execute(
                    _req(stables[a], stables[b], 10e18),
                    _noPartner(),
                    _route1(16, 10e18, stables[b], "")
                );
                assertEq(out, 10e18);
                assertEq(IERC20(stables[a]).allowance(address(psm3Adapter), address(psm3)), 0);
                assertEq(IERC20(stables[a]).balanceOf(address(psm3Adapter)), 0);
            }
        }

        // Non-empty payload rejected
        vm.prank(user);
        vm.expectRevert(AchSkyPSM3AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(usdc), address(usds), 10e18), _noPartner(), _route1(16, 10e18, address(usds), hex"00")
        );

        // Unsupported token rejected
        vm.prank(user);
        vm.expectRevert(AchSkyPSM3AdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(tok0), address(usds), 10e18), _noPartner(), _route1(16, 10e18, address(usds), "")
        );
        vm.prank(user);
        vm.expectRevert(AchSkyPSM3AdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(usdc), address(tok0), 10e18), _noPartner(), _route1(16, 10e18, address(tok0), "")
        );

        // Partial pull -> LeftoverInput
        psm3.setMode(1);
        vm.prank(user);
        vm.expectRevert(AchSkyPSM3AdapterBase.LeftoverInput.selector);
        executor.execute(
            _req(address(usdc), address(usds), 10e18), _noPartner(), _route1(16, 10e18, address(usds), "")
        );

        // Zero output -> ZeroOutput
        psm3.setMode(2);
        vm.prank(user);
        vm.expectRevert(AchSkyPSM3AdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(usdc), address(usds), 10e18), _noPartner(), _route1(16, 10e18, address(usds), "")
        );
        psm3.setMode(0);

        // Non-executor call rejected
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        psm3Adapter.swap(address(usdc), address(usds), 1e18, "");
    }
}
