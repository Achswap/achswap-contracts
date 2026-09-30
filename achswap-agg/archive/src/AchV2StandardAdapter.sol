// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "./AchV2Adapter.sol";
import "./AchV2NativeTokenAdapter.sol";

/**
 * @notice V2 adapter for routers that expose the standard token-to-token swap
 *         method but no fee-on-transfer supporting method.
 */
contract AchV2StandardAdapter is AchV2Adapter {
    constructor(address _router, address _factory, address _wusdc)
        AchV2Adapter(_router, _factory, _wusdc)
    {}

    function supportsFeeOnTransferInput() external pure override returns (bool) { return false; }
    function routerModel() external pure override returns (uint8) { return 2; }

    function _swapTokens(uint256 sellAmount, address[] memory path, address recipient)
        internal override
    {
        IV2Router(router).swapExactTokensForTokens(
            sellAmount, 0, path, recipient, block.timestamp
        );
    }
}

/**
 * @notice Standard-method V2 router variant for Arc's canonical native/ERC20
 *         dual interface.
 */
contract AchV2StandardNativeTokenAdapter is AchV2NativeTokenAdapter {
    constructor(
        address _router,
        address _factory,
        address _nativeToken,
        uint256 _nativeScale
    ) AchV2NativeTokenAdapter(_router, _factory, _nativeToken, _nativeScale) {}

    function supportsFeeOnTransferInput() external pure override returns (bool) { return false; }
    function routerModel() external pure override returns (uint8) { return 2; }

    function _swapTokens(uint256 sellAmount, address[] memory path, address recipient)
        internal override
    {
        IV2Router(router).swapExactTokensForTokens(
            sellAmount, 0, path, recipient, block.timestamp
        );
    }
}
