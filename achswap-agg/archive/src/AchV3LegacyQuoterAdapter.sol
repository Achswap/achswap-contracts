// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./AchV3Adapter.sol";
import "./AchV3NativeTokenAdapter.sol";

/**
 * @notice V3 adapter for deployments that use the original Quoter ABI.
 *         Router execution remains the original deadline-bearing SwapRouter.
 */
contract AchV3LegacyQuoterAdapter is AchV3Adapter {
    constructor(address _router, address _factory, address _quoter, address _wusdc)
        AchV3Adapter(_router, _factory, _quoter, _wusdc)
    {}

    function quoterModel() external pure returns (uint8) { return 1; }

    function _quoteExactInputSingle(address tin, address tout, uint24 fee, uint256 amountIn)
        internal override returns (uint256 amountOut)
    {
        try IQuoterV1(quoter).quoteExactInputSingle{gas: SINGLE_QUOTE_GAS}(tin, tout, fee, amountIn, 0)
            returns (uint256 o) { return o; }
        catch { return 0; }
    }

    function _quoteExactInput(bytes memory path, uint256 amountIn)
        internal override returns (uint256 amountOut)
    {
        try IQuoterV1(quoter).quoteExactInput{gas: PATH_QUOTE_GAS}(path, amountIn) returns (uint256 o) { return o; }
        catch { return 0; }
    }
}

/**
 * @notice Legacy-Quoter V3 adapter for Arc's canonical dual native/ERC20 USDC.
 */
contract AchV3LegacyQuoterNativeTokenAdapter is AchV3NativeTokenAdapter {
    constructor(
        address _router,
        address _factory,
        address _quoter,
        address _nativeToken,
        uint256 _nativeScale
    ) AchV3NativeTokenAdapter(_router, _factory, _quoter, _nativeToken, _nativeScale) {}

    function quoterModel() external pure returns (uint8) { return 1; }

    function _quoteExactInputSingle(address tin, address tout, uint24 fee, uint256 amountIn)
        internal override returns (uint256 amountOut)
    {
        try IQuoterV1(quoter).quoteExactInputSingle{gas: SINGLE_QUOTE_GAS}(tin, tout, fee, amountIn, 0)
            returns (uint256 o) { return o; }
        catch { return 0; }
    }

    function _quoteExactInput(bytes memory path, uint256 amountIn)
        internal override returns (uint256 amountOut)
    {
        try IQuoterV1(quoter).quoteExactInput{gas: PATH_QUOTE_GAS}(path, amountIn) returns (uint256 o) { return o; }
        catch { return 0; }
    }
}
