// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {RouteAdapterBase, IRouteExecutorPayerBase} from "../src/adapters/RouteAdapterBase.sol";
import {AchBalancerV2AdapterBase, IBalancerV2Vault} from "../src/adapters/AchBalancerV2AdapterBase.sol";
import {AchBalancerV3AdapterBase, IBalancerV3Vault} from "../src/adapters/AchBalancerV3AdapterBase.sol";
import {AchERC4626AdapterBase} from "../src/adapters/AchERC4626AdapterBase.sol";
import {
    AchMetricAdapterBase,
    IMetricFactory,
    IMetricPool,
    MetricPoolImmutables
} from "../src/adapters/AchMetricAdapterBase.sol";
import {
    AchOracleAmmAdapterBase,
    IElfoMofi,
    ILiquidFiEntry,
    ISpireVault
} from "../src/adapters/AchOracleAmmAdapterBase.sol";
import {MockERC20, MockWETH9, MockPermit2Witness} from "./mocks/BaseTestMocks.sol";

// ── Self-Contained Mocks ────────────────────────────────────────────────────────────────────

contract MockReentrantExecutor is IRouteExecutorPayerBase {
    function pay(address token, address to, uint256 amount) external override {
        require(IERC20(token).transfer(to, amount), "pay transfer failed");
    }

    function callSwap(address adapter, address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data)
        external
    {
        (bool ok, bytes memory ret) = adapter.call(
            abi.encodeWithSignature("swap(address,address,uint256,bytes)", tokenIn, tokenOut, amountIn, data)
        );
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

contract MockBalancerV2Vault is IBalancerV2Vault {
    uint256 public rateBps = 9900;
    bool public returnZeroOut;
    uint256 public pullLessBy;
    bool public reenterOnce;
    address public reenterExecutor;
    address public reenterAdapter;
    bytes public reenterData;

    bytes32 public lastPoolId;
    uint256 public lastAllowanceSeen;
    address public lastRecipient;

    function setConfig(uint256 rateBps_, bool returnZeroOut_, uint256 pullLessBy_) external {
        rateBps = rateBps_;
        returnZeroOut = returnZeroOut_;
        pullLessBy = pullLessBy_;
    }

    function armReenter(address exec_, address adapter_, bytes calldata data_) external {
        reenterOnce = true;
        reenterExecutor = exec_;
        reenterAdapter = adapter_;
        reenterData = data_;
    }

    function swap(
        SingleSwap memory singleSwap,
        FundManagement memory funds,
        uint256 limit,
        uint256 deadline
    ) external payable override returns (uint256 amountCalculated) {
        require(singleSwap.kind == SwapKind.GIVEN_IN, "bad kind");
        require(funds.sender == msg.sender, "bad sender");
        require(!funds.fromInternalBalance && !funds.toInternalBalance, "internal balance");
        require(deadline >= block.timestamp, "expired");
        require(limit >= 1, "bad limit");

        lastPoolId = singleSwap.poolId;
        lastRecipient = funds.recipient;
        lastAllowanceSeen = IERC20(singleSwap.assetIn).allowance(msg.sender, address(this));

        if (reenterOnce) {
            reenterOnce = false;
            MockReentrantExecutor(reenterExecutor).callSwap(
                reenterAdapter, singleSwap.assetIn, singleSwap.assetOut, singleSwap.amount, reenterData
            );
        }

        uint256 pullAmt = singleSwap.amount - pullLessBy;
        if (pullAmt > 0) {
            require(IERC20(singleSwap.assetIn).transferFrom(msg.sender, address(this), pullAmt), "pull failed");
        }

        if (returnZeroOut) return 0;

        amountCalculated = (singleSwap.amount * rateBps) / 10_000;
        require(IERC20(singleSwap.assetOut).transfer(funds.recipient, amountCalculated), "out transfer failed");
    }
}

contract MockBalancerV3Vault is IBalancerV3Vault {
    mapping(address => bool) public isPoolRegistered;
    mapping(address => uint256) public recordedBalance;
    uint256 public rateBps = 9950;
    bool public unlocked;

    bool public skipCallback;
    bool public tamperCallback;
    bool public replayCallback;
    bool public returnZeroOut;
    uint256 public partialAmtInOffset;
    uint256 public settleCreditOffset;

    address public lastPool;
    uint256 public lastAmountIn;
    uint256 public lastAmountOut;

    function registerPool(address pool) external {
        isPoolRegistered[pool] = true;
    }

    function syncToken(address token) external {
        recordedBalance[token] = IERC20(token).balanceOf(address(this));
    }

    function setFaults(
        bool skipCallback_,
        bool tamperCallback_,
        bool replayCallback_,
        bool returnZeroOut_,
        uint256 partialAmtInOffset_,
        uint256 settleCreditOffset_
    ) external {
        skipCallback = skipCallback_;
        tamperCallback = tamperCallback_;
        replayCallback = replayCallback_;
        returnZeroOut = returnZeroOut_;
        partialAmtInOffset = partialAmtInOffset_;
        settleCreditOffset = settleCreditOffset_;
    }

    function unlock(bytes calldata data) external override returns (bytes memory result) {
        require(!unlocked, "already unlocked");
        unlocked = true;

        if (!skipCallback) {
            bytes memory payload = data;
            if (tamperCallback) {
                // Corrupt the encoded callback bytes argument passed to balancerV3Callback(bytes)
                bytes memory badRaw = hex"deadbeef";
                payload = abi.encodeCall(AchBalancerV3AdapterBase.balancerV3Callback, (badRaw));
            }
            (bool ok, bytes memory ret) = msg.sender.call(payload);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
            result = ret;

            if (replayCallback) {
                (bool ok2, bytes memory ret2) = msg.sender.call(data);
                if (!ok2) {
                    assembly ("memory-safe") {
                        revert(add(ret2, 32), mload(ret2))
                    }
                }
            }
        }

        unlocked = false;
    }

    function swap(VaultSwapParams memory p)
        external
        override
        returns (uint256 amountCalculated, uint256 amountIn, uint256 amountOut)
    {
        require(unlocked, "locked");
        require(p.kind == SwapKind.EXACT_IN, "bad kind");
        require(isPoolRegistered[p.pool], "unregistered pool");
        require(p.limitRaw >= 1, "bad limit");

        lastPool = p.pool;
        amountIn = p.amountGivenRaw - partialAmtInOffset;
        amountOut = returnZeroOut ? 0 : (p.amountGivenRaw * rateBps) / 10_000;
        amountCalculated = amountOut;
        lastAmountIn = amountIn;
        lastAmountOut = amountOut;
    }

    function settle(IERC20 token, uint256 amountHint) external override returns (uint256 credit) {
        require(unlocked, "locked");
        uint256 cur = token.balanceOf(address(this));
        uint256 prev = recordedBalance[address(token)];
        require(cur >= prev, "underflow");
        uint256 delta = cur - prev;
        recordedBalance[address(token)] = cur;
        uint256 rawCredit = delta < amountHint ? delta : amountHint;
        credit = rawCredit >= settleCreditOffset ? rawCredit - settleCreditOffset : 0;
    }

    function sendTo(IERC20 token, address to, uint256 amount) external override {
        require(unlocked, "locked");
        require(token.transfer(to, amount), "sendTo failed");
        recordedBalance[address(token)] = token.balanceOf(address(this));
    }
}

contract MockERC4626Vault is MockERC20 {
    address public immutable assetToken;
    uint256 public sharesPerAssetBps = 20_000; // 1 asset = 2 shares by default
    bool public returnZeroShares;
    bool public returnZeroAssets;
    uint256 public pullLessBy;
    uint256 public burnLessBy;

    constructor(address assetToken_, string memory name_, string memory symbol_) MockERC20(name_, symbol_, 18) {
        assetToken = assetToken_;
    }

    function asset() external view returns (address) {
        return assetToken;
    }

    function setFaults(bool zeroShares_, bool zeroAssets_, uint256 pullLessBy_, uint256 burnLessBy_) external {
        returnZeroShares = zeroShares_;
        returnZeroAssets = zeroAssets_;
        pullLessBy = pullLessBy_;
        burnLessBy = burnLessBy_;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        uint256 toPull = assets - pullLessBy;
        if (toPull > 0) {
            require(IERC20(assetToken).transferFrom(msg.sender, address(this), toPull), "asset pull failed");
        }
        if (returnZeroShares) return 0;

        shares = (assets * sharesPerAssetBps) / 10_000;
        totalSupply += shares;
        balanceOf[receiver] += shares;
        emit Transfer(address(0), receiver, shares);
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        require(msg.sender == owner, "not share owner");
        uint256 toBurn = shares - burnLessBy;
        require(balanceOf[owner] >= toBurn, "share balance");
        balanceOf[owner] -= toBurn;
        totalSupply -= toBurn;
        emit Transfer(owner, address(0), toBurn);

        if (returnZeroAssets) return 0;

        assets = (shares * 10_000) / sharesPerAssetBps;
        require(IERC20(assetToken).transfer(receiver, assets), "asset send failed");
    }
}

contract MockBadAssetVault {
    address public badAsset;

    constructor(address badAsset_) {
        badAsset = badAsset_;
    }

    function asset() external view returns (address) {
        return badAsset;
    }
}

interface IMetricCallbackTarget {
    function metricOmmSwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

contract MockMetricFactory is IMetricFactory {
    mapping(uint256 => address) public override idxToPool;

    function setPool(uint256 idx, address pool) external {
        idxToPool[idx] = pool;
    }
}

contract MockMetricPool is IMetricPool {
    address public immFactory;
    address public immutable token0;
    address public immutable token1;

    uint256 public rateBps = 9800;
    bool public skipCallback;
    bool public replayCallback;
    uint256 public partialOwedReduction;
    bool public nonNegativeOutDelta;

    bool public lastZeroForOne;
    int128 public lastAmountSpecified;
    uint128 public lastPriceLimitX64;

    error PriceLimitBlocksBuy();
    error IncorrectDelta();

    constructor(address factory_, address token0_, address token1_) {
        immFactory = factory_;
        token0 = token0_;
        token1 = token1_;
    }

    function setImmFactory(address factory_) external {
        immFactory = factory_;
    }

    function setFaults(
        bool skipCallback_,
        bool replayCallback_,
        uint256 partialOwedReduction_,
        bool nonNegativeOutDelta_
    ) external {
        skipCallback = skipCallback_;
        replayCallback = replayCallback_;
        partialOwedReduction = partialOwedReduction_;
        nonNegativeOutDelta = nonNegativeOutDelta_;
    }

    function getImmutables() external view override returns (MetricPoolImmutables memory imm) {
        imm.factory = immFactory;
        imm.token0 = token0;
        imm.token1 = token1;
        imm.token0ScaleMultiplier = 1;
        imm.token1ScaleMultiplier = 1;
    }

    function swap(
        address recipient,
        bool zeroForOne,
        int128 amountSpecified,
        uint128 priceLimitX64,
        bytes calldata callbackData,
        bytes calldata
    ) external override returns (int128 amount0Delta, int128 amount1Delta) {
        require(amountSpecified > 0, "exact in only");
        // Mirrors real MetricOmmPool: priceLimitX64 == 0 permits sells (zeroForOne), prevents buys (!zeroForOne).
        if (!zeroForOne && priceLimitX64 == 0) revert PriceLimitBlocksBuy();

        lastZeroForOne = zeroForOne;
        lastAmountSpecified = amountSpecified;
        lastPriceLimitX64 = priceLimitX64;

        uint256 amtIn = uint256(uint128(amountSpecified));
        uint256 owed = amtIn - partialOwedReduction;
        uint256 out = (owed * rateBps) / 10_000;

        int256 d0;
        int256 d1;
        if (zeroForOne) {
            d0 = int256(owed);
            d1 = nonNegativeOutDelta ? int256(0) : -int256(out);
            if (d1 < 0) require(IERC20(token1).transfer(recipient, out), "out1 failed");
            uint256 balBefore = IERC20(token0).balanceOf(address(this));
            if (!skipCallback) {
                IMetricCallbackTarget(msg.sender).metricOmmSwapCallback(d0, d1, callbackData);
                if (replayCallback) {
                    IMetricCallbackTarget(msg.sender).metricOmmSwapCallback(d0, d1, callbackData);
                }
                if (IERC20(token0).balanceOf(address(this)) < balBefore + owed) revert IncorrectDelta();
            }
        } else {
            d1 = int256(owed);
            d0 = nonNegativeOutDelta ? int256(0) : -int256(out);
            if (d0 < 0) require(IERC20(token0).transfer(recipient, out), "out0 failed");
            uint256 balBefore = IERC20(token1).balanceOf(address(this));
            if (!skipCallback) {
                IMetricCallbackTarget(msg.sender).metricOmmSwapCallback(d0, d1, callbackData);
                if (replayCallback) {
                    IMetricCallbackTarget(msg.sender).metricOmmSwapCallback(d0, d1, callbackData);
                }
                if (IERC20(token1).balanceOf(address(this)) < balBefore + owed) revert IncorrectDelta();
            }
        }

        return (int128(d0), int128(d1));
    }
}

contract MockElfoMofi is IElfoMofi {
    address public immutable vault;
    uint256 public rateBps = 9920;
    bool public sendZeroOut;

    uint256 public lastFromAmount;
    uint256 public lastMinAmountOut;
    uint256 public lastPartnerId;

    constructor(address vault_) {
        vault = vault_;
    }

    function setSendZeroOut(bool v) external {
        sendZeroOut = v;
    }

    function swapWithContractBalance(
        address fromToken,
        address toToken,
        uint256 minAmountOut,
        address receiver,
        uint256 partnerId
    ) external override {
        uint256 fromAmount = IERC20(fromToken).balanceOf(address(this));
        require(fromAmount > 0, "zero bal");

        lastFromAmount = fromAmount;
        lastMinAmountOut = minAmountOut;
        lastPartnerId = partnerId;

        require(IERC20(fromToken).transfer(vault, fromAmount), "to vault failed");
        if (!sendZeroOut) {
            uint256 toAmount = (fromAmount * rateBps) / 10_000;
            require(toAmount >= minAmountOut, "minOut");
            require(IERC20(toToken).transferFrom(vault, receiver, toAmount), "out failed");
        }
    }
}

contract MockLiquidFiEntry is ILiquidFiEntry {
    address public immutable vault;
    uint256 public rateBps = 9930;
    bool public sendZeroOut;
    uint256 public underReportConsumedBy;

    constructor(address vault_) {
        vault = vault_;
    }

    function setFaults(bool sendZeroOut_, uint256 underReportConsumedBy_) external {
        sendZeroOut = sendZeroOut_;
        underReportConsumedBy = underReportConsumedBy_;
    }

    function swapWithContractBalance(
        address fromToken,
        address toToken,
        uint256 minAmountOut,
        address receiver
    ) external override returns (uint256 fromAmount, uint256 toAmount) {
        uint256 bal = IERC20(fromToken).balanceOf(address(this));
        require(bal > 0, "zero bal");
        require(IERC20(fromToken).transfer(vault, bal), "to vault failed");

        fromAmount = bal - underReportConsumedBy;
        if (sendZeroOut) {
            return (fromAmount, 0);
        }
        toAmount = (bal * rateBps) / 10_000;
        require(toAmount >= minAmountOut, "minOut");
        require(IERC20(toToken).transferFrom(vault, receiver, toAmount), "out failed");
    }
}

contract MockSpireVault is ISpireVault {
    address public immutable override QUOTE_TOKEN;
    uint256 public rateBps = 9940;
    bool public sendZeroOut;
    uint256 public pullLessBy;

    address public lastBase;
    address public lastTokenIn;
    uint256 public lastAllowanceSeen;

    constructor(address quoteToken_) {
        QUOTE_TOKEN = quoteToken_;
    }

    function setFaults(bool sendZeroOut_, uint256 pullLessBy_) external {
        sendZeroOut = sendZeroOut_;
        pullLessBy = pullLessBy_;
    }

    function swap(address base, address tokenIn, uint256 amountIn, uint256 minAmountOut, address to)
        external
        override
        returns (uint256 amountOut)
    {
        require(base != address(0) && base != QUOTE_TOKEN, "bad base");
        require(tokenIn == QUOTE_TOKEN || tokenIn == base, "bad tokenIn");

        lastBase = base;
        lastTokenIn = tokenIn;
        lastAllowanceSeen = IERC20(tokenIn).allowance(msg.sender, address(this));

        uint256 pullAmt = amountIn - pullLessBy;
        if (pullAmt > 0) {
            require(IERC20(tokenIn).transferFrom(msg.sender, address(this), pullAmt), "pull failed");
        }

        if (sendZeroOut) return 0;

        amountOut = (amountIn * rateBps) / 10_000;
        require(amountOut >= minAmountOut, "minOut");
        address tokenOut = tokenIn == QUOTE_TOKEN ? base : QUOTE_TOKEN;
        require(IERC20(tokenOut).transfer(to, amountOut), "out failed");
    }
}

// ── Test Suite ──────────────────────────────────────────────────────────────────────────────

contract AdaptersWave1VaultsAndPropTest is Test {
    address internal safe = address(0x5AFE);
    address internal op = address(0x0F01);
    address internal newOp = address(0x0F02);
    address internal user = address(0x1111);
    address internal stranger = address(0xBAD);
    address internal oracleVault = address(0x7001);

    MockWETH9 internal weth;
    MockPermit2Witness internal permit2;
    AchRouteExecutorBase internal executor;

    MockERC20 internal tokA;
    MockERC20 internal tokB;
    MockERC20 internal tokLow;
    MockERC20 internal tokHigh;
    MockERC20 internal usdc;

    // Adapter 17: Balancer V2
    MockBalancerV2Vault internal balV2Vault;
    AchBalancerV2AdapterBase internal balV2Adapter;

    // Adapter 18: Balancer V3 (BalV3 + Frontier)
    MockBalancerV3Vault internal balV3Vault;
    MockBalancerV3Vault internal frontierVault;
    AchBalancerV3AdapterBase internal balV3Adapter;

    // Adapter 20: ERC-4626
    MockERC4626Vault internal vault4626;
    MockERC4626Vault internal vault4626Second;
    AchERC4626AdapterBase internal erc4626Adapter;

    // Adapter 21: Metric
    MockMetricFactory internal metricFactory;
    MockMetricPool internal metricPool;
    AchMetricAdapterBase internal metricAdapter;

    // Adapter 22: Oracle AMMs
    MockElfoMofi internal elfoMofi;
    MockLiquidFiEntry internal liquidFi;
    MockSpireVault internal spire;
    AchOracleAmmAdapterBase internal oracleAdapter;

    bytes32 internal constant POOL_ID = keccak256("bal-v2-gyro-eclp-pool");
    address internal constant BAL_V3_POOL = address(0xBEEF01);
    address internal constant FRONTIER_POOL = address(0xBEEF02);

    function setUp() public {
        weth = new MockWETH9();
        permit2 = new MockPermit2Witness();
        executor = new AchRouteExecutorBase(safe, op, safe, 0, address(weth), address(permit2));

        tokA = new MockERC20("Token A", "TOKA", 18);
        tokB = new MockERC20("Token B", "TOKB", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);

        if (address(tokA) < address(tokB)) {
            tokLow = tokA;
            tokHigh = tokB;
        } else {
            tokLow = tokB;
            tokHigh = tokA;
        }

        // ── Adapter 17: Balancer V2 ──
        balV2Vault = new MockBalancerV2Vault();
        balV2Adapter = new AchBalancerV2AdapterBase(address(executor), address(balV2Vault));
        tokLow.mint(address(balV2Vault), 100_000e18);
        tokHigh.mint(address(balV2Vault), 100_000e18);

        // ── Adapter 18: Balancer V3 (BalV3 + Frontier) ──
        balV3Vault = new MockBalancerV3Vault();
        frontierVault = new MockBalancerV3Vault();
        vm.etch(BAL_V3_POOL, hex"00");
        vm.etch(FRONTIER_POOL, hex"00");
        balV3Vault.registerPool(BAL_V3_POOL);
        frontierVault.registerPool(FRONTIER_POOL);
        tokLow.mint(address(balV3Vault), 100_000e18);
        tokHigh.mint(address(balV3Vault), 100_000e18);
        balV3Vault.syncToken(address(tokLow));
        balV3Vault.syncToken(address(tokHigh));
        tokLow.mint(address(frontierVault), 100_000e18);
        tokHigh.mint(address(frontierVault), 100_000e18);
        frontierVault.syncToken(address(tokLow));
        frontierVault.syncToken(address(tokHigh));

        address[] memory v3Vaults = new address[](2);
        v3Vaults[0] = address(balV3Vault);
        v3Vaults[1] = address(frontierVault);
        balV3Adapter = new AchBalancerV3AdapterBase(address(executor), v3Vaults);

        // ── Adapter 20: ERC-4626 ──
        vault4626 = new MockERC4626Vault(address(tokLow), "Yield Low", "yLOW");
        vault4626Second = new MockERC4626Vault(address(tokHigh), "Yield High", "yHIGH");
        AchERC4626AdapterBase.VaultSpec[] memory initVaults = new AchERC4626AdapterBase.VaultSpec[](1);
        initVaults[0] = AchERC4626AdapterBase.VaultSpec({
            vault: address(vault4626),
            allowDeposit: true,
            allowRedeem: true
        });
        erc4626Adapter = new AchERC4626AdapterBase(address(executor), safe, op, initVaults);

        // ── Adapter 21: Metric (deliberately unsorted token0 > token1 like live cbBTC/USDC!) ──
        metricFactory = new MockMetricFactory();
        metricPool = new MockMetricPool(address(metricFactory), address(tokHigh), address(tokLow));
        metricFactory.setPool(1, address(metricPool));
        tokLow.mint(address(metricPool), 100_000e18);
        tokHigh.mint(address(metricPool), 100_000e18);
        metricAdapter = new AchMetricAdapterBase(address(executor), address(metricFactory));

        // ── Adapter 22: Oracle AMMs (ElfoMofi, LiquidFi, Spire) ──
        elfoMofi = new MockElfoMofi(oracleVault);
        liquidFi = new MockLiquidFiEntry(oracleVault);
        spire = new MockSpireVault(address(usdc));

        tokLow.mint(oracleVault, 100_000e18);
        tokHigh.mint(oracleVault, 100_000e18);
        usdc.mint(oracleVault, 100_000e18);
        vm.startPrank(oracleVault);
        tokLow.approve(address(elfoMofi), type(uint256).max);
        tokHigh.approve(address(elfoMofi), type(uint256).max);
        usdc.approve(address(elfoMofi), type(uint256).max);
        tokLow.approve(address(liquidFi), type(uint256).max);
        tokHigh.approve(address(liquidFi), type(uint256).max);
        usdc.approve(address(liquidFi), type(uint256).max);
        vm.stopPrank();

        tokLow.mint(address(spire), 100_000e18);
        usdc.mint(address(spire), 100_000e18);

        oracleAdapter = new AchOracleAmmAdapterBase(
            address(executor), address(elfoMofi), address(liquidFi), address(spire)
        );

        // Register all 5 adapters on AchRouteExecutorBase and activate
        vm.startPrank(safe);
        executor.addInitialAdapter(17, address(balV2Adapter));
        executor.addInitialAdapter(18, address(balV3Adapter));
        executor.addInitialAdapter(20, address(erc4626Adapter));
        executor.addInitialAdapter(21, address(metricAdapter));
        executor.addInitialAdapter(22, address(oracleAdapter));
        executor.activate();
        vm.stopPrank();

        // Fund user and approve executor
        tokLow.mint(user, 1_000_000e18);
        tokHigh.mint(user, 1_000_000e18);
        usdc.mint(user, 1_000_000e18);
        vm.startPrank(user);
        tokLow.approve(address(executor), type(uint256).max);
        tokHigh.approve(address(executor), type(uint256).max);
        usdc.approve(address(executor), type(uint256).max);
        vault4626.approve(address(executor), type(uint256).max);
        vault4626Second.approve(address(executor), type(uint256).max);
        vm.stopPrank();
    }

    function _route1(uint16 adapterId, uint128 amt, address tokenOut, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            uint8(3), uint8(0), uint8(1), amt, uint8(1), adapterId, tokenOut, uint16(data.length), data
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

    // ── Adapter 17: Balancer V2 Tests ───────────────────────────────────────────────────────

    function test_adapter17_balancerV2_happyPathAndApprovalReset() public {
        uint256 amtIn = 100e18;
        uint256 userOutBefore = tokHigh.balanceOf(user);

        vm.prank(user);
        uint256 out = executor.execute(
            _req(address(tokLow), address(tokHigh), amtIn),
            _noPartner(),
            _route1(17, uint128(amtIn), address(tokHigh), abi.encodePacked(POOL_ID))
        );

        assertEq(out, 99e18);
        assertEq(tokHigh.balanceOf(user), userOutBefore + 99e18);
        assertEq(balV2Vault.lastPoolId(), POOL_ID);
        assertEq(balV2Vault.lastRecipient(), address(executor));
        assertEq(balV2Vault.lastAllowanceSeen(), amtIn);
        // Critical: vault allowance reset to zero and no leftover input on adapter
        assertEq(tokLow.allowance(address(balV2Adapter), address(balV2Vault)), 0);
        assertEq(tokLow.balanceOf(address(balV2Adapter)), 0);
    }

    function test_adapter17_balancerV2_constructorAndErrorPaths() public {
        // Constructor validations
        vm.expectRevert(RouteAdapterBase.ZeroExecutor.selector);
        new AchBalancerV2AdapterBase(address(0), address(balV2Vault));

        vm.expectRevert(AchBalancerV2AdapterBase.InvalidDependency.selector);
        new AchBalancerV2AdapterBase(address(executor), address(0));

        vm.expectRevert(AchBalancerV2AdapterBase.InvalidDependency.selector);
        new AchBalancerV2AdapterBase(address(executor), stranger); // EOA

        vm.expectRevert(AchBalancerV2AdapterBase.InvalidDependency.selector);
        new AchBalancerV2AdapterBase(address(executor), address(executor));

        // Non-executor caller
        vm.prank(stranger);
        vm.expectRevert(RouteAdapterBase.NotExecutor.selector);
        balV2Adapter.swap(address(tokLow), address(tokHigh), 10e18, abi.encodePacked(POOL_ID));

        // Bad payload length / zero poolId
        vm.prank(user);
        vm.expectRevert(AchBalancerV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(17, 10e18, address(tokHigh), hex"1234")
        );

        vm.prank(user);
        vm.expectRevert(AchBalancerV2AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(17, 10e18, address(tokHigh), abi.encodePacked(bytes32(0)))
        );

        // Zero output
        balV2Vault.setConfig(9900, true, 0);
        vm.prank(user);
        vm.expectRevert(AchBalancerV2AdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(17, 10e18, address(tokHigh), abi.encodePacked(POOL_ID))
        );

        // Leftover input on adapter
        balV2Vault.setConfig(9900, false, 1);
        vm.prank(user);
        vm.expectRevert(AchBalancerV2AdapterBase.LeftoverInput.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(17, 10e18, address(tokHigh), abi.encodePacked(POOL_ID))
        );

        // Reentrancy guard (CTX_SWAP) via standalone MockReentrantExecutor
        balV2Vault.setConfig(9900, false, 0);
        MockReentrantExecutor reExec = new MockReentrantExecutor();
        AchBalancerV2AdapterBase standalone = new AchBalancerV2AdapterBase(address(reExec), address(balV2Vault));
        tokLow.mint(address(reExec), 100e18);
        balV2Vault.armReenter(address(reExec), address(standalone), abi.encodePacked(POOL_ID));
        vm.expectRevert(AchBalancerV2AdapterBase.ActiveSwap.selector);
        reExec.callSwap(address(standalone), address(tokLow), address(tokHigh), 10e18, abi.encodePacked(POOL_ID));
    }

    // ── Adapter 18: Balancer V3 & Frontier Tests ────────────────────────────────────────────

    function test_adapter18_balancerV3_multiVaultBalV3AndFrontier() public {
        assertEq(balV3Adapter.vaultCount(), 2);
        assertEq(balV3Adapter.vaultAt(0), address(balV3Vault));
        assertEq(balV3Adapter.vaultAt(1), address(frontierVault));
        assertTrue(balV3Adapter.isVault(address(balV3Vault)));
        assertTrue(balV3Adapter.isVault(address(frontierVault)));

        // Swap on Balancer V3 Vault
        uint256 amtIn = 50e18;
        vm.prank(user);
        uint256 outBal = executor.execute(
            _req(address(tokLow), address(tokHigh), amtIn),
            _noPartner(),
            _route1(18, uint128(amtIn), address(tokHigh), abi.encodePacked(address(balV3Vault), BAL_V3_POOL))
        );
        assertEq(outBal, (amtIn * 9950) / 10_000);
        assertEq(balV3Vault.lastPool(), BAL_V3_POOL);
        // Zero approvals ever granted
        assertEq(tokLow.allowance(address(balV3Adapter), address(balV3Vault)), 0);

        // Swap on Frontier Vault (reverse direction)
        vm.prank(user);
        uint256 outFrontier = executor.execute(
            _req(address(tokHigh), address(tokLow), amtIn),
            _noPartner(),
            _route1(18, uint128(amtIn), address(tokLow), abi.encodePacked(address(frontierVault), FRONTIER_POOL))
        );
        assertEq(outFrontier, (amtIn * 9950) / 10_000);
        assertEq(frontierVault.lastPool(), FRONTIER_POOL);
        assertEq(tokHigh.allowance(address(balV3Adapter), address(frontierVault)), 0);
    }

    function test_adapter18_balancerV3_unknownVaultAndConstructorChecks() public {
        // Empty vault array
        address[] memory empty = new address[](0);
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidConfigLength.selector);
        new AchBalancerV3AdapterBase(address(executor), empty);

        // Duplicate vault
        address[] memory dup = new address[](2);
        dup[0] = address(balV3Vault);
        dup[1] = address(balV3Vault);
        vm.expectRevert(AchBalancerV3AdapterBase.DuplicateVault.selector);
        new AchBalancerV3AdapterBase(address(executor), dup);

        // EOA / executor vault
        address[] memory bad = new address[](1);
        bad[0] = stranger;
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidVault.selector);
        new AchBalancerV3AdapterBase(address(executor), bad);

        // Unknown vault at runtime
        MockBalancerV3Vault unlisted = new MockBalancerV3Vault();
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.UnknownVault.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), abi.encodePacked(address(unlisted), BAL_V3_POOL))
        );

        // Zero pool
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidPool.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), abi.encodePacked(address(balV3Vault), address(0)))
        );

        // EOA pool (code.length == 0, [L-02])
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidPool.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), abi.encodePacked(address(balV3Vault), stranger))
        );

        // Bad payload length
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), abi.encodePacked(address(balV3Vault)))
        );
    }

    function test_adapter18_balancerV3_spoofedCallbackTamperedHashAndBadSettle() public {
        // Direct spoofed callback from stranger
        vm.prank(stranger);
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidCallbackSender.selector);
        balV3Adapter.balancerV3Callback(hex"1234");

        // Direct spoofed callback even from a registered vault outside unlock()
        vm.prank(address(balV3Vault));
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidCallbackSender.selector);
        balV3Adapter.balancerV3Callback(hex"1234");

        bytes memory payload = abi.encodePacked(address(balV3Vault), BAL_V3_POOL);

        // Missing callback (vault unlock didn't invoke callback)
        balV3Vault.setFaults(true, false, false, false, 0, 0);
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.MissingCallback.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), payload)
        );

        // Tampered callback payload hash
        balV3Vault.setFaults(false, true, false, false, 0, 0);
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidCallbackContext.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), payload)
        );

        // Callback replay inside same unlock()
        balV3Vault.setFaults(false, false, true, false, 0, 0);
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.InvalidCallbackSender.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), payload)
        );

        // Partial fill (amtIn != d.amountIn)
        balV3Vault.setFaults(false, false, false, false, 1, 0);
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.PartialFill.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), payload)
        );

        // Zero output (amtOut == 0)
        balV3Vault.setFaults(false, false, false, true, 0, 0);
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.PartialFill.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), payload)
        );

        // Bad settle credit (credit != d.amountIn)
        balV3Vault.setFaults(false, false, false, false, 0, 1);
        vm.prank(user);
        vm.expectRevert(AchBalancerV3AdapterBase.SettlementFailed.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(18, 10e18, address(tokHigh), payload)
        );
    }

    // ── Adapter 20: ERC-4626 Vault Tests ────────────────────────────────────────────────────

    function test_adapter20_erc4626_depositAndRedeemHappyPaths() public {
        uint256 depositAssets = 100e18;

        // 1. Deposit: tokLow -> vault4626 shares (1:2 ratio -> 200e18 shares)
        vm.prank(user);
        uint256 sharesOut = executor.execute(
            _req(address(tokLow), address(vault4626), depositAssets),
            _noPartner(),
            _route1(20, uint128(depositAssets), address(vault4626), abi.encodePacked(address(vault4626)))
        );
        assertEq(sharesOut, 200e18);
        assertEq(vault4626.balanceOf(user), 200e18);
        assertEq(tokLow.allowance(address(erc4626Adapter), address(vault4626)), 0);
        assertEq(tokLow.balanceOf(address(erc4626Adapter)), 0);

        // 2. Redeem: vault4626 shares -> tokLow assets (200e18 shares -> 100e18 assets)
        uint256 userLowBefore = tokLow.balanceOf(user);
        vm.prank(user);
        uint256 assetsOut = executor.execute(
            _req(address(vault4626), address(tokLow), sharesOut),
            _noPartner(),
            _route1(20, uint128(sharesOut), address(tokLow), abi.encodePacked(address(vault4626)))
        );
        assertEq(assetsOut, 100e18);
        assertEq(tokLow.balanceOf(user), userLowBefore + 100e18);
        assertEq(vault4626.balanceOf(address(erc4626Adapter)), 0);
    }

    function test_adapter20_erc4626_safeAndOperatorGovernance() public {
        // Operator CANNOT call setVault (Safe-only)
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        erc4626Adapter.setVault(address(vault4626Second), true, true);

        // Stranger CANNOT call disableVault
        vm.prank(stranger);
        vm.expectRevert(AchERC4626AdapterBase.Unauthorized.selector);
        erc4626Adapter.disableVault(address(vault4626));

        // Safe CAN add second vault (deposit-only initially)
        vm.prank(safe);
        erc4626Adapter.setVault(address(vault4626Second), true, false);
        (address asset2, bool dep2, bool red2) = erc4626Adapter.vaultConfigs(address(vault4626Second));
        assertEq(asset2, address(tokHigh));
        assertTrue(dep2);
        assertFalse(red2);

        // Deposit works, redeem reverts RedeemDisabled
        vm.prank(user);
        uint256 shares = executor.execute(
            _req(address(tokHigh), address(vault4626Second), 10e18),
            _noPartner(),
            _route1(20, 10e18, address(vault4626Second), abi.encodePacked(address(vault4626Second)))
        );
        assertEq(shares, 20e18);

        vm.prank(user);
        vm.expectRevert(AchERC4626AdapterBase.RedeemDisabled.selector);
        executor.execute(
            _req(address(vault4626Second), address(tokHigh), shares),
            _noPartner(),
            _route1(20, uint128(shares), address(tokHigh), abi.encodePacked(address(vault4626Second)))
        );

        // Operator CAN emergency-disable vault (deny-only!)
        vm.prank(op);
        erc4626Adapter.disableVault(address(vault4626Second));
        (, bool depAfter, bool redAfter) = erc4626Adapter.vaultConfigs(address(vault4626Second));
        assertFalse(depAfter);
        assertFalse(redAfter);

        // Deposit now reverts DepositDisabled
        vm.prank(user);
        vm.expectRevert(AchERC4626AdapterBase.DepositDisabled.selector);
        executor.execute(
            _req(address(tokHigh), address(vault4626Second), 10e18),
            _noPartner(),
            _route1(20, 10e18, address(vault4626Second), abi.encodePacked(address(vault4626Second)))
        );

        // Safe can rotate operator and re-enable vault
        vm.prank(safe);
        erc4626Adapter.setOperator(newOp);
        assertEq(erc4626Adapter.operator(), newOp);

        // Old operator rejected
        vm.prank(op);
        vm.expectRevert(AchERC4626AdapterBase.Unauthorized.selector);
        erc4626Adapter.disableVault(address(vault4626));

        // Safe re-enables vault4626Second
        vm.prank(safe);
        erc4626Adapter.setVault(address(vault4626Second), true, true);
        vm.prank(user);
        uint256 redeemed = executor.execute(
            _req(address(vault4626Second), address(tokHigh), shares),
            _noPartner(),
            _route1(20, uint128(shares), address(tokHigh), abi.encodePacked(address(vault4626Second)))
        );
        assertEq(redeemed, 10e18);

        // renounceOwnership always reverts OwnershipRequired
        vm.prank(safe);
        vm.expectRevert(AchERC4626AdapterBase.OwnershipRequired.selector);
        erc4626Adapter.renounceOwnership();
    }

    function test_adapter20_erc4626_unknownVaultLeftoverAndConstructorErrors() public {
        // Unknown vault reverts UnknownVault
        vm.prank(user);
        vm.expectRevert(AchERC4626AdapterBase.UnknownVault.selector);
        executor.execute(
            _req(address(tokHigh), address(vault4626Second), 10e18),
            _noPartner(),
            _route1(20, 10e18, address(vault4626Second), abi.encodePacked(address(vault4626Second)))
        );

        // Wrong token pair for registered vault
        vm.prank(user);
        vm.expectRevert(AchERC4626AdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(tokHigh), address(vault4626), 10e18),
            _noPartner(),
            _route1(20, 10e18, address(vault4626), abi.encodePacked(address(vault4626)))
        );

        // Zero shares & Leftover input on deposit
        vault4626.setFaults(true, false, 0, 0);
        vm.prank(user);
        vm.expectRevert(AchERC4626AdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(tokLow), address(vault4626), 10e18),
            _noPartner(),
            _route1(20, 10e18, address(vault4626), abi.encodePacked(address(vault4626)))
        );

        vault4626.setFaults(false, false, 1, 0);
        vm.prank(user);
        vm.expectRevert(AchERC4626AdapterBase.LeftoverInput.selector);
        executor.execute(
            _req(address(tokLow), address(vault4626), 10e18),
            _noPartner(),
            _route1(20, 10e18, address(vault4626), abi.encodePacked(address(vault4626)))
        );

        // Mint shares cleanly then test LeftoverInput on redeem
        vault4626.setFaults(false, false, 0, 0);
        vm.prank(user);
        uint256 shares = executor.execute(
            _req(address(tokLow), address(vault4626), 10e18),
            _noPartner(),
            _route1(20, 10e18, address(vault4626), abi.encodePacked(address(vault4626)))
        );
        vault4626.setFaults(false, false, 0, 1);
        vm.prank(user);
        vm.expectRevert(AchERC4626AdapterBase.LeftoverInput.selector);
        executor.execute(
            _req(address(vault4626), address(tokLow), shares),
            _noPartner(),
            _route1(20, uint128(shares), address(tokLow), abi.encodePacked(address(vault4626)))
        );

        // Constructor rejects invalid owner & bad asset vault
        AchERC4626AdapterBase.VaultSpec[] memory empty = new AchERC4626AdapterBase.VaultSpec[](0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new AchERC4626AdapterBase(address(executor), address(0), op, empty);

        vm.expectRevert(AchERC4626AdapterBase.InvalidDependency.selector);
        new AchERC4626AdapterBase(address(executor), address(executor), op, empty);

        MockBadAssetVault badAssetV = new MockBadAssetVault(address(0));
        AchERC4626AdapterBase.VaultSpec[] memory badSpecs = new AchERC4626AdapterBase.VaultSpec[](1);
        badSpecs[0] = AchERC4626AdapterBase.VaultSpec(address(badAssetV), true, true);
        vm.expectRevert(AchERC4626AdapterBase.InvalidAsset.selector);
        new AchERC4626AdapterBase(address(executor), safe, op, badSpecs);
    }

    // ── Adapter 21: Metric OMM Tests ────────────────────────────────────────────────────────

    function test_adapter21_metric_idxToPoolBothDirectionsAndLimits() public {
        uint256 amtIn = 40e18;

        // 1. 4-byte payload, token0 (tokHigh) -> token1 (tokLow): zeroForOne == true, default limit == 0
        vm.prank(user);
        uint256 out01 = executor.execute(
            _req(address(tokHigh), address(tokLow), amtIn),
            _noPartner(),
            _route1(21, uint128(amtIn), address(tokLow), abi.encodePacked(uint32(1)))
        );
        assertEq(out01, (amtIn * 9800) / 10_000);
        assertTrue(metricPool.lastZeroForOne());
        assertEq(metricPool.lastAmountSpecified(), int128(int256(amtIn)));
        assertEq(metricPool.lastPriceLimitX64(), 0);

        // 2. 4-byte payload, token1 (tokLow) -> token0 (tokHigh): zeroForOne == false, default limit == type(uint128).max
        vm.prank(user);
        uint256 out10 = executor.execute(
            _req(address(tokLow), address(tokHigh), amtIn),
            _noPartner(),
            _route1(21, uint128(amtIn), address(tokHigh), abi.encodePacked(uint32(1)))
        );
        assertEq(out10, (amtIn * 9800) / 10_000);
        assertFalse(metricPool.lastZeroForOne());
        assertEq(metricPool.lastPriceLimitX64(), type(uint128).max);

        // 3. 20-byte payload with explicit uint128 priceLimitX64
        uint128 customLimit = uint128(1) << 64;
        vm.prank(user);
        uint256 outCustom = executor.execute(
            _req(address(tokHigh), address(tokLow), amtIn),
            _noPartner(),
            _route1(21, uint128(amtIn), address(tokLow), abi.encodePacked(uint32(1), customLimit))
        );
        assertEq(outCustom, (amtIn * 9800) / 10_000);
        assertEq(metricPool.lastPriceLimitX64(), customLimit);
    }

    function test_adapter21_metric_callbackSecurityPartialFillAndErrors() public {
        // Spoofed callback from stranger
        vm.prank(stranger);
        vm.expectRevert(AchMetricAdapterBase.InvalidCallbackSender.selector);
        metricAdapter.metricOmmSwapCallback(10e18, -9e18, "");

        // Spoofed callback from real pool outside active swap
        vm.prank(address(metricPool));
        vm.expectRevert(AchMetricAdapterBase.InvalidCallbackSender.selector);
        metricAdapter.metricOmmSwapCallback(10e18, -9e18, "");

        // poolIdx == 0 reverts InvalidPayload
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tokHigh), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(0)))
        );

        // Non-existent poolIdx reverts PoolNotFound
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.PoolNotFound.selector);
        executor.execute(
            _req(address(tokHigh), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(99)))
        );

        // Wrong token pair reverts InvalidTokens
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(usdc), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(1)))
        );

        // Partial fill (owed < amountIn) reverts PartialFill
        metricPool.setFaults(false, false, 1, false);
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.PartialFill.selector);
        executor.execute(
            _req(address(tokHigh), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(1)))
        );

        // Non-negative output delta reverts PartialFill
        metricPool.setFaults(false, false, 0, true);
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.PartialFill.selector);
        executor.execute(
            _req(address(tokHigh), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(1)))
        );

        // Missing callback reverts MissingCallback
        metricPool.setFaults(true, false, 0, false);
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.MissingCallback.selector);
        executor.execute(
            _req(address(tokHigh), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(1)))
        );

        // Callback replay inside swap reverts InvalidCallbackSender
        metricPool.setFaults(false, true, 0, false);
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.InvalidCallbackSender.selector);
        executor.execute(
            _req(address(tokHigh), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(1)))
        );

        // Pool whose getImmutables().factory != adapter.factory reverts InvalidPool
        metricPool.setFaults(false, false, 0, false);
        metricPool.setImmFactory(stranger);
        vm.prank(user);
        vm.expectRevert(AchMetricAdapterBase.InvalidPool.selector);
        executor.execute(
            _req(address(tokHigh), address(tokLow), 10e18),
            _noPartner(),
            _route1(21, 10e18, address(tokLow), abi.encodePacked(uint32(1)))
        );
    }

    // ── Adapter 22: Oracle AMMs (ElfoMofi, LiquidFi, Spire) Tests ───────────────────────────

    function test_adapter22_oracleAmm_allThreeVenuesHappyPaths() public {
        uint256 amtIn = 50e18;

        // 1. ElfoMofi (venue 0) — zero-approval PUSH
        vm.prank(user);
        uint256 outElfo = executor.execute(
            _req(address(tokLow), address(tokHigh), amtIn),
            _noPartner(),
            _route1(22, uint128(amtIn), address(tokHigh), abi.encodePacked(uint8(0)))
        );
        assertEq(outElfo, (amtIn * 9920) / 10_000);
        assertEq(elfoMofi.lastFromAmount(), amtIn);
        assertEq(elfoMofi.lastMinAmountOut(), 1);
        assertEq(elfoMofi.lastPartnerId(), 0);
        assertEq(tokLow.allowance(address(oracleAdapter), address(elfoMofi)), 0);

        // 2. LiquidFi (venue 1) — zero-approval PUSH
        vm.prank(user);
        uint256 outLiquid = executor.execute(
            _req(address(tokLow), address(tokHigh), amtIn),
            _noPartner(),
            _route1(22, uint128(amtIn), address(tokHigh), abi.encodePacked(uint8(1)))
        );
        assertEq(outLiquid, (amtIn * 9930) / 10_000);
        assertEq(tokLow.allowance(address(oracleAdapter), address(liquidFi)), 0);

        // 3a. Spire (venue 2) — QUOTE (usdc) -> BASE (tokLow), PULL + approval reset
        vm.prank(user);
        uint256 outSpireBuy = executor.execute(
            _req(address(usdc), address(tokLow), amtIn),
            _noPartner(),
            _route1(22, uint128(amtIn), address(tokLow), abi.encodePacked(uint8(2)))
        );
        assertEq(outSpireBuy, (amtIn * 9940) / 10_000);
        assertEq(spire.lastBase(), address(tokLow));
        assertEq(spire.lastTokenIn(), address(usdc));
        assertEq(spire.lastAllowanceSeen(), amtIn);
        assertEq(usdc.allowance(address(oracleAdapter), address(spire)), 0);
        assertEq(usdc.balanceOf(address(oracleAdapter)), 0);

        // 3b. Spire (venue 2) — BASE (tokLow) -> QUOTE (usdc), PULL + approval reset
        vm.prank(user);
        uint256 outSpireSell = executor.execute(
            _req(address(tokLow), address(usdc), amtIn),
            _noPartner(),
            _route1(22, uint128(amtIn), address(usdc), abi.encodePacked(uint8(2)))
        );
        assertEq(outSpireSell, (amtIn * 9940) / 10_000);
        assertEq(spire.lastBase(), address(tokLow));
        assertEq(spire.lastTokenIn(), address(tokLow));
        assertEq(tokLow.allowance(address(oracleAdapter), address(spire)), 0);
        assertEq(tokLow.balanceOf(address(oracleAdapter)), 0);
    }

    function test_adapter22_oracleAmm_invalidSubtypeLeftoverAndErrors() public {
        // Invalid subtype (3)
        vm.prank(user);
        vm.expectRevert(AchOracleAmmAdapterBase.InvalidVenue.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(22, 10e18, address(tokHigh), abi.encodePacked(uint8(3)))
        );

        // Bad payload length (2 bytes)
        vm.prank(user);
        vm.expectRevert(AchOracleAmmAdapterBase.InvalidPayload.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(22, 10e18, address(tokHigh), hex"0001")
        );

        // Spire with neither token == QUOTE_TOKEN reverts InvalidTokens
        vm.prank(user);
        vm.expectRevert(AchOracleAmmAdapterBase.InvalidTokens.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(22, 10e18, address(tokHigh), abi.encodePacked(uint8(2)))
        );

        // Spire leftover input on adapter reverts LeftoverInput
        spire.setFaults(false, 1);
        vm.prank(user);
        vm.expectRevert(AchOracleAmmAdapterBase.LeftoverInput.selector);
        executor.execute(
            _req(address(usdc), address(tokLow), 10e18),
            _noPartner(),
            _route1(22, 10e18, address(tokLow), abi.encodePacked(uint8(2)))
        );

        // Spire zero output reverts ZeroOutput
        spire.setFaults(true, 0);
        vm.prank(user);
        vm.expectRevert(AchOracleAmmAdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(usdc), address(tokLow), 10e18),
            _noPartner(),
            _route1(22, 10e18, address(tokLow), abi.encodePacked(uint8(2)))
        );

        // LiquidFi under-consumed reverts LeftoverInput
        liquidFi.setFaults(false, 1);
        vm.prank(user);
        vm.expectRevert(AchOracleAmmAdapterBase.LeftoverInput.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(22, 10e18, address(tokHigh), abi.encodePacked(uint8(1)))
        );

        // ElfoMofi zero output reverts ZeroOutput
        elfoMofi.setSendZeroOut(true);
        vm.prank(user);
        vm.expectRevert(AchOracleAmmAdapterBase.ZeroOutput.selector);
        executor.execute(
            _req(address(tokLow), address(tokHigh), 10e18),
            _noPartner(),
            _route1(22, 10e18, address(tokHigh), abi.encodePacked(uint8(0)))
        );

        // Constructor checks: all zero, EOA, duplicate, and intentionally disabled venue
        vm.expectRevert(AchOracleAmmAdapterBase.InvalidDependency.selector);
        new AchOracleAmmAdapterBase(address(executor), address(0), address(0), address(0));

        vm.expectRevert(AchOracleAmmAdapterBase.InvalidDependency.selector);
        new AchOracleAmmAdapterBase(address(executor), stranger, address(0), address(0));

        vm.expectRevert(AchOracleAmmAdapterBase.InvalidDependency.selector);
        new AchOracleAmmAdapterBase(address(executor), address(elfoMofi), address(elfoMofi), address(0));

        // Partial deployment (only ElfoMofi enabled, LiquidFi & Spire intentionally address(0))
        MockReentrantExecutor simpleExec = new MockReentrantExecutor();
        AchOracleAmmAdapterBase partialAdapter =
            new AchOracleAmmAdapterBase(address(simpleExec), address(elfoMofi), address(0), address(0));
        vm.expectRevert(AchOracleAmmAdapterBase.VenueDisabled.selector);
        simpleExec.callSwap(address(partialAdapter), address(tokLow), address(tokHigh), 10e18, abi.encodePacked(uint8(1)));

        vm.expectRevert(AchOracleAmmAdapterBase.VenueDisabled.selector);
        simpleExec.callSwap(address(partialAdapter), address(usdc), address(tokLow), 10e18, abi.encodePacked(uint8(2)));
    }
}
