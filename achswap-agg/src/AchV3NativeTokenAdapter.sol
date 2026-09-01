// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./AchV3Adapter.sol";

/**
 * @title AchV3NativeTokenAdapter
 * @notice V3 adapter for a protocol-level dual native/ERC20 currency interface.
 *         It performs exact decimal conversion and never deploys or calls a
 *         wrapper. For Arc, pass the canonical 0x3600... USDC interface and 1e12.
 */
contract AchV3NativeTokenAdapter is AchV3Adapter {
    using SafeTransferLib for address;

    uint256 public immutable nativeScale;

    constructor(
        address _router,
        address _factory,
        address _quoter,
        address _nativeToken,
        uint256 _nativeScale
    ) AchV3Adapter(_router, _factory, _quoter, _nativeToken) {
        require(_nativeScale > 0, "scale");
        nativeScale = _nativeScale;
    }

    function nativeConfig() external view override returns (uint8 mode, address asset) {
        return (2, wusdc);
    }

    function quote(address tokenIn, address tokenOut, uint256 amountIn)
        external override returns (uint256 bestOut, bytes memory routeData)
    {
        if (tokenIn == address(0)) {
            if (amountIn % nativeScale != 0) return (0, "");
            amountIn /= nativeScale;
        }

        address _in = tokenIn == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        if (_in == _out) return (0, "");

        (bestOut, routeData) = _bestDirectRoute(_in, _out, amountIn);
        (uint256 hopOut, bytes memory hopData) = _bestHopRoute(_in, _out, amountIn);
        if (hopOut > bestOut) {
            bestOut = hopOut;
            routeData = hopData;
        }
        if (tokenOut == address(0)) bestOut *= nativeScale;
    }

    /// @notice Same route pricing as the base adapter, through this deployment's
    ///         native-unit conversion, so the split search sizes native legs against
    ///         the same figures `quote` reports.
    function quoteOnPath(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData
    ) external override returns (uint256 amountOut) {
        if (amountIn == 0) return 0;
        if (tokenIn == address(0)) {
            if (amountIn % nativeScale != 0) return 0;
            amountIn /= nativeScale;
        }

        address _in = tokenIn == address(0) ? wusdc : tokenIn;
        address _out = tokenOut == address(0) ? wusdc : tokenOut;
        if (_in == _out) return 0;

        amountOut = _priceRoute(_in, _out, amountIn, routeData);
        if (tokenOut == address(0)) amountOut *= nativeScale;
    }

    function execute(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bytes calldata routeData,
        address recipient
    ) external payable override onlyExecutor returns (uint256 out) {
        bool nativeIn = tokenIn == address(0);
        bool nativeOut = tokenOut == address(0);
        if (nativeIn) {
            require(msg.value == amountIn && amountIn % nativeScale == 0, "value");
        } else {
            require(msg.value == 0, "value");
        }

        (address[] memory path, uint24[] memory fees, FeeSlice[] memory slices) =
            abi.decode(routeData, (address[], uint24[], FeeSlice[]));
        address _in = nativeIn ? wusdc : tokenIn;
        address _out = nativeOut ? wusdc : tokenOut;
        require(path.length >= 2 && path[0] == _in && path[path.length - 1] == _out, "tokens");

        uint256 sellAmount = nativeIn ? amountIn / nativeScale : IERC20(_in).balanceOf(address(this));
        if (!nativeIn && sellAmount > amountIn) sellAmount = amountIn;
        require(sellAmount > 0 && IERC20(_in).balanceOf(address(this)) >= sellAmount, "zero received");

        address dexRecipient = nativeOut ? address(this) : recipient;
        uint256 beforeOut = IERC20(_out).balanceOf(dexRecipient);

        if (slices.length > 1) {
            require(path.length == 2, "spread path");
            // One allowance covers every slice; see AchV3Adapter for the reasoning.
            _in.ensureAllowance(router, sellAmount);
            uint256 rem = sellAmount;
            for (uint256 i = 0; i < slices.length; i++) {
                uint256 sIn = i == slices.length - 1 ? rem : sellAmount * slices[i].bps / 10000;
                rem -= sIn;
                _routerExactInputSingle(path[0], path[1], slices[i].fee, dexRecipient, sIn);
            }
        } else {
            _in.ensureAllowance(router, sellAmount);
            if (path.length == 2) {
                require(fees.length == 1, "fees");
                _routerExactInputSingle(path[0], path[1], fees[0], dexRecipient, sellAmount);
            } else {
                require(fees.length == path.length - 1, "fees");
                _routerExactInput(_pack(path, fees), dexRecipient, sellAmount);
            }
        }

        uint256 receivedOut = IERC20(_out).balanceOf(dexRecipient) - beforeOut;
        if (!nativeOut) return receivedOut;
        out = receivedOut * nativeScale;
        (bool sent,) = recipient.call{value: out}("");
        require(sent, "native out");
    }
}
