// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "../interfaces/IShared.sol";
import "../libraries/SafeTransferLib.sol";

contract MockPoolManager is IPoolManager {
    using SafeTransferLib for address;

    uint256 public rateBps = 20000;
    uint256 public fillBps = 10000;

    function setRateBps(uint256 _rateBps) external {
        rateBps = _rateBps;
    }

    function setFillBps(uint256 _fillBps) external {
        require(_fillBps > 0 && _fillBps <= 10000, "fill");
        fillBps = _fillBps;
    }

    function unlock(bytes calldata data) external returns (bytes memory) {
        return IUnlockCallback(msg.sender).unlockCallback(data);
    }

    function swap(PoolKey memory, SwapParams memory params, bytes calldata)
        external view returns (BalanceDelta)
    {
        require(params.amountSpecified < 0, "exact in");
        uint256 amountIn = uint256(-params.amountSpecified) * fillBps / 10000;
        uint256 amountOut = amountIn * rateBps / 10000;
        require(amountIn <= uint256(uint128(type(int128).max)), "in too large");
        require(amountOut <= uint256(uint128(type(int128).max)), "out too large");

        if (params.zeroForOne) {
            return _delta(-int128(uint128(amountIn)), int128(uint128(amountOut)));
        }
        return _delta(int128(uint128(amountOut)), -int128(uint128(amountIn)));
    }

    function settle() external payable returns (uint256) {
        return msg.value;
    }

    function take(Currency currency, address to, uint256 amount) external {
        address token = Currency.unwrap(currency);
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "send");
        } else {
            token.safeTransfer(to, amount);
        }
    }

    function sync(Currency) external {}

    function initialize(PoolKey memory, uint160) external pure returns (int24 tick) {
        return 0;
    }

    function getSlot0(bytes32) external pure returns (
        uint160 sqrtPriceX96,
        int24 tick,
        uint24 protocolFee,
        uint24 lpFee
    ) {
        return (1, 0, 0, 0);
    }

    function _delta(int128 amount0, int128 amount1) internal pure returns (BalanceDelta) {
        int256 packed = (int256(amount0) << 128) | int256(uint256(uint128(amount1)));
        return BalanceDelta.wrap(packed);
    }

    receive() external payable {}
}
