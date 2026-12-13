// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {RouteAdapterBase, IRouteExecutorPayerBase} from "../src/adapters/RouteAdapterBase.sol";
import {AchSolidlyV2AdapterBase, ISolidlyFactoryGetPair} from "../src/adapters/AchSolidlyV2AdapterBase.sol";
import {AchInfinityCLAdapterBase} from "../src/adapters/AchInfinityCLAdapterBase.sol";
import {AchInfinityBinAdapterBase} from "../src/adapters/AchInfinityBinAdapterBase.sol";
import {
    AchVirtualsBondingAdapterBase,
    IBondingBase,
    IFFactoryBase
} from "../src/adapters/AchVirtualsBondingAdapterBase.sol";
import {Currency, BalanceDelta} from "../src/interfaces/ISharedBase.sol";
import {
    InfinityCLPoolKey,
    IInfinityCLManager,
    IInfinityVault,
    IInfinityLockCallback
} from "../src/interfaces/IInfinityCLBase.sol";
import {BinPoolKey, IBinPoolManager} from "../src/interfaces/IInfinityBinBase.sol";
import {MockERC20, MockWETH9, MockPermit2Witness} from "./mocks/BaseTestMocks.sol";
import {MockSolidlyPool} from "./mocks/DexMocks.sol";

// ── Local Wave-1 Mocks ──────────────────────────────────────────────────────────────────────

contract MockSolidlyGetPairFactory is ISolidlyFactoryGetPair {
    mapping(bytes32 => address) private _pairs;

    function createPair(address tokenA, address tokenB, bool stable, uint256 feeBps, bool reverseOrder)
        external
        returns (address pair)
    {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        (address p0, address p1) = reverseOrder ? (t1, t0) : (t0, t1);
        pair = address(new MockSolidlyPool(p0, p1, stable, feeBps));
        _pairs[keccak256(abi.encode(t0, t1, stable))] = pair;
    }

    function getPair(address tokenA, address tokenB, bool stable) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return _pairs[keccak256(abi.encode(t0, t1, stable))];
    }
}

contract MockInfinityHook {
    uint256 public calls;
    uint24 public lastFee;
    bytes32 public lastParameters;
    bytes32 public lastHookDataHash;
    address public reenterTarget;
    bytes public reenterData;

    function setReenter(address target_, bytes calldata data_) external {
        reenterTarget = target_;
        reenterData = data_;
    }

    function onSwap(uint24 fee, bytes32 parameters, bytes calldata hookData) external {
        calls++;
        lastFee = fee;
        lastParameters = parameters;
        lastHookDataHash = keccak256(hookData);
        if (reenterTarget != address(0)) {
            (bool ok, bytes memory err) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(err, 32), mload(err))
                }
            }
        }
    }
}

contract MockInfinityVaultV2 is IInfinityVault {
    using SafeERC20 for IERC20;

    mapping(address => bool) public isManager;
    address public locker;
    uint256 public unsettled;
    uint8 public mode; // 0 ok, 1 tamper cb, 2 skip cb, 3 replay cb, 5 bad settle return, 6 unsettled delta, 7 skip take transfer
    uint256 public lastCallbackReturnLen;
    address private _synced;
    uint256 private _reserve;
    mapping(address => mapping(address => int256)) private _currencyDelta;

    function setManager(address mgr, bool allowed) external {
        isManager[mgr] = allowed;
    }

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function currencyDelta(address settler, Currency currency) external view override returns (int256) {
        return _currencyDelta[settler][Currency.unwrap(currency)];
    }

    function account(address who, address currency, int256 amount) external {
        require(isManager[msg.sender] && locker == who, "account");
        _account(who, currency, amount);
    }

    function _account(address who, address currency, int256 amount) private {
        int256 prev = _currencyDelta[who][currency];
        int256 next = prev + amount;
        if (prev == 0 && next != 0) unsettled++;
        if (prev != 0 && next == 0) unsettled--;
        _currencyDelta[who][currency] = next;
    }

    function lock(bytes calldata data) external override returns (bytes memory result) {
        require(locker == address(0), "locked");
        locker = msg.sender;
        if (mode == 2) {
            locker = address(0);
            return "";
        }
        result = IInfinityLockCallback(msg.sender).lockAcquired(mode == 1 ? bytes.concat(data, hex"00") : data);
        lastCallbackReturnLen = result.length;
        if (mode == 3) {
            IInfinityLockCallback(msg.sender).lockAcquired(data);
        }
        require(unsettled == 0, "vault unsettled");
        locker = address(0);
    }

    function sync(Currency currency) external override {
        require(locker == msg.sender, "locker");
        _synced = Currency.unwrap(currency);
        if (_synced != address(0)) {
            _reserve = IERC20(_synced).balanceOf(address(this));
        }
    }

    function settle() external payable override returns (uint256 paid) {
        require(locker == msg.sender, "locker");
        if (_synced == address(0)) {
            paid = msg.value;
        } else {
            require(msg.value == 0, "nonzero value");
            paid = IERC20(_synced).balanceOf(address(this)) - _reserve;
        }
        if (mode != 6) _account(msg.sender, _synced, int256(paid));
        _synced = address(0);
        if (mode == 5) return paid + 1;
    }

    function take(Currency currency, address to, uint256 amount) external override {
        address c = Currency.unwrap(currency);
        require(locker == msg.sender && _currencyDelta[msg.sender][c] >= int256(amount), "take");
        _account(msg.sender, c, -int256(amount));
        if (mode != 7) {
            if (c == address(0)) {
                (bool ok,) = to.call{value: amount}("");
                require(ok, "eth take");
            } else {
                IERC20(c).safeTransfer(to, amount);
            }
        }
    }

    receive() external payable {}
}

contract MockInfinityCLManagerV2 is IInfinityCLManager {
    address public immutable override vault;
    uint8 public mode; // 0 ok, 1 partial fill, 2 negative out, 3 vault delta mismatch, 4 zero out, 5 over-pull
    uint256 public rateBps = 20000;

    uint24 public lastFee;
    bytes32 public lastParameters;
    address public lastHooks;
    uint160 public lastLimit;
    bytes32 public lastHookDataHash;

    constructor(address vault_) {
        vault = vault_;
    }

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function swap(InfinityCLPoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        override
        returns (BalanceDelta)
    {
        require(key.poolManager == address(this) && params.amountSpecified < 0, "swap");
        require(MockInfinityVaultV2(payable(vault)).locker() == msg.sender, "no lock");

        lastFee = key.fee;
        lastParameters = key.parameters;
        lastHooks = key.hooks;
        lastLimit = params.sqrtPriceLimitX96;
        lastHookDataHash = keccak256(hookData);

        if (key.hooks != address(0)) {
            MockInfinityHook(key.hooks).onSwap(key.fee, key.parameters, hookData);
        }

        uint256 input = uint256(-params.amountSpecified);
        int128 owed = -int128(uint128(mode == 1 ? input - 1 : mode == 5 ? input + 1 : input));
        int128 output = mode == 2 ? int128(-1) : mode == 4 ? int128(0) : int128(uint128((input * rateBps) / 10000));
        int128 amount0 = params.zeroForOne ? owed : output;
        int128 amount1 = params.zeroForOne ? output : owed;

        MockInfinityVaultV2(payable(vault)).account(msg.sender, Currency.unwrap(key.currency0), int256(amount0));
        MockInfinityVaultV2(payable(vault)).account(
            msg.sender, Currency.unwrap(key.currency1), int256(amount1) + (mode == 3 ? int256(1) : int256(0))
        );
        return BalanceDelta.wrap((int256(amount0) << 128) | int256(uint256(uint128(amount1))));
    }
}

contract MockInfinityBinManager is IBinPoolManager {
    address public immutable override vault;
    uint8 public mode; // 0 ok, 1 partial fill, 2 negative out, 3 vault delta mismatch, 4 zero out, 5 over-pull
    uint256 public rateBps = 20000;

    bool public lastSwapForY;
    int128 public lastAmountSpecified;
    uint24 public lastFee;
    bytes32 public lastParameters;
    address public lastHooks;
    bytes32 public lastHookDataHash;

    constructor(address vault_) {
        vault = vault_;
    }

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function swap(BinPoolKey memory key, bool swapForY, int128 amountSpecified, bytes calldata hookData)
        external
        override
        returns (int256)
    {
        require(key.poolManager == address(this) && amountSpecified < 0, "bin swap");
        require(MockInfinityVaultV2(payable(vault)).locker() == msg.sender, "no lock");

        lastSwapForY = swapForY;
        lastAmountSpecified = amountSpecified;
        lastFee = key.fee;
        lastParameters = key.parameters;
        lastHooks = key.hooks;
        lastHookDataHash = keccak256(hookData);

        if (key.hooks != address(0)) {
            MockInfinityHook(key.hooks).onSwap(key.fee, key.parameters, hookData);
        }

        uint256 input = uint256(-int256(amountSpecified));
        int128 owed = -int128(uint128(mode == 1 ? input - 1 : mode == 5 ? input + 1 : input));
        int128 output = mode == 2 ? int128(-1) : mode == 4 ? int128(0) : int128(uint128((input * rateBps) / 10000));
        int128 amount0 = swapForY ? owed : output;
        int128 amount1 = swapForY ? output : owed;

        MockInfinityVaultV2(payable(vault)).account(msg.sender, key.currency0, int256(amount0));
        MockInfinityVaultV2(payable(vault)).account(
            msg.sender, key.currency1, int256(amount1) + (mode == 3 ? int256(1) : int256(0))
        );
        return (int256(amount0) << 128) | int256(uint256(uint128(amount1)));
    }
}

contract MockVirtualsPair {
    uint256 public marker = 1;
}

contract MockVirtualsFactory is IFFactoryBase {
    mapping(bytes32 => address) private _pairs;

    function setPair(address tokenA, address tokenB, address pair) external {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        _pairs[keccak256(abi.encode(t0, t1))] = pair;
    }

    function getPair(address tokenA, address tokenB) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return _pairs[keccak256(abi.encode(t0, t1))];
    }
}

contract MockVirtualsFRouter {
    using SafeERC20 for IERC20;

    uint256 public rateBps = 20000;
    uint8 public mode; // 0 ok, 1 leftover input (pull amountIn - 1), 2 zero output

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function executeTrade(address payer, address tokenIn, address tokenOut, uint256 amountIn)
        external
        returns (uint256 out)
    {
        uint256 pullAmt = mode == 1 ? amountIn - 1 : amountIn;
        IERC20(tokenIn).safeTransferFrom(payer, address(this), pullAmt);
        if (mode == 2) return 0;
        out = (amountIn * rateBps) / 10000;
        IERC20(tokenOut).safeTransfer(payer, out);
    }
}

contract MockVirtualsBonding is IBondingBase {
    MockVirtualsFRouter public immutable fRouter;
    address public immutable assetToken;
    bool public returnFalse;
    address public reenterTarget;
    bytes public reenterData;
    uint256 public lastMinOut;
    uint256 public lastDeadline;

    constructor(address fRouter_, address assetToken_) {
        fRouter = MockVirtualsFRouter(fRouter_);
        assetToken = assetToken_;
    }

    function setReturnFalse(bool v) external {
        returnFalse = v;
    }

    function setReenter(address target_, bytes calldata data_) external {
        reenterTarget = target_;
        reenterData = data_;
    }

    function buy(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline)
        external
        payable
        override
        returns (bool)
    {
        lastMinOut = amountOutMin;
        lastDeadline = deadline;
        if (reenterTarget != address(0)) {
            (bool ok, bytes memory err) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(err, 32), mload(err))
                }
            }
        }
        fRouter.executeTrade(msg.sender, assetToken, tokenAddress, amountIn);
        return !returnFalse;
    }

    function sell(uint256 amountIn, address tokenAddress, uint256 amountOutMin, uint256 deadline)
        external
        override
        returns (bool)
    {
        lastMinOut = amountOutMin;
        lastDeadline = deadline;
        if (reenterTarget != address(0)) {
            (bool ok, bytes memory err) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(err, 32), mload(err))
                }
            }
        }
        fRouter.executeTrade(msg.sender, tokenAddress, assetToken, amountIn);
        return !returnFalse;
    }
}

contract MockReentrantExecutor is IRouteExecutorPayerBase {
    using SafeERC20 for IERC20;

    function pay(address token, address to, uint256 amount) external override {
        IERC20(token).safeTransfer(to, amount);
    }

    function triggerSwap(address adapter, address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data)
        external
    {
        AchVirtualsBondingAdapterBase(adapter).swap(tokenIn, tokenOut, amountIn, data);
    }
}

// ── Test Suite ──────────────────────────────────────────────────────────────────────────────

contract AdaptersWave1CoreTest is Test {
    address internal safe = address(0x5AFE);
    address internal op = address(0x0F01);
    address internal newOp = address(0x0F02);
    address internal user = address(0x1111);
    address internal stranger = address(0xBAD);

    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event HookDenied(address indexed hook, bool denied);

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    AchRouteExecutorBase internal executor;

    MockERC20 internal tok0;
    MockERC20 internal tok1;
    MockERC20 internal virtualToken;
    MockERC20 internal memeV1;
    MockERC20 internal memeV4;

    // Adapter 9: Solidly V2 (mode 4 getPair)
    MockSolidlyGetPairFactory internal solidlyGetPairFactory;
    AchSolidlyV2AdapterBase internal solidlyAdapter;

    // Adapters 8 & 19: PancakeSwap Infinity CL & Bin
    MockInfinityVaultV2 internal infVault;
    MockInfinityCLManagerV2 internal clManager;
    MockInfinityBinManager internal binManager;
    MockInfinityHook internal clHook;
    MockInfinityHook internal binHook;
    AchInfinityCLAdapterBase internal clAdapter;
    AchInfinityBinAdapterBase internal binAdapter;

    // Adapter 6: Virtuals Bonding (V1 + V4)
    MockVirtualsFactory internal v1Factory;
    MockVirtualsFRouter internal v1Router;
    MockVirtualsBonding internal v1Bonding;
    MockVirtualsFactory internal v4Factory;
    MockVirtualsFRouter internal v4Router;
    MockVirtualsBonding internal v4Bonding;
    AchVirtualsBondingAdapterBase internal virtualsAdapter;

    function setUp() public {
        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        executor = new AchRouteExecutorBase(safe, op, safe, 0, address(weth), address(permit2));

        MockERC20 a = new MockERC20("Token A", "TOKA", 18);
        MockERC20 b = new MockERC20("Token B", "TOKB", 18);
        if (address(a) < address(b)) {
            tok0 = a;
            tok1 = b;
        } else {
            tok0 = b;
            tok1 = a;
        }
        virtualToken = new MockERC20("Virtual Protocol", "VIRTUAL", 18);
        memeV1 = new MockERC20("Meme V1", "MV1", 18);
        memeV4 = new MockERC20("Meme V4", "MV4", 18);

        // Adapter 9: Solidly V2 with mode 4 (`getPair(a,b,bool)`)
        solidlyGetPairFactory = new MockSolidlyGetPairFactory();
        address[] memory solF = new address[](1);
        solF[0] = address(solidlyGetPairFactory);
        uint8[] memory solM = new uint8[](1);
        solM[0] = 4; // MODE_3ARG_GETPAIR
        solidlyAdapter = new AchSolidlyV2AdapterBase(address(executor), solF, solM);

        // Adapters 8 & 19: Infinity CL & Bin sharing one Vault
        infVault = new MockInfinityVaultV2();
        clManager = new MockInfinityCLManagerV2(address(infVault));
        binManager = new MockInfinityBinManager(address(infVault));
        infVault.setManager(address(clManager), true);
        infVault.setManager(address(binManager), true);
        clHook = new MockInfinityHook();
        binHook = new MockInfinityHook();

        clAdapter = new AchInfinityCLAdapterBase(
            address(executor), address(infVault), address(clManager), address(weth), safe, op
        );
        binAdapter = new AchInfinityBinAdapterBase(
            address(executor), address(infVault), address(binManager), address(weth), safe, op
        );

        // Adapter 6: Virtuals Multi-Bonding (V1 + V4)
        v1Factory = new MockVirtualsFactory();
        v1Router = new MockVirtualsFRouter();
        v1Bonding = new MockVirtualsBonding(address(v1Router), address(virtualToken));

        v4Factory = new MockVirtualsFactory();
        v4Router = new MockVirtualsFRouter();
        v4Bonding = new MockVirtualsBonding(address(v4Router), address(virtualToken));

        AchVirtualsBondingAdapterBase.BondingSpec[] memory specs =
            new AchVirtualsBondingAdapterBase.BondingSpec[](2);
        specs[0] = AchVirtualsBondingAdapterBase.BondingSpec({
            bonding: address(v1Bonding),
            fRouter: address(v1Router),
            fFactory: address(v1Factory),
            assetToken: address(virtualToken)
        });
        specs[1] = AchVirtualsBondingAdapterBase.BondingSpec({
            bonding: address(v4Bonding),
            fRouter: address(v4Router),
            fFactory: address(v4Factory),
            assetToken: address(virtualToken)
        });
        virtualsAdapter = new AchVirtualsBondingAdapterBase(address(executor), specs);

        vm.startPrank(safe);
        executor.addInitialAdapter(6, address(virtualsAdapter));
        executor.addInitialAdapter(8, address(clAdapter));
        executor.addInitialAdapter(9, address(solidlyAdapter));
        executor.addInitialAdapter(19, address(binAdapter));
        executor.activate();
        vm.stopPrank();

        // Fund user & pools/vaults/routers
        vm.deal(user, 100 ether);
        vm.deal(address(infVault), 100 ether);

        tok0.mint(user, 1_000_000e18);
        tok1.mint(user, 1_000_000e18);
        tok0.mint(address(infVault), 1_000_000e18);
        tok1.mint(address(infVault), 1_000_000e18);

        virtualToken.mint(user, 1_000_000e18);
        memeV1.mint(user, 1_000_000e18);
        memeV4.mint(user, 1_000_000e18);

        virtualToken.mint(address(v1Router), 1_000_000e18);
        memeV1.mint(address(v1Router), 1_000_000e18);
        virtualToken.mint(address(v4Router), 1_000_000e18);
        memeV4.mint(address(v4Router), 1_000_000e18);

        vm.startPrank(user);
        tok0.approve(address(executor), type(uint256).max);
        tok1.approve(address(executor), type(uint256).max);
        virtualToken.approve(address(executor), type(uint256).max);
        memeV1.approve(address(executor), type(uint256).max);
        memeV4.approve(address(executor), type(uint256).max);
        vm.stopPrank();
    }

    function _route1(uint16 adapterId, address tokenOut, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(10e18), uint8(1), adapterId, tokenOut, uint16(data.length), data
        );
    }

    function _route1Amt(uint16 adapterId, uint128 amt, address tokenOut, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            uint8(3), uint8(0), uint8(1), amt, uint8(1), adapterId, tokenOut, uint16(data.length), data
        );
    }

    function _dagRoute1(uint16 adapterId, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodePacked(
            uint8(4), uint8(0), uint8(2), uint8(1), uint8(0), uint8(1), adapterId, uint16(10000), uint16(data.length), data
        );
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

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    // 1. Adapter 9: AchSolidlyV2AdapterBase Mode 4 (`getPair(address,address,bool)`)
    // ═══════════════════════════════════════════════════════════════════════════════════════════

    function test_solidly_mode4_happyPathVolatileAndStableAndSelector() public {
        assertEq(ISolidlyFactoryGetPair.getPair.selector, bytes4(0x6801cc30));
        assertEq(solidlyAdapter.MODE_3ARG_GETPAIR(), 4);
        assertEq(solidlyAdapter.factoryMode(address(solidlyGetPairFactory)), 4);

        address volPair = solidlyGetPairFactory.createPair(address(tok0), address(tok1), false, 30, false);
        address stablePair = solidlyGetPairFactory.createPair(address(tok0), address(tok1), true, 5, true);

        tok0.mint(volPair, 100_000e18);
        tok1.mint(volPair, 100_000e18);
        MockSolidlyPool(volPair).syncReserves();

        tok0.mint(stablePair, 100_000e18);
        tok1.mint(stablePair, 100_000e18);
        MockSolidlyPool(stablePair).syncReserves();

        assertEq(solidlyAdapter.poolFor(address(tok0), address(tok1), address(solidlyGetPairFactory), false), volPair);
        assertEq(solidlyAdapter.poolFor(address(tok1), address(tok0), address(solidlyGetPairFactory), true), stablePair);

        bytes memory vol21 = abi.encodePacked(address(solidlyGetPairFactory), uint8(0));
        bytes memory st21 = abi.encodePacked(address(solidlyGetPairFactory), uint8(1));
        bytes memory st64 = abi.encode(address(solidlyGetPairFactory), true);

        vm.startPrank(user);
        assertGt(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), vol21)),
            9.9e18
        );
        assertGt(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(9, address(tok0), vol21)),
            9.9e18
        );
        assertGt(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), st21)),
            9.99e18
        );
        assertGt(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(9, address(tok0), st64)),
            9.99e18
        );
        vm.stopPrank();
    }

    function test_solidly_mode4_rejectsUnknownFactoryZeroPairAndMalformed() public {
        // Zero pair (uncreated pair for tok0/tok1) reverts PoolNotFound
        bytes memory vol21 = abi.encodePacked(address(solidlyGetPairFactory), uint8(0));
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.PoolNotFound.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), vol21));

        // Unknown factory reverts UnknownFactory
        bytes memory unknown21 = abi.encodePacked(address(0x9999), uint8(0));
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.UnknownFactory.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(9, address(tok1), unknown21));

        // 20-byte payload without stable flag reverts InvalidPayload on mode 4
        vm.prank(user);
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(9, address(tok1), abi.encodePacked(address(solidlyGetPairFactory)))
        );

        // Constructor rejects mode 0 & mode 5, and rejects executor as factory
        address[] memory f = new address[](1);
        f[0] = address(solidlyGetPairFactory);
        uint8[] memory m = new uint8[](1);

        m[0] = 0;
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidMode.selector);
        new AchSolidlyV2AdapterBase(address(executor), f, m);

        m[0] = 5;
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidMode.selector);
        new AchSolidlyV2AdapterBase(address(executor), f, m);

        f[0] = address(executor);
        m[0] = 4;
        vm.expectRevert(AchSolidlyV2AdapterBase.InvalidFactory.selector);
        new AchSolidlyV2AdapterBase(address(executor), f, m);
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    // 2. Adapter 8: AchInfinityCLAdapterBase (Legacy 6B + V2 Dynamic Fee/Hooks + deniedHook)
    // ═══════════════════════════════════════════════════════════════════════════════════════════

    function test_infinityCL_constructorValidationAndGovernance() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new AchInfinityCLAdapterBase(address(executor), address(infVault), address(clManager), address(weth), address(0), op);

        // Owner/operator cannot equal privileged addresses or self
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidDependency.selector);
        new AchInfinityCLAdapterBase(
            address(executor), address(infVault), address(clManager), address(weth), address(infVault), op
        );

        vm.expectRevert(AchInfinityCLAdapterBase.InvalidDependency.selector);
        new AchInfinityCLAdapterBase(
            address(executor), address(infVault), address(clManager), address(weth), safe, address(clManager)
        );

        address predictedSelf = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidDependency.selector);
        new AchInfinityCLAdapterBase(
            address(executor), address(infVault), address(clManager), address(weth), safe, predictedSelf
        );

        // Mismatched manager.vault() != vault_
        MockInfinityVaultV2 otherVault = new MockInfinityVaultV2();
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidDependency.selector);
        new AchInfinityCLAdapterBase(address(executor), address(otherVault), address(clManager), address(weth), safe, op);

        // Safe-only mode (initialOperator == address(0)) allowed without OperatorUpdated event
        vm.recordLogs();
        AchInfinityCLAdapterBase safeOnly = new AchInfinityCLAdapterBase(
            address(executor), address(infVault), address(clManager), address(weth), safe, address(0)
        );
        assertEq(safeOnly.operator(), address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 opSig = keccak256("OperatorUpdated(address,address)");
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != opSig);
        }

        // renounceOwnership permanently reverts
        vm.prank(safe);
        vm.expectRevert(AchInfinityCLAdapterBase.OwnershipRequired.selector);
        clAdapter.renounceOwnership();
    }

    function test_infinityCL_legacy6B_v2DynamicFeeHookedHookData_andNativeEth() public {
        // 1. Legacy 6B hookless ERC-20 both directions
        bytes memory legacy6 = abi.encodePacked(uint8(0), uint24(500), uint16(60));
        assertEq(legacy6.length, 6);
        vm.startPrank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), legacy6)),
            20e18
        );
        assertEq(clManager.lastHooks(), address(0));
        assertEq(clManager.lastParameters(), bytes32(uint256(60) << 16));
        assertEq(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(8, address(tok0), legacy6)),
            20e18
        );
        vm.stopPrank();

        // 2. Compact V2 dynamic-fee hooked + hookData
        uint16 bitmap = 0x00c0;
        bytes memory hookExtra = hex"deadbeef1234";
        bytes memory v2Hooked = abi.encodePacked(
            uint8(clAdapter.FLAG_COMPACT_V2() | clAdapter.FLAG_HAS_HOOKS() | clAdapter.FLAG_HAS_HOOK_DATA()),
            clAdapter.DYNAMIC_FEE_FLAG(),
            int24(60),
            address(clHook),
            bitmap,
            hookExtra
        );
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), v2Hooked)),
            20e18
        );
        assertEq(clHook.calls(), 1);
        assertEq(clHook.lastFee(), clAdapter.DYNAMIC_FEE_FLAG());
        assertEq(clHook.lastParameters(), bytes32((uint256(60) << 16) | uint256(bitmap)));
        assertEq(clHook.lastHookDataHash(), keccak256(hookExtra));

        // 3. Compact V2 native ETH unwrap (ETH -> tok1) & wrap (tok1 -> ETH) with hooks + limit + hookData
        uint160 customLimit = 4295128750;
        bytes memory v2EthHooked = abi.encodePacked(
            uint8(
                clAdapter.FLAG_COMPACT_V2() | clAdapter.FLAG_NATIVE_ETH() | clAdapter.FLAG_HAS_HOOKS()
                    | clAdapter.FLAG_HAS_LIMIT() | clAdapter.FLAG_HAS_HOOK_DATA()
            ),
            clAdapter.DYNAMIC_FEE_FLAG(),
            int24(10),
            address(clHook),
            uint16(0x3fff),
            customLimit,
            hex"aa55"
        );
        uint256 tok1Before = tok1.balanceOf(user);
        vm.prank(user);
        uint256 outTok = executor.execute{value: 1 ether}(
            _req(address(0), address(tok1), 1 ether), _noPartner(), _route1Amt(8, 1 ether, address(tok1), v2EthHooked)
        );
        assertEq(outTok, 2 ether);
        assertEq(tok1.balanceOf(user) - tok1Before, 2 ether);
        assertEq(clManager.lastLimit(), customLimit);

        // Legacy 6B native ETH wrap (tok1 -> ETH)
        bytes memory legacy6Eth = abi.encodePacked(clAdapter.FLAG_NATIVE_ETH(), uint24(500), uint16(10));
        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 outEth = executor.execute(
            _req(address(tok1), address(0), 1 ether), _noPartner(), _route1Amt(8, 1 ether, address(weth), legacy6Eth)
        );
        assertEq(outEth, 2 ether);
        assertEq(user.balance - ethBefore, 2 ether);
    }

    function test_infinityCL_deniedHookOperatorDenyOnlyVsSafeOwner() public {
        bytes memory v2Hooked = abi.encodePacked(
            uint8(clAdapter.FLAG_COMPACT_V2() | clAdapter.FLAG_HAS_HOOKS()),
            clAdapter.DYNAMIC_FEE_FLAG(),
            int24(60),
            address(clHook),
            uint16(0x0080)
        );

        // Stranger rejected
        vm.prank(stranger);
        vm.expectRevert(AchInfinityCLAdapterBase.Unauthorized.selector);
        clAdapter.setHookDenied(address(clHook), true);

        // Operator CANNOT un-deny or change operator
        vm.startPrank(op);
        vm.expectRevert(AchInfinityCLAdapterBase.Unauthorized.selector);
        clAdapter.setHookDenied(address(clHook), false);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        clAdapter.setOperator(newOp);

        // Operator CAN deny
        vm.expectEmit(true, false, false, true);
        emit HookDenied(address(clHook), true);
        clAdapter.setHookDenied(address(clHook), true);
        vm.stopPrank();
        assertTrue(clAdapter.deniedHook(address(clHook)));

        // Denied hook reverts immediately on swap
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.HookIsDenied.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), v2Hooked));

        // Operator still CANNOT un-deny
        vm.prank(op);
        vm.expectRevert(AchInfinityCLAdapterBase.Unauthorized.selector);
        clAdapter.setHookDenied(address(clHook), false);

        // Safe owner CAN un-deny -> swap works again
        vm.prank(safe);
        clAdapter.setHookDenied(address(clHook), false);
        assertFalse(clAdapter.deniedHook(address(clHook)));

        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), v2Hooked)),
            20e18
        );

        // Operator rotation revokes old operator
        vm.prank(safe);
        clAdapter.setOperator(newOp);
        vm.prank(op);
        vm.expectRevert(AchInfinityCLAdapterBase.Unauthorized.selector);
        clAdapter.setHookDenied(address(clHook), true);
    }

    function test_infinityCL_unauthorizedCallbackPartialFillAndMalformedPayloads() public {
        // Unauthorized lockAcquired
        vm.prank(stranger);
        vm.expectRevert(AchInfinityCLAdapterBase.NotVault.selector);
        clAdapter.lockAcquired(hex"1234");

        // Malicious hook reentering lockAcquired
        clHook.setReenter(address(clAdapter), abi.encodeWithSelector(clAdapter.lockAcquired.selector, hex"00"));
        bytes memory v2Hooked = abi.encodePacked(
            uint8(clAdapter.FLAG_COMPACT_V2() | clAdapter.FLAG_HAS_HOOKS()),
            uint24(500),
            int24(60),
            address(clHook),
            uint16(0x0080)
        );
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.NotVault.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), v2Hooked));
        clHook.setReenter(address(0), "");

        // Partial fill reverts
        clManager.setMode(1);
        bytes memory legacy6 = abi.encodePacked(uint8(0), uint24(500), uint16(60));
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.PartialFill.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), legacy6));
        clManager.setMode(0);

        // Vault delta mismatch reverts
        clManager.setMode(3);
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.VaultDeltaMismatch.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(8, address(tok1), legacy6));
        clManager.setMode(0);

        // Stray ETH reverts InvalidNativeSender
        vm.deal(stranger, 2 ether);
        vm.prank(stranger);
        (bool sent, bytes memory err) = address(clAdapter).call{value: 1 ether}("");
        assertFalse(sent);
        assertEq(bytes4(err), AchInfinityCLAdapterBase.InvalidNativeSender.selector);

        // Malformed V2 unknown flag bit (0x82)
        bytes memory badFlagRoute = _route1(8, address(tok1), abi.encodePacked(uint8(0x82), uint24(500), int24(60)));
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidPayload.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), badFlagRoute);

        // Malformed hooksBitmap bit 14 (0x4000)
        bytes memory badBitmapRoute = _route1(
            8,
            address(tok1),
            abi.encodePacked(
                uint8(clAdapter.FLAG_COMPACT_V2() | clAdapter.FLAG_HAS_HOOKS()),
                uint24(500),
                int24(60),
                address(clHook),
                uint16(0x4000)
            )
        );
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidParameters.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), badBitmapRoute);

        // Hookless with DYNAMIC_FEE_FLAG rejected
        bytes memory badDynFeeRoute = _route1(
            8, address(tok1), abi.encodePacked(clAdapter.FLAG_COMPACT_V2(), clAdapter.DYNAMIC_FEE_FLAG(), int24(60))
        );
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.HookOrFeeUnsupported.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), badDynFeeRoute);

        // FLAG_HAS_HOOK_DATA without FLAG_HAS_HOOKS rejected
        bytes memory orphanHookDataRoute = _route1(
            8,
            address(tok1),
            abi.encodePacked(uint8(clAdapter.FLAG_COMPACT_V2() | clAdapter.FLAG_HAS_HOOK_DATA()), uint24(500), int24(60), hex"aa")
        );
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidHookData.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), orphanHookDataRoute);

        // hookData > MAX_HOOK_DATA (1025 bytes) rejected
        bytes memory oversized = new bytes(1025);
        bytes memory oversizedHookDataRoute = _route1(
            8,
            address(tok1),
            abi.encodePacked(
                uint8(clAdapter.FLAG_COMPACT_V2() | clAdapter.FLAG_HAS_HOOKS() | clAdapter.FLAG_HAS_HOOK_DATA()),
                uint24(500),
                int24(60),
                address(clHook),
                uint16(0x0080),
                oversized
            )
        );
        vm.prank(user);
        vm.expectRevert(AchInfinityCLAdapterBase.InvalidHookData.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), oversizedHookDataRoute);
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    // 3. Adapter 19: AchInfinityBinAdapterBase (Hookless 6B + V2 Dynamic Fee/Hooks + Native ETH)
    // ═══════════════════════════════════════════════════════════════════════════════════════════

    function test_infinityBin_hookless6B_v2DynamicFeeHooked_andNativeEth() public {
        // 1. Hookless 6B ERC-20 both directions (swapForY = true and false)
        bytes memory b6 = abi.encodePacked(uint8(0), uint24(1000), uint16(25));
        assertEq(b6.length, 6);

        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(19, address(tok1), b6)),
            20e18
        );
        assertTrue(binManager.lastSwapForY());
        assertEq(binManager.lastAmountSpecified(), -int128(int256(10e18)));
        assertEq(binManager.lastParameters(), bytes32(uint256(25) << 16));

        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok1), address(tok0), 10e18), _noPartner(), _route1(19, address(tok0), b6)),
            20e18
        );
        assertFalse(binManager.lastSwapForY());

        // 2. Compact V2 dynamic-fee hooked + hookData + max binStep 2500
        bytes memory hookExtra = hex"cafebabe";
        bytes memory v2Bin = abi.encodePacked(
            uint8(binAdapter.FLAG_COMPACT_V2() | binAdapter.FLAG_HAS_HOOKS() | binAdapter.FLAG_HAS_HOOK_DATA()),
            binAdapter.DYNAMIC_FEE_FLAG(),
            uint16(2500),
            address(binHook),
            uint16(0x3fff),
            hookExtra
        );
        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(19, address(tok1), v2Bin)),
            20e18
        );
        assertEq(binHook.calls(), 1);
        assertEq(binHook.lastFee(), binAdapter.DYNAMIC_FEE_FLAG());
        assertEq(binHook.lastParameters(), bytes32((uint256(2500) << 16) | uint256(0x3fff)));
        assertEq(binHook.lastHookDataHash(), keccak256(hookExtra));

        // 3. Native ETH unwrap (ETH -> tok1) & wrap (tok1 -> ETH)
        bytes memory b6Eth = abi.encodePacked(binAdapter.FLAG_NATIVE_ETH(), uint24(500), uint16(10));
        uint256 tok1Before = tok1.balanceOf(user);
        vm.prank(user);
        uint256 outTok = executor.execute{value: 1 ether}(
            _req(address(0), address(tok1), 1 ether), _noPartner(), _route1Amt(19, 1 ether, address(tok1), b6Eth)
        );
        assertEq(outTok, 2 ether);
        assertEq(tok1.balanceOf(user) - tok1Before, 2 ether);

        uint256 ethBefore = user.balance;
        vm.prank(user);
        uint256 outEth = executor.execute(
            _req(address(tok1), address(0), 1 ether), _noPartner(), _route1Amt(19, 1 ether, address(weth), b6Eth)
        );
        assertEq(outEth, 2 ether);
        assertEq(user.balance - ethBefore, 2 ether);
    }

    function test_infinityBin_deniedHook_binStep_amountOverflow_andPartialFill() public {
        bytes memory v2Bin = abi.encodePacked(
            uint8(binAdapter.FLAG_COMPACT_V2() | binAdapter.FLAG_HAS_HOOKS()),
            binAdapter.DYNAMIC_FEE_FLAG(),
            uint16(50),
            address(binHook),
            uint16(0x0040)
        );

        // Operator deny-only vs Safe owner
        vm.prank(op);
        vm.expectRevert(AchInfinityBinAdapterBase.Unauthorized.selector);
        binAdapter.setHookDenied(address(binHook), false);

        vm.prank(op);
        binAdapter.setHookDenied(address(binHook), true);

        vm.prank(user);
        vm.expectRevert(AchInfinityBinAdapterBase.HookIsDenied.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(19, address(tok1), v2Bin));

        vm.prank(safe);
        binAdapter.setHookDenied(address(binHook), false);

        vm.prank(user);
        assertEq(
            executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(19, address(tok1), v2Bin)),
            20e18
        );

        // binStep == 0 reverts InvalidParameters (both 6B and V2)
        vm.prank(user);
        vm.expectRevert(AchInfinityBinAdapterBase.InvalidParameters.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(19, address(tok1), abi.encodePacked(uint8(0), uint24(500), uint16(0)))
        );

        bytes memory binStepZeroV2Route =
            _route1(19, address(tok1), abi.encodePacked(binAdapter.FLAG_COMPACT_V2(), uint24(500), uint16(0)));
        vm.prank(user);
        vm.expectRevert(AchInfinityBinAdapterBase.InvalidParameters.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), binStepZeroV2Route);

        // binStep == 2501 (> 2500) reverts InvalidParameters
        vm.prank(user);
        vm.expectRevert(AchInfinityBinAdapterBase.InvalidParameters.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(19, address(tok1), abi.encodePacked(uint8(0), uint24(500), uint16(2501)))
        );

        // amountIn > type(int128).max reverts InvalidAmount (via DAG route AND direct executor call)
        uint256 overInt128Max = uint256(uint128(type(int128).max)) + 1;
        bytes memory b6 = abi.encodePacked(uint8(0), uint24(500), uint16(25));
        tok0.mint(user, overInt128Max);
        vm.prank(user);
        vm.expectRevert(AchInfinityBinAdapterBase.InvalidAmount.selector);
        executor.execute(
            _req(address(tok0), address(tok1), overInt128Max), _noPartner(), _dagRoute1(19, b6)
        );

        vm.prank(address(executor));
        vm.expectRevert(AchInfinityBinAdapterBase.InvalidAmount.selector);
        binAdapter.swap(address(tok0), address(tok1), overInt128Max, b6);

        // Partial fill reverts PartialFill
        binManager.setMode(1);
        vm.prank(user);
        vm.expectRevert(AchInfinityBinAdapterBase.PartialFill.selector);
        executor.execute(_req(address(tok0), address(tok1), 10e18), _noPartner(), _route1(19, address(tok1), b6));
        binManager.setMode(0);

        // Unauthorized callback & renounceOwnership revert
        vm.prank(stranger);
        vm.expectRevert(AchInfinityBinAdapterBase.NotVault.selector);
        binAdapter.lockAcquired(hex"00");

        vm.prank(safe);
        vm.expectRevert(AchInfinityBinAdapterBase.OwnershipRequired.selector);
        binAdapter.renounceOwnership();

        // Unknown flag bit 0x88 (Bin has no limit flag) reverts InvalidPayload
        vm.prank(user);
        vm.expectRevert(AchInfinityBinAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tok0), address(tok1), 10e18),
            _noPartner(),
            _route1(19, address(tok1), abi.encodePacked(uint8(0x88), uint24(500), uint16(25)))
        );
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════════
    // 4. Adapter 6: AchVirtualsBondingAdapterBase (Multi-Bonding V1 & V4 + Strict Accounting)
    // ═══════════════════════════════════════════════════════════════════════════════════════════

    function test_virtuals_multiBondingV1AndV4BuySellAndApprovalReset() public {
        assertEq(virtualsAdapter.bondingCount(), 2);
        assertEq(virtualsAdapter.bondingAt(0), address(v1Bonding));
        assertEq(virtualsAdapter.bondingAt(1), address(v4Bonding));

        (address r1, address f1, address a1) = virtualsAdapter.bondingConfigs(address(v1Bonding));
        assertEq(r1, address(v1Router));
        assertEq(f1, address(v1Factory));
        assertEq(a1, address(virtualToken));

        MockVirtualsPair pairV1 = new MockVirtualsPair();
        MockVirtualsPair pairV4 = new MockVirtualsPair();
        v1Factory.setPair(address(memeV1), address(virtualToken), address(pairV1));
        v4Factory.setPair(address(memeV4), address(virtualToken), address(pairV4));

        bytes memory v1Data = abi.encodePacked(address(v1Bonding));
        bytes memory v4Data = abi.encodePacked(address(v4Bonding));

        // V1 Buy (VIRTUAL -> memeV1)
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(virtualToken), address(memeV1), 10e18), _noPartner(), _route1(6, address(memeV1), v1Data)
            ),
            20e18
        );
        assertEq(v1Bonding.lastMinOut(), 1);
        assertEq(v1Bonding.lastDeadline(), block.timestamp);
        assertEq(virtualToken.allowance(address(virtualsAdapter), address(v1Router)), 0);

        // V1 Sell (memeV1 -> VIRTUAL)
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(memeV1), address(virtualToken), 10e18),
                _noPartner(),
                _route1(6, address(virtualToken), v1Data)
            ),
            20e18
        );
        assertEq(memeV1.allowance(address(virtualsAdapter), address(v1Router)), 0);

        // V4 Buy (VIRTUAL -> memeV4)
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(virtualToken), address(memeV4), 10e18), _noPartner(), _route1(6, address(memeV4), v4Data)
            ),
            20e18
        );
        assertEq(virtualToken.allowance(address(virtualsAdapter), address(v4Router)), 0);

        // V4 Sell (memeV4 -> VIRTUAL)
        vm.prank(user);
        assertEq(
            executor.execute(
                _req(address(memeV4), address(virtualToken), 10e18),
                _noPartner(),
                _route1(6, address(virtualToken), v4Data)
            ),
            20e18
        );
        assertEq(memeV4.allowance(address(virtualsAdapter), address(v4Router)), 0);

        // Adapter holds zero residual balances
        assertEq(virtualToken.balanceOf(address(virtualsAdapter)), 0);
        assertEq(memeV1.balanceOf(address(virtualsAdapter)), 0);
        assertEq(memeV4.balanceOf(address(virtualsAdapter)), 0);
    }

    function test_virtuals_reverts_unknownBondingMissingPairLeftoverZeroOutputAndReentrancy() public {
        MockVirtualsPair pairV1 = new MockVirtualsPair();
        v1Factory.setPair(address(memeV1), address(virtualToken), address(pairV1));
        bytes memory v1Data = abi.encodePacked(address(v1Bonding));

        // Unknown bonding reverts UnknownBonding
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.UnknownBonding.selector);
        executor.execute(
            _req(address(virtualToken), address(memeV1), 10e18),
            _noPartner(),
            _route1(6, address(memeV1), abi.encodePacked(address(0x9999)))
        );

        // Non-20B payload reverts InvalidPayload
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(virtualToken), address(memeV1), 10e18),
            _noPartner(),
            _route1(6, address(memeV1), abi.encode(address(v1Bonding)))
        );

        // Missing pair (memeV4 not registered on v1Factory) reverts PairNotFound
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.PairNotFound.selector);
        executor.execute(
            _req(address(virtualToken), address(memeV4), 10e18), _noPartner(), _route1(6, address(memeV4), v1Data)
        );

        // EOA pair (no code) reverts PairNotFound
        v1Factory.setPair(address(memeV4), address(virtualToken), address(0xE0A5));
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.PairNotFound.selector);
        executor.execute(
            _req(address(virtualToken), address(memeV4), 10e18), _noPartner(), _route1(6, address(memeV4), v1Data)
        );

        // Neither token is assetToken reverts InvalidTokens
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(memeV1), address(memeV4), 10e18), _noPartner(), _route1(6, address(memeV4), v1Data)
        );

        // Leftover input (router pulls amountIn - 1) reverts PartialInput
        v1Router.setMode(1);
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.PartialInput.selector);
        executor.execute(
            _req(address(virtualToken), address(memeV1), 10e18), _noPartner(), _route1(6, address(memeV1), v1Data)
        );
        v1Router.setMode(0);

        // Zero output reverts ZeroOutput
        v1Router.setMode(2);
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(virtualToken), address(memeV1), 10e18), _noPartner(), _route1(6, address(memeV1), v1Data)
        );
        v1Router.setMode(0);

        // Bonding returning false reverts SwapFailed
        v1Bonding.setReturnFalse(true);
        vm.prank(user);
        vm.expectRevert(AchVirtualsBondingAdapterBase.SwapFailed.selector);
        executor.execute(
            _req(address(virtualToken), address(memeV1), 10e18), _noPartner(), _route1(6, address(memeV1), v1Data)
        );
        v1Bonding.setReturnFalse(false);

        // Only executor allowed
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        virtualsAdapter.swap(address(virtualToken), address(memeV1), 10e18, v1Data);

        // Constructor validations: empty specs, duplicate bonding, EOA/executor address
        AchVirtualsBondingAdapterBase.BondingSpec[] memory empty = new AchVirtualsBondingAdapterBase.BondingSpec[](0);
        vm.expectRevert(AchVirtualsBondingAdapterBase.InvalidConfig.selector);
        new AchVirtualsBondingAdapterBase(address(executor), empty);

        AchVirtualsBondingAdapterBase.BondingSpec[] memory dup = new AchVirtualsBondingAdapterBase.BondingSpec[](2);
        dup[0] = AchVirtualsBondingAdapterBase.BondingSpec(
            address(v1Bonding), address(v1Router), address(v1Factory), address(virtualToken)
        );
        dup[1] = dup[0];
        vm.expectRevert(AchVirtualsBondingAdapterBase.DuplicateBonding.selector);
        new AchVirtualsBondingAdapterBase(address(executor), dup);

        AchVirtualsBondingAdapterBase.BondingSpec[] memory badExec = new AchVirtualsBondingAdapterBase.BondingSpec[](1);
        badExec[0] = AchVirtualsBondingAdapterBase.BondingSpec(
            address(executor), address(v1Router), address(v1Factory), address(virtualToken)
        );
        vm.expectRevert(AchVirtualsBondingAdapterBase.InvalidConfig.selector);
        new AchVirtualsBondingAdapterBase(address(executor), badExec);

        // EIP-1153 CTX_SWAP reentrancy guard catches reentrant swap even from executor
        MockReentrantExecutor mockExec = new MockReentrantExecutor();
        AchVirtualsBondingAdapterBase.BondingSpec[] memory single = new AchVirtualsBondingAdapterBase.BondingSpec[](1);
        single[0] = AchVirtualsBondingAdapterBase.BondingSpec(
            address(v1Bonding), address(v1Router), address(v1Factory), address(virtualToken)
        );
        AchVirtualsBondingAdapterBase reentAdapter = new AchVirtualsBondingAdapterBase(address(mockExec), single);
        virtualToken.mint(address(mockExec), 20e18);

        v1Bonding.setReenter(
            address(mockExec),
            abi.encodeWithSelector(
                mockExec.triggerSwap.selector,
                address(reentAdapter),
                address(virtualToken),
                address(memeV1),
                1e18,
                v1Data
            )
        );
        vm.expectRevert(AchVirtualsBondingAdapterBase.ActiveSwap.selector);
        mockExec.triggerSwap(address(reentAdapter), address(virtualToken), address(memeV1), 10e18, v1Data);
        v1Bonding.setReenter(address(0), "");
    }
}
