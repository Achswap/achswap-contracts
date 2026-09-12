// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

interface IPermit2 {
    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    function permitTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes calldata signature
    ) external;

    function transferFrom(address from, address to, uint160 amount, address token) external;
}

interface IWrappedNative {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface IUniswapV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);

    function swapExactTokensForETH(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);

    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

interface IUniswapV3Router {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

interface IUniswapV3Router02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

interface IAchFeeControllerGasless {
    function feeBps() external view returns (uint16);
    function feeRecipient() external view returns (address);
}

interface IAchVaultGasless {
    function credit(address token, address account, uint256 amount) external payable;
}

interface IAchExecutionRouter {
    function feeController() external view returns (address);
    function vault() external view returns (address);

    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 deadline
    ) external payable returns (uint256 netOut);

    function swapWithSourceMask(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address recipient,
        address referrer,
        bytes calldata routeData,
        uint256 sourceMask,
        uint256 deadline
    ) external payable returns (uint256 netOut);
}

interface IAchV4Router {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct ExactInputSingleParams {
        PoolKey key;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
        address recipient;
        uint256 deadline;
        bytes hookData;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

contract AchSwapGasless is Ownable, ReentrancyGuard, Pausable, EIP712 {
    using SafeERC20 for IERC20;

    enum ExecutionKind { Aggregator, V2, V3Single, V3Multi, V4 }
    enum V2RouterModel { FeeOnTransfer, Standard }
    enum V3RouterModel { Legacy, Router02 }

    struct PermitData {
        uint256 nonce;
        uint256 deadline;
        bytes signature;
    }

    struct AggregatorRequest {
        address user;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOutMin;
        uint16 maxFeeBps;
        address recipient;
        address referrer;
        uint256 deadline;
        uint256 nonce;
        bytes routeData;
    }

    struct V4Request {
        address user;
        uint256 nonce;
        uint16 maxFeeBps;
        IAchV4Router.ExactInputSingleParams params;
    }

    struct SignedExecution {
        ExecutionKind kind;
        address user;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOutMin;
        uint16 maxFeeBps;
        address recipient;
        address referrer;
        uint256 deadline;
        uint256 nonce;
        uint256 sourceMask;
        bytes data;
    }

    IPermit2 public immutable PERMIT2;
    IUniswapV2Router public immutable V2_ROUTER;
    IUniswapV3Router public immutable V3_ROUTER;
    IAchExecutionRouter public immutable AGGREGATOR;
    IAchV4Router public immutable V4_ROUTER;
    IAchFeeControllerGasless public immutable FEE_CONTROLLER;
    IAchVaultGasless public immutable VAULT;
    address public immutable WUSDC;
    V2RouterModel public immutable V2_ROUTER_MODEL;
    V3RouterModel public immutable V3_ROUTER_MODEL;

    // ARC native USDC ERC20 marker retained for ABI compatibility with older clients.
    address public constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    uint256 public constant USDC_SCALE = 1e12;
    /// @notice Mirrors AchFeeController.MAX_FEE_BPS (1%). The constructor rejects a
    ///         controller already charging more than this, so it must track the
    ///         controller's ceiling or a valid deployment fails to construct.
    uint16 public constant MAX_PROTOCOL_FEE_BPS = 100;

    mapping(address => mapping(uint256 => bool)) public usedNonces;

    bytes32 private constant AGGREGATOR_REQUEST_TYPEHASH = keccak256(
        "AggregatorRequest(address user,address tokenIn,address tokenOut,uint256 amountIn,uint256 amountOutMin,uint16 maxFeeBps,address recipient,address referrer,uint256 deadline,uint256 nonce,bytes32 routeHash,uint256 permitNonce,uint256 permitDeadline)"
    );
    bytes32 private constant V4_POOL_KEY_TYPEHASH = keccak256(
        "V4PoolKey(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)"
    );
    bytes32 private constant V4_REQUEST_TYPEHASH = keccak256(
        "V4Request(address user,uint256 nonce,uint16 maxFeeBps,bytes32 poolKeyHash,bool zeroForOne,uint128 amountIn,uint128 amountOutMinimum,uint160 sqrtPriceLimitX96,address recipient,uint256 deadline,bytes32 hookDataHash,uint256 permitNonce,uint256 permitDeadline)"
    );
    bytes32 private constant SIGNED_EXECUTION_TYPEHASH = keccak256(
        "SignedExecution(uint8 kind,address user,address tokenIn,address tokenOut,uint256 amountIn,uint256 amountOutMin,uint16 maxFeeBps,address recipient,address referrer,uint256 deadline,uint256 nonce,uint256 sourceMask,bytes32 dataHash,uint256 permitNonce,uint256 permitDeadline)"
    );

    event AggregatorSwapExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 netOut,
        address recipient
    );
    event V4SwapExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        address recipient
    );
    event SignedExecutionExecuted(ExecutionKind indexed kind, address indexed user, address indexed tokenOut, uint256 amountIn, uint256 amountOut, address recipient);
    event DirectOutputSettled(
        address indexed tokenOut,
        address indexed recipient,
        uint256 grossOut,
        uint256 nominalFee,
        uint256 actualFeeCredited,
        uint256 netOut
    );

    error ZeroAmount();
    error InvalidPath();
    error DeadlineExpired();
    error InvalidFeeTier();
    error NativeTransferFailed();
    error InvalidRouteKind();
    error DepositFailed();
    error TokenInMismatch();
    error OutputTokenMismatch();
    error BadSignature();
    error NonceUsed();
    error BadValue();
    error TaxedInputUnsupported();
    error FeeAboveSignedMaximum();
    error InvalidDependency();
    error SignedDataMismatch();
    error MinimumOutputNotMet();

    constructor(
        address _v2Router,
        address _v3Router,
        address _wusdc,
        address _permit2,
        address _aggregator,
        address _v4Router,
        V2RouterModel _v2RouterModel,
        V3RouterModel _v3RouterModel
    ) Ownable(msg.sender) EIP712("AchSwapGasless", "2") {
        if (
            _v2Router == address(0) ||
            _v3Router == address(0) ||
            _wusdc == address(0) ||
            _permit2 == address(0) ||
            _aggregator == address(0) ||
            _v4Router == address(0)
        ) revert InvalidDependency();
        if (
            _v2Router.code.length == 0 ||
            _v3Router.code.length == 0 ||
            _wusdc.code.length == 0 ||
            _permit2.code.length == 0 ||
            _aggregator.code.length == 0 ||
            _v4Router.code.length == 0
        ) revert InvalidDependency();

        address feeController_ = IAchExecutionRouter(_aggregator).feeController();
        address vault_ = IAchExecutionRouter(_aggregator).vault();
        if (feeController_.code.length == 0 || vault_.code.length == 0) revert InvalidDependency();
        IAchFeeControllerGasless controller = IAchFeeControllerGasless(feeController_);
        if (controller.feeBps() > MAX_PROTOCOL_FEE_BPS || controller.feeRecipient() == address(0)) {
            revert InvalidDependency();
        }

        V2_ROUTER = IUniswapV2Router(_v2Router);
        V3_ROUTER = IUniswapV3Router(_v3Router);
        WUSDC = _wusdc;
        PERMIT2 = IPermit2(_permit2);
        AGGREGATOR = IAchExecutionRouter(_aggregator);
        V4_ROUTER = IAchV4Router(_v4Router);
        FEE_CONTROLLER = controller;
        VAULT = IAchVaultGasless(vault_);
        V2_ROUTER_MODEL = _v2RouterModel;
        V3_ROUTER_MODEL = _v3RouterModel;
    }

    function executeSigned(
        SignedExecution calldata request,
        PermitData calldata permit,
        bytes calldata requestSignature
    ) external payable nonReentrant whenNotPaused returns (uint256 amountOut) {
        _verifySignedExecution(request, permit.nonce, permit.deadline, requestSignature);
        usedNonces[request.user][request.nonce] = true;

        if (request.kind == ExecutionKind.Aggregator) {
            amountOut = _executeSignedAggregator(request, permit);
        } else if (request.kind == ExecutionKind.V2) {
            amountOut = _executeSignedV2(request, permit);
        } else if (request.kind == ExecutionKind.V3Single) {
            amountOut = _executeSignedV3Single(request, permit);
        } else if (request.kind == ExecutionKind.V3Multi) {
            amountOut = _executeSignedV3Multi(request, permit);
        } else if (request.kind == ExecutionKind.V4) {
            amountOut = _executeSignedV4(request, permit);
        } else {
            revert InvalidRouteKind();
        }

        emit SignedExecutionExecuted(
            request.kind,
            request.user,
            request.tokenOut,
            request.amountIn,
            amountOut,
            request.recipient
        );
    }

    function executeAggregator(
        AggregatorRequest calldata request,
        PermitData calldata permit,
        bytes calldata requestSignature
    ) external payable nonReentrant whenNotPaused returns (uint256 netOut) {
        _verifyAggregatorRequest(request, permit.nonce, permit.deadline, requestSignature);
        usedNonces[request.user][request.nonce] = true;

        if (request.tokenIn == USDC_NATIVE) {
            if (msg.value != 0) revert BadValue();
            uint256 nativeAmount = _pullNativeUsdc(
                permit.nonce,
                permit.deadline,
                request.user,
                request.amountIn,
                permit.signature
            );
            netOut = AGGREGATOR.swap{value: nativeAmount}(
                address(0),
                request.tokenOut,
                nativeAmount,
                request.amountOutMin,
                request.recipient,
                request.referrer,
                request.routeData,
                request.deadline
            );
        } else if (request.tokenIn == address(0)) {
            if (msg.value != request.amountIn) revert BadValue();
            netOut = AGGREGATOR.swap{value: request.amountIn}(
                request.tokenIn,
                request.tokenOut,
                request.amountIn,
                request.amountOutMin,
                request.recipient,
                request.referrer,
                request.routeData,
                request.deadline
            );
        } else {
            if (msg.value != 0) revert BadValue();
            uint256 actualAmountIn = _pullViaPermit2(
                request.tokenIn,
                request.amountIn,
                permit.nonce,
                permit.deadline,
                request.user,
                permit.signature
            );
            IERC20(request.tokenIn).forceApprove(address(AGGREGATOR), actualAmountIn);
            netOut = AGGREGATOR.swap(
                request.tokenIn,
                request.tokenOut,
                actualAmountIn,
                request.amountOutMin,
                request.recipient,
                request.referrer,
                request.routeData,
                request.deadline
            );
            IERC20(request.tokenIn).forceApprove(address(AGGREGATOR), 0);
        }

        // A matured increase can be executed permissionlessly from a token/router
        // callback during the swap. Re-check after execution so the signed cap is strict.
        _validateSignedFee(request.maxFeeBps);

        emit AggregatorSwapExecuted(
            request.user,
            request.tokenIn,
            request.tokenOut,
            request.amountIn,
            netOut,
            request.recipient
        );
    }

    function executeV4(
        V4Request calldata request,
        PermitData calldata permit,
        bytes calldata requestSignature
    ) external payable nonReentrant whenNotPaused returns (uint256 amountOut) {
        _verifyV4Request(request, permit.nonce, permit.deadline, requestSignature);
        usedNonces[request.user][request.nonce] = true;

        address tokenIn = request.params.zeroForOne ? request.params.key.currency0 : request.params.key.currency1;
        address tokenOut = request.params.zeroForOne ? request.params.key.currency1 : request.params.key.currency0;
        bool nativeOutput = tokenOut == address(0);
        IAchV4Router.ExactInputSingleParams memory executionParams = request.params;
        executionParams.recipient = address(this);
        executionParams.amountOutMinimum = 0;
        uint256 beforeOutput = nativeOutput
            ? address(this).balance
            : IERC20(tokenOut).balanceOf(address(this));

        if (tokenIn == address(0)) {
            if (msg.value != request.params.amountIn) revert BadValue();
            uint256 baseline = address(this).balance - msg.value;
            V4_ROUTER.exactInputSingle{value: request.params.amountIn}(executionParams);
            // Forward any unused native (partial fill) back to the user rather than
            // leaving it stranded in this contract (M-02).
            _refundNativeTo(request.user, address(this).balance - baseline);
        } else {
            if (msg.value != 0) revert BadValue();
            uint256 inputBaseline = IERC20(tokenIn).balanceOf(address(this));
            uint256 received = _pullViaPermit2(
                tokenIn, request.params.amountIn, permit.nonce, permit.deadline, request.user, permit.signature
            );
            if (received != request.params.amountIn) revert TaxedInputUnsupported();
            IERC20(tokenIn).forceApprove(address(V4_ROUTER), request.params.amountIn);
            V4_ROUTER.exactInputSingle(executionParams);
            IERC20(tokenIn).forceApprove(address(V4_ROUTER), 0);
            uint256 unusedInput = IERC20(tokenIn).balanceOf(address(this)) - inputBaseline;
            if (unusedInput > 0) IERC20(tokenIn).safeTransfer(request.user, unusedInput);
        }

        uint256 grossOut = nativeOutput
            ? address(this).balance - beforeOutput
            : IERC20(tokenOut).balanceOf(address(this)) - beforeOutput;
        amountOut = _settleDirectOutput(
            tokenOut,
            grossOut,
            request.params.recipient,
            request.params.amountOutMinimum,
            request.maxFeeBps
        );

        emit V4SwapExecuted(
            request.user,
            tokenIn,
            tokenOut,
            request.params.amountIn,
            amountOut,
            request.params.recipient
        );
    }

    // NOTE: The legacy `execute`/`executeSplit` relayer paths were removed. They did
    // not bind the route to a user signature (only a Permit2 token pull), so a trusted
    // relayer could choose the route/slippage and extract value. All direct V2/V3/V4
    // and aggregator swaps now go through the signed paths (`executeSigned`/
    // `executeAggregator`/`executeV4`), where the route is part of the EIP-712 payload.

    function hashAggregatorRequest(
        AggregatorRequest calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) external view returns (bytes32) {
        return _hashAggregatorRequest(request, permitNonce, permitDeadline);
    }

    function hashV4Request(
        V4Request calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) external view returns (bytes32) {
        return _hashV4Request(request, permitNonce, permitDeadline);
    }

    function hashSignedExecution(
        SignedExecution calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) external view returns (bytes32) {
        return _hashSignedExecution(request, permitNonce, permitDeadline);
    }

    function protocolFeeBps() public view returns (uint16 currentFee) {
        currentFee = FEE_CONTROLLER.feeBps();
        if (currentFee > MAX_PROTOCOL_FEE_BPS) revert InvalidFeeTier();
    }

    function pause() external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }

    function rescueTokens(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    function rescueETH() external onlyOwner {
        (bool sent,) = owner().call{value: address(this).balance}("");
        if (!sent) revert NativeTransferFailed();
    }

    function depositNative() external payable nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        uint256 beforeBalance = IERC20(WUSDC).balanceOf(address(this));
        IWrappedNative(WUSDC).deposit{value: msg.value}();
        uint256 minted = IERC20(WUSDC).balanceOf(address(this)) - beforeBalance;
        if (minted == 0) revert DepositFailed();
        IERC20(WUSDC).safeTransfer(msg.sender, minted);
    }

    function withdrawNative(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        uint256 beforeWrapped = IERC20(WUSDC).balanceOf(address(this));
        IERC20(WUSDC).safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = IERC20(WUSDC).balanceOf(address(this)) - beforeWrapped;
        if (received == 0) revert ZeroAmount();
        uint256 beforeNative = address(this).balance;
        IWrappedNative(WUSDC).withdraw(received);
        uint256 nativeReceived = address(this).balance - beforeNative;
        if (nativeReceived == 0) revert DepositFailed();
        (bool sent,) = msg.sender.call{value: nativeReceived}("");
        if (!sent) revert NativeTransferFailed();
    }

    function _executeSignedAggregator(SignedExecution calldata request, PermitData calldata permit)
        internal returns (uint256 netOut)
    {
        if (request.tokenIn == USDC_NATIVE) {
            if (msg.value != 0) revert BadValue();
            uint256 nativeAmount = _pullNativeUsdc(
                permit.nonce,
                permit.deadline,
                request.user,
                request.amountIn,
                permit.signature
            );
            netOut = AGGREGATOR.swapWithSourceMask{value: nativeAmount}(
                address(0),
                request.tokenOut,
                nativeAmount,
                request.amountOutMin,
                request.recipient,
                request.referrer,
                request.data,
                request.sourceMask,
                request.deadline
            );
        } else if (request.tokenIn == address(0)) {
            if (msg.value != request.amountIn) revert BadValue();
            netOut = AGGREGATOR.swapWithSourceMask{value: request.amountIn}(
                request.tokenIn,
                request.tokenOut,
                request.amountIn,
                request.amountOutMin,
                request.recipient,
                request.referrer,
                request.data,
                request.sourceMask,
                request.deadline
            );
        } else {
            if (msg.value != 0) revert BadValue();
            uint256 actualAmountIn = _pullViaPermit2(
                request.tokenIn,
                request.amountIn,
                permit.nonce,
                permit.deadline,
                request.user,
                permit.signature
            );
            IERC20(request.tokenIn).forceApprove(address(AGGREGATOR), actualAmountIn);
            netOut = AGGREGATOR.swapWithSourceMask(
                request.tokenIn,
                request.tokenOut,
                actualAmountIn,
                request.amountOutMin,
                request.recipient,
                request.referrer,
                request.data,
                request.sourceMask,
                request.deadline
            );
            IERC20(request.tokenIn).forceApprove(address(AGGREGATOR), 0);
        }

        _validateSignedFee(request.maxFeeBps);
    }

    function _executeSignedV2(SignedExecution calldata request, PermitData calldata permit)
        internal returns (uint256 amountOut)
    {
        (address actualTokenIn, uint256 actualAmountIn, bool taxedInput) = _prepareDirectInput(request, permit);
        if (taxedInput && V2_ROUTER_MODEL == V2RouterModel.Standard) revert TaxedInputUnsupported();
        amountOut = _swapV2Signed(request, actualTokenIn, actualAmountIn);
    }

    function _executeSignedV3Single(SignedExecution calldata request, PermitData calldata permit)
        internal returns (uint256 amountOut)
    {
        (address actualTokenIn, uint256 actualAmountIn, bool taxedInput) = _prepareDirectInput(request, permit);
        if (taxedInput) revert TaxedInputUnsupported();
        amountOut = _swapV3SingleSigned(request, actualTokenIn, actualAmountIn);
    }

    function _executeSignedV3Multi(SignedExecution calldata request, PermitData calldata permit)
        internal returns (uint256 amountOut)
    {
        (address actualTokenIn, uint256 actualAmountIn, bool taxedInput) = _prepareDirectInput(request, permit);
        if (taxedInput) revert TaxedInputUnsupported();
        amountOut = _swapV3MultiSigned(request, actualTokenIn, actualAmountIn);
    }

    function _executeSignedV4(SignedExecution calldata request, PermitData calldata permit)
        internal returns (uint256 amountOut)
    {
        IAchV4Router.ExactInputSingleParams memory params = abi.decode(request.data, (IAchV4Router.ExactInputSingleParams));
        address tokenIn = params.zeroForOne ? params.key.currency0 : params.key.currency1;
        address tokenOut = params.zeroForOne ? params.key.currency1 : params.key.currency0;
        bool nativeUsdcInput = request.tokenIn == USDC_NATIVE && (tokenIn == address(0) || tokenIn == WUSDC);
        bool nativeOutput = tokenOut == address(0);
        if (params.key.currency0 >= params.key.currency1) revert SignedDataMismatch();
        if (!(tokenIn == request.tokenIn || nativeUsdcInput) || tokenOut != request.tokenOut) {
            revert SignedDataMismatch();
        }
        if (params.amountIn != (nativeUsdcInput ? _scaleNativeUsdc(request.amountIn) : request.amountIn)) {
            revert SignedDataMismatch();
        }
        if (
            params.amountOutMinimum != request.amountOutMin ||
            params.recipient != request.recipient ||
            params.deadline != request.deadline
        ) revert SignedDataMismatch();

        params.recipient = address(this);
        params.amountOutMinimum = 0;
        uint256 beforeOutput = nativeOutput
            ? address(this).balance
            : IERC20(tokenOut).balanceOf(address(this));

        if (tokenIn == address(0)) {
            uint256 baseline = address(this).balance - msg.value;
            if (nativeUsdcInput) {
                if (msg.value != 0) revert BadValue();
                _pullNativeUsdc(permit.nonce, permit.deadline, request.user, request.amountIn, permit.signature);
            } else if (msg.value != request.amountIn) {
                revert BadValue();
            }
            amountOut = V4_ROUTER.exactInputSingle{value: params.amountIn}(params);
            // Forward any unused native (partial fill) back to the user (M-02).
            _refundNativeTo(request.user, address(this).balance - baseline);
        } else {
            if (msg.value != 0) revert BadValue();
            uint256 inputBaseline = IERC20(tokenIn).balanceOf(address(this));
            if (nativeUsdcInput) {
                uint256 nativeAmount = _pullNativeUsdc(permit.nonce, permit.deadline, request.user, request.amountIn, permit.signature);
                uint256 wrapped = _wrapNativeUsdc(nativeAmount);
                if (wrapped != params.amountIn) revert DepositFailed();
            } else {
                uint256 received = _pullViaPermit2(
                    tokenIn, request.amountIn, permit.nonce, permit.deadline, request.user, permit.signature
                );
                if (received != params.amountIn) revert TaxedInputUnsupported();
            }
            IERC20(tokenIn).forceApprove(address(V4_ROUTER), params.amountIn);
            V4_ROUTER.exactInputSingle(params);
            IERC20(tokenIn).forceApprove(address(V4_ROUTER), 0);
            uint256 unusedInput = IERC20(tokenIn).balanceOf(address(this)) - inputBaseline;
            if (unusedInput > 0) IERC20(tokenIn).safeTransfer(request.user, unusedInput);
        }

        uint256 grossOut = nativeOutput
            ? address(this).balance - beforeOutput
            : IERC20(tokenOut).balanceOf(address(this)) - beforeOutput;
        amountOut = _settleDirectOutput(
            tokenOut, grossOut, request.recipient, request.amountOutMin, request.maxFeeBps
        );
    }

    function _prepareDirectInput(SignedExecution calldata request, PermitData calldata permit)
        internal returns (address actualTokenIn, uint256 actualAmountIn, bool taxedInput)
    {
        if (request.tokenIn == address(0)) {
            if (msg.value != request.amountIn) revert BadValue();
            uint256 beforeWrapped = IERC20(WUSDC).balanceOf(address(this));
            IWrappedNative(WUSDC).deposit{value: request.amountIn}();
            return (WUSDC, IERC20(WUSDC).balanceOf(address(this)) - beforeWrapped, false);
        }

        if (request.tokenIn == USDC_NATIVE) {
            if (msg.value != 0) revert BadValue();
            uint256 nativeAmount = _pullNativeUsdc(permit.nonce, permit.deadline, request.user, request.amountIn, permit.signature);
            return (WUSDC, _wrapNativeUsdc(nativeAmount), false);
        }

        if (msg.value != 0) revert BadValue();
        uint256 receivedAmountIn = _pullViaPermit2(
            request.tokenIn,
            request.amountIn,
            permit.nonce,
            permit.deadline,
            request.user,
            permit.signature
        );
        return (request.tokenIn, receivedAmountIn, receivedAmountIn < request.amountIn);
    }

    function _directOutputToken(address tokenOut) internal view returns (address) {
        return tokenOut == address(0) ? WUSDC : tokenOut;
    }

    function _swapV2Signed(SignedExecution calldata request, address actualTokenIn, uint256 actualAmountIn)
        internal returns (uint256)
    {
        address[] memory path = abi.decode(request.data, (address[]));
        if (path.length < 2) revert InvalidPath();
        if (path[0] != actualTokenIn || path[path.length - 1] != _directOutputToken(request.tokenOut)) {
            revert OutputTokenMismatch();
        }

        IERC20(actualTokenIn).forceApprove(address(V2_ROUTER), actualAmountIn);
        uint256 beforeOut;
        if (request.tokenOut == address(0)) {
            beforeOut = address(this).balance;
            if (V2_ROUTER_MODEL == V2RouterModel.FeeOnTransfer) {
                V2_ROUTER.swapExactTokensForETHSupportingFeeOnTransferTokens(
                    actualAmountIn, 0, path, address(this), request.deadline
                );
            } else {
                V2_ROUTER.swapExactTokensForETH(actualAmountIn, 0, path, address(this), request.deadline);
            }
            IERC20(actualTokenIn).forceApprove(address(V2_ROUTER), 0);
            uint256 grossOut = address(this).balance - beforeOut;
            return _settleDirectOutput(
                address(0), grossOut, request.recipient, request.amountOutMin, request.maxFeeBps
            );
        } else {
            address tokenOut = _directOutputToken(request.tokenOut);
            beforeOut = IERC20(tokenOut).balanceOf(address(this));
            if (V2_ROUTER_MODEL == V2RouterModel.FeeOnTransfer) {
                V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(
                    actualAmountIn, 0, path, address(this), request.deadline
                );
            } else {
                V2_ROUTER.swapExactTokensForTokens(actualAmountIn, 0, path, address(this), request.deadline);
            }
            IERC20(actualTokenIn).forceApprove(address(V2_ROUTER), 0);
            uint256 grossOut = IERC20(tokenOut).balanceOf(address(this)) - beforeOut;
            return _settleDirectOutput(
                tokenOut, grossOut, request.recipient, request.amountOutMin, request.maxFeeBps
            );
        }
    }

    function _swapV3SingleSigned(SignedExecution calldata request, address actualTokenIn, uint256 actualAmountIn)
        internal returns (uint256 amountOut)
    {
        (address tokenOut, uint24 fee) = abi.decode(request.data, (address, uint24));
        if (tokenOut != _directOutputToken(request.tokenOut)) revert OutputTokenMismatch();
        if (actualTokenIn == tokenOut) revert InvalidPath();
        if (fee == 0) revert InvalidFeeTier();

        bool nativeOut = request.tokenOut == address(0);
        uint256 beforeOut = IERC20(tokenOut).balanceOf(address(this));

        IERC20(actualTokenIn).forceApprove(address(V3_ROUTER), actualAmountIn);
        if (V3_ROUTER_MODEL == V3RouterModel.Legacy) {
            V3_ROUTER.exactInputSingle(IUniswapV3Router.ExactInputSingleParams({
                tokenIn: actualTokenIn,
                tokenOut: tokenOut,
                fee: fee,
                recipient: address(this),
                deadline: request.deadline,
                amountIn: actualAmountIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            }));
        } else {
            IUniswapV3Router02(address(V3_ROUTER)).exactInputSingle(IUniswapV3Router02.ExactInputSingleParams({
                tokenIn: actualTokenIn,
                tokenOut: tokenOut,
                fee: fee,
                recipient: address(this),
                amountIn: actualAmountIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            }));
        }
        IERC20(actualTokenIn).forceApprove(address(V3_ROUTER), 0);

        uint256 grossOut = IERC20(tokenOut).balanceOf(address(this)) - beforeOut;
        if (nativeOut) grossOut = _unwrapNativeOutput(grossOut);
        amountOut = _settleDirectOutput(
            nativeOut ? address(0) : tokenOut,
            grossOut,
            request.recipient,
            request.amountOutMin,
            request.maxFeeBps
        );
    }

    function _swapV3MultiSigned(SignedExecution calldata request, address actualTokenIn, uint256 actualAmountIn)
        internal returns (uint256 amountOut)
    {
        bytes memory path = abi.decode(request.data, (bytes));
        if (path.length < 43) revert InvalidPath();

        address pathTokenIn;
        assembly ("memory-safe") { pathTokenIn := shr(96, mload(add(path, 32))) }
        if (pathTokenIn != actualTokenIn) revert TokenInMismatch();

        address tokenOut;
        assembly ("memory-safe") { tokenOut := shr(96, mload(add(add(path, 32), sub(mload(path), 20)))) }
        if (tokenOut != _directOutputToken(request.tokenOut)) revert OutputTokenMismatch();

        bool nativeOut = request.tokenOut == address(0);
        uint256 beforeOut = IERC20(tokenOut).balanceOf(address(this));

        IERC20(actualTokenIn).forceApprove(address(V3_ROUTER), actualAmountIn);
        if (V3_ROUTER_MODEL == V3RouterModel.Legacy) {
            V3_ROUTER.exactInput(IUniswapV3Router.ExactInputParams({
                path: path,
                recipient: address(this),
                deadline: request.deadline,
                amountIn: actualAmountIn,
                amountOutMinimum: 0
            }));
        } else {
            IUniswapV3Router02(address(V3_ROUTER)).exactInput(IUniswapV3Router02.ExactInputParams({
                path: path,
                recipient: address(this),
                amountIn: actualAmountIn,
                amountOutMinimum: 0
            }));
        }
        IERC20(actualTokenIn).forceApprove(address(V3_ROUTER), 0);

        uint256 grossOut = IERC20(tokenOut).balanceOf(address(this)) - beforeOut;
        if (nativeOut) grossOut = _unwrapNativeOutput(grossOut);
        amountOut = _settleDirectOutput(
            nativeOut ? address(0) : tokenOut,
            grossOut,
            request.recipient,
            request.amountOutMin,
            request.maxFeeBps
        );
    }

    function _verifyAggregatorRequest(
        AggregatorRequest calldata request,
        uint256 permitNonce,
        uint256 permitDeadline,
        bytes calldata signature
    ) internal view {
        if (request.amountIn == 0) revert ZeroAmount();
        if (request.amountOutMin == 0) revert ZeroAmount();
        if (request.deadline < block.timestamp || permitDeadline < block.timestamp) revert DeadlineExpired();
        if (request.user == address(0) || request.recipient == address(0) || request.recipient == address(this)) {
            revert InvalidPath();
        }
        _validateSignedFee(request.maxFeeBps);
        if (usedNonces[request.user][request.nonce]) revert NonceUsed();
        if (ECDSA.recover(_hashAggregatorRequest(request, permitNonce, permitDeadline), signature) != request.user) {
            revert BadSignature();
        }
    }

    function _verifyV4Request(
        V4Request calldata request,
        uint256 permitNonce,
        uint256 permitDeadline,
        bytes calldata signature
    ) internal view {
        if (request.params.amountIn == 0) revert ZeroAmount();
        if (request.params.amountOutMinimum == 0) revert ZeroAmount();
        if (request.params.deadline < block.timestamp || permitDeadline < block.timestamp) revert DeadlineExpired();
        if (
            request.user == address(0) ||
            request.params.recipient == address(0) ||
            request.params.recipient == address(this)
        ) revert InvalidPath();
        _validateSignedFee(request.maxFeeBps);
        if (usedNonces[request.user][request.nonce]) revert NonceUsed();
        if (request.params.key.currency0 >= request.params.key.currency1) revert InvalidPath();
        if (ECDSA.recover(_hashV4Request(request, permitNonce, permitDeadline), signature) != request.user) {
            revert BadSignature();
        }
    }

    function _verifySignedExecution(
        SignedExecution calldata request,
        uint256 permitNonce,
        uint256 permitDeadline,
        bytes calldata signature
    ) internal view {
        if (request.amountIn == 0) revert ZeroAmount();
        if (request.amountOutMin == 0) revert ZeroAmount();
        if (request.deadline < block.timestamp) revert DeadlineExpired();
        if (request.tokenIn != address(0) && permitDeadline < block.timestamp) revert DeadlineExpired();
        if (request.user == address(0) || request.recipient == address(0) || request.recipient == address(this)) {
            revert InvalidPath();
        }
        if (request.tokenIn == request.tokenOut) revert InvalidPath();
        if (request.kind == ExecutionKind.Aggregator) {
            if (request.sourceMask == 0) revert InvalidPath();
        } else if (request.sourceMask != 0) {
            revert InvalidPath();
        }
        _validateSignedFee(request.maxFeeBps);
        if (usedNonces[request.user][request.nonce]) revert NonceUsed();
        if (ECDSA.recover(_hashSignedExecution(request, permitNonce, permitDeadline), signature) != request.user) {
            revert BadSignature();
        }
    }

    function _hashAggregatorRequest(
        AggregatorRequest calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) internal view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(
            AGGREGATOR_REQUEST_TYPEHASH,
            request.user,
            request.tokenIn,
            request.tokenOut,
            request.amountIn,
            request.amountOutMin,
            request.maxFeeBps,
            request.recipient,
            request.referrer,
            request.deadline,
            request.nonce,
            keccak256(request.routeData),
            permitNonce,
            permitDeadline
        )));
    }

    function _hashV4Request(
        V4Request calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) internal view returns (bytes32) {
        bytes32 poolKeyHash = keccak256(abi.encode(
            V4_POOL_KEY_TYPEHASH,
            request.params.key.currency0,
            request.params.key.currency1,
            request.params.key.fee,
            request.params.key.tickSpacing,
            request.params.key.hooks
        ));

        return _hashTypedDataV4(keccak256(abi.encode(
            V4_REQUEST_TYPEHASH,
            request.user,
            request.nonce,
            request.maxFeeBps,
            poolKeyHash,
            request.params.zeroForOne,
            request.params.amountIn,
            request.params.amountOutMinimum,
            request.params.sqrtPriceLimitX96,
            request.params.recipient,
            request.params.deadline,
            keccak256(request.params.hookData),
            permitNonce,
            permitDeadline
        )));
    }

    function _hashSignedExecution(
        SignedExecution calldata request,
        uint256 permitNonce,
        uint256 permitDeadline
    ) internal view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(
            SIGNED_EXECUTION_TYPEHASH,
            request.kind,
            request.user,
            request.tokenIn,
            request.tokenOut,
            request.amountIn,
            request.amountOutMin,
            request.maxFeeBps,
            request.recipient,
            request.referrer,
            request.deadline,
            request.nonce,
            request.sourceMask,
            keccak256(request.data),
            permitNonce,
            permitDeadline
        )));
    }

    function _pullViaPermit2(
        address token,
        uint256 amount,
        uint256 nonce,
        uint256 deadline,
        address tokenOwner,
        bytes calldata sig
    ) internal returns (uint256 received) {
        uint256 beforeBalance = token == USDC_NATIVE
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));

        if (sig.length == 0) {
            if (amount > type(uint160).max) revert InvalidPath();
            PERMIT2.transferFrom(tokenOwner, address(this), uint160(amount), token);
        } else {
            PERMIT2.permitTransferFrom(
                IPermit2.PermitTransferFrom({
                    permitted: IPermit2.TokenPermissions({token: token, amount: amount}),
                    nonce: nonce,
                    deadline: deadline
                }),
                IPermit2.SignatureTransferDetails({to: address(this), requestedAmount: amount}),
                tokenOwner,
                sig
            );
        }

        uint256 afterBalance = token == USDC_NATIVE
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
        received = afterBalance - beforeBalance;
        if (token == USDC_NATIVE) {
            if (received % USDC_SCALE != 0) revert DepositFailed();
            received /= USDC_SCALE;
        }
        if (received == 0) revert ZeroAmount();
    }

    function _scaleNativeUsdc(uint256 amount) internal pure returns (uint256) {
        return amount * USDC_SCALE;
    }

    function _pullNativeUsdc(
        uint256 nonce,
        uint256 deadline,
        address user,
        uint256 amount,
        bytes calldata signature
    ) internal returns (uint256 nativeAmount) {
        nativeAmount = _scaleNativeUsdc(amount);
        uint256 nativeBefore = address(this).balance;
        _pullViaPermit2(USDC_NATIVE, amount, nonce, deadline, user, signature);
        if (address(this).balance < nativeBefore + nativeAmount) revert DepositFailed();
    }

    function _wrapNativeUsdc(uint256 nativeAmount) internal returns (uint256 wrappedAmount) {
        uint256 beforeBalance = IERC20(WUSDC).balanceOf(address(this));
        IWrappedNative(WUSDC).deposit{value: nativeAmount}();
        wrappedAmount = IERC20(WUSDC).balanceOf(address(this)) - beforeBalance;
        if (wrappedAmount == 0) revert DepositFailed();
    }

    function _unwrapNativeOutput(uint256 amount) internal returns (uint256 nativeReceived) {
        uint256 beforeNative = address(this).balance;
        IWrappedNative(WUSDC).withdraw(amount);
        nativeReceived = address(this).balance - beforeNative;
        if (nativeReceived == 0) revert DepositFailed();
    }

    function _validateSignedFee(uint16 maxFeeBps) internal view {
        if (maxFeeBps > MAX_PROTOCOL_FEE_BPS || protocolFeeBps() > maxFeeBps) {
            revert FeeAboveSignedMaximum();
        }
    }

    /// @dev Direct DEX paths settle through this contract so the signed minimum
    ///      applies after the protocol fee and any output-token transfer tax.
    function _settleDirectOutput(
        address tokenOut,
        uint256 grossOut,
        address recipient,
        uint256 amountOutMin,
        uint16 maxFeeBps
    ) internal returns (uint256 netOut) {
        _validateSignedFee(maxFeeBps);
        uint16 currentFeeBps = protocolFeeBps();
        address feeRecipient = FEE_CONTROLLER.feeRecipient();
        if (feeRecipient == address(0)) revert InvalidDependency();

        uint256 nominalFee = grossOut * currentFeeBps / 10000;
        uint256 nominalNetOut = grossOut - nominalFee;
        uint256 actualFeeCredited;

        if (tokenOut == address(0)) {
            if (nominalNetOut < amountOutMin) revert MinimumOutputNotMet();
            if (nominalFee > 0) {
                VAULT.credit{value: nominalFee}(address(0), feeRecipient, nominalFee);
                actualFeeCredited = nominalFee;
            }
            _refundNativeTo(recipient, nominalNetOut);
            netOut = nominalNetOut;
        } else {
            if (nominalFee > 0) {
                uint256 beforeVault = IERC20(tokenOut).balanceOf(address(VAULT));
                IERC20(tokenOut).safeTransfer(address(VAULT), nominalFee);
                actualFeeCredited = IERC20(tokenOut).balanceOf(address(VAULT)) - beforeVault;
                if (actualFeeCredited > 0) VAULT.credit(tokenOut, feeRecipient, actualFeeCredited);
            }

            uint256 beforeRecipient = IERC20(tokenOut).balanceOf(recipient);
            IERC20(tokenOut).safeTransfer(recipient, nominalNetOut);
            netOut = IERC20(tokenOut).balanceOf(recipient) - beforeRecipient;
            if (netOut < amountOutMin) revert MinimumOutputNotMet();
        }

        emit DirectOutputSettled(tokenOut, recipient, grossOut, nominalFee, actualFeeCredited, netOut);
    }

    /// @dev Forward leftover native (e.g. a V4 partial-fill refund) to the user.
    function _refundNativeTo(address user, uint256 amount) internal {
        if (amount == 0) return;
        (bool sent,) = user.call{value: amount}("");
        if (!sent) revert NativeTransferFailed();
    }

    receive() external payable {}
}
