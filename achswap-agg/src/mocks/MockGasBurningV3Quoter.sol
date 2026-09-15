// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;
import "../interfaces/IShared.sol";

contract MockGasBurningV3Quoter {
    bool public burnPath;
    bool public zeroBadTier;
    function setBurnPath(bool value) external { burnPath = value; }
    function setZeroBadTier(bool value) external { zeroBadTier = value; }
    function _single(address tokenIn, address tokenOut, uint24 fee, uint256 amount) internal view returns(uint256) {
        // Reproduce a direction-specific bad pool alongside a healthy fee tier.
        if (fee == 100 && tokenIn < tokenOut) {
            if (zeroBadTier) return 0;
            assembly { invalid() }
        }
        // A concave quote makes partial allocations attractive: a zero leg must
        // not create a bogus spread even if the surviving leg beats a full quote.
        return amount <= 50 ? amount * 10 : amount;
    }
    function quoteExactInputSingle(IQuoterV2.QuoteExactInputSingleParams memory p)
        external view returns(uint256,uint160,uint32,uint256)
    { return (_single(p.tokenIn,p.tokenOut,p.fee,p.amountIn), 1, 0, 80000); }
    function quoteExactInputSingle(address a,address b,uint24 fee,uint256 amount,uint160)
        external view returns(uint256)
    { return _single(a,b,fee,amount); }
    function quoteExactInput(bytes calldata, uint256 amount) external view returns(uint256,uint160[] memory,uint32[] memory,uint256) {
        if (burnPath) { assembly { invalid() } }
        return(amount,new uint160[](0),new uint32[](0),80000);
    }
}
