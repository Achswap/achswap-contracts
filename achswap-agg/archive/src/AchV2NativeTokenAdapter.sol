// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./AchV2Adapter.sol";

/**
 * @title AchV2NativeTokenAdapter
 * @notice V2 adapter for chains where a canonical ERC20 interface and the raw
 *         gas token share one underlying balance but use different decimals.
 *         Arc is the primary example: native USDC is 18 decimals while
 *         0x3600... is a 6-decimal ERC20 interface, so nativeScale is 1e12.
 *
 *         This contract does not wrap. It must only be used when the configured
 *         nativeToken really is a protocol-level dual interface. A high system
 *         event-emitter address is not a token and must never be supplied.
 */
contract AchV2NativeTokenAdapter is AchV2Adapter {
    using SafeTransferLib for address;

    uint256 public immutable nativeScale;

    constructor(
        address _router,
        address _factory,
        address _nativeToken,
        uint256 _nativeScale
    ) AchV2Adapter(_router, _factory, _nativeToken) {
        require(_nativeScale > 0, "scale");
        nativeScale = _nativeScale;
    }

    function nativeConfig() external view override returns (uint8 mode, address asset) {
        return (2, wusdc);
    }

    function quote(address tokenIn, address tokenOut, uint256 amountIn)
        external view override returns (uint256 bestOut, bytes memory routeData)
    {
        if (tokenIn == address(0)) {
            if (amountIn % nativeScale != 0) return (0, "");
            amountIn /= nativeScale;
        }

        address _in = tokenIn == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        if (_in == _out) return (0, "");

        (bestOut, routeData) = _bestPath(_in, _out, amountIn);
        if (tokenOut == address(0)) bestOut *= nativeScale;
    }

    /// @notice Same path pricing as the base adapter, through this deployment's
    ///         native-unit conversion. Without the override the engine would size
    ///         splits against unscaled figures on native legs, so this mirrors the
    ///         exact rounding `quote` applies rather than approximating it.
    function quoteOnPath(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData
    ) external view override returns (uint256 amountOut) {
        if (amountIn == 0) return 0;
        if (tokenIn == address(0)) {
            if (amountIn % nativeScale != 0) return 0;
            amountIn /= nativeScale;
        }

        address _in = tokenIn == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        if (_in == _out) return 0;

        address[] memory path = abi.decode(routeData, (address[]));
        if (path.length < 2 || path.length > uint256(MAX_HOPS_LIMIT) + 1) return 0;
        if (path[0] != _in || path[path.length - 1] != _out) return 0;

        amountOut = _quotePath(path, amountIn);
        if (tokenOut == address(0)) amountOut *= nativeScale;
    }

    function execute(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData,
        address recipient
    ) external payable override onlyExecutor returns (uint256) {
        bool nativeIn = tokenIn == address(0);
        bool nativeOut = tokenOut == address(0);
        if (nativeIn) {
            require(msg.value == amountIn && amountIn % nativeScale == 0, "value");
        } else {
            require(msg.value == 0, "value");
        }

        address[] memory path = abi.decode(routeData, (address[]));
        address _in = nativeIn ? wusdc : tokenIn;
        address _out = nativeOut ? wusdc : tokenOut;
        require(path.length >= 2 && path.length <= uint256(MAX_HOPS_LIMIT) + 1, "path");
        require(path[0] == _in && path[path.length - 1] == _out, "tokens");

        uint256 sellAmount = nativeIn ? amountIn / nativeScale : IERC20(_in).balanceOf(address(this));
        if (!nativeIn && sellAmount > amountIn) sellAmount = amountIn;
        require(sellAmount > 0 && IERC20(_in).balanceOf(address(this)) >= sellAmount, "zero received");

        address dexRecipient = nativeOut ? address(this) : recipient;
        uint256 beforeOut = IERC20(_out).balanceOf(dexRecipient);
        _in.ensureAllowance(router, sellAmount);
        _swapTokens(sellAmount, path, dexRecipient);

        uint256 receivedOut = IERC20(_out).balanceOf(dexRecipient) - beforeOut;
        if (!nativeOut) return receivedOut;

        uint256 nativeOutAmount = receivedOut * nativeScale;
        (bool sent,) = recipient.call{value: nativeOutAmount}("");
        require(sent, "native out");
        return nativeOutAmount;
    }
}
