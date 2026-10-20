// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Test double for Virtuals' FFactory: one curve pair per (launch token, asset) pair.
contract MockVirtualsFactory {
    mapping(address => mapping(address => address)) private pairs;

    function setPair(address token, address asset, address pair) external {
        pairs[token][asset] = pair;
        pairs[asset][token] = pair;
    }

    function getPair(address tokenA, address tokenB) external view returns (address) {
        return pairs[tokenA][tokenB];
    }
}

/// @dev Test double for Virtuals' FRouterV3 + FPairV2: a constant-k curve per token with a
///      percentage tax per side, pulling the input from `to` and paying `to`, like the real one.
///      `mode` makes it misbehave: 1 pulls one unit less than the input, 2 pays nothing,
///      3 leaves without pulling anything.
contract MockVirtualsRouter {
    IERC20 public immutable asset;
    address public immutable taxVault;
    uint256 public buyTax = 1;
    uint256 public sellTax = 1;
    uint8 public mode;

    struct Curve {
        uint256 reserveToken;
        uint256 reserveAsset;
        uint256 k;
    }

    mapping(address => Curve) public curves;

    constructor(address asset_, address taxVault_) {
        asset = IERC20(asset_);
        taxVault = taxVault_;
    }

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function setCurve(address token, uint256 reserveToken, uint256 reserveAsset) external {
        curves[token] = Curve(reserveToken, reserveAsset, reserveToken * reserveAsset);
    }

    function quoteBuy(address token, uint256 amountIn) public view returns (uint256) {
        Curve memory c = curves[token];
        uint256 amount = amountIn - (buyTax * amountIn) / 100;
        return c.reserveToken - c.k / (c.reserveAsset + amount);
    }

    function quoteSell(address token, uint256 amountIn) public view returns (uint256) {
        Curve memory c = curves[token];
        uint256 out = c.reserveAsset - c.k / (c.reserveToken + amountIn);
        return out - (sellTax * out) / 100;
    }

    function buy(uint256 amountIn, address token, address to, bool) external returns (uint256, uint256) {
        if (mode == 3) return (0, 0);
        Curve storage c = curves[token];
        uint256 fee = (buyTax * amountIn) / 100;
        uint256 amount = amountIn - fee;
        uint256 pulled = mode == 1 ? amount - 1 : amount;
        require(asset.transferFrom(to, address(this), pulled), "pull");
        require(asset.transferFrom(to, taxVault, fee), "tax");
        uint256 out = c.reserveToken - c.k / (c.reserveAsset + amount);
        c.reserveToken -= out;
        c.reserveAsset += amount;
        if (mode != 2) require(IERC20(token).transfer(to, out), "pay");
        return (amount, out);
    }

    function sell(uint256 amountIn, address token, address to) external returns (uint256, uint256) {
        if (mode == 3) return (0, 0);
        Curve storage c = curves[token];
        uint256 out = c.reserveAsset - c.k / (c.reserveToken + amountIn);
        require(IERC20(token).transferFrom(to, address(this), mode == 1 ? amountIn - 1 : amountIn), "pull");
        uint256 fee = (sellTax * out) / 100;
        if (mode != 2) require(asset.transfer(to, out - fee), "pay");
        require(asset.transfer(taxVault, fee), "tax");
        c.reserveToken += amountIn;
        c.reserveAsset -= out;
        return (amountIn, out);
    }
}

/// @dev Test double for Virtuals' BondingV5: trading switch per token, deadline and minimum.
contract MockVirtualsBonding {
    MockVirtualsRouter public immutable router;
    mapping(address => bool) public trading;

    constructor(address router_) {
        router = MockVirtualsRouter(router_);
    }

    function setTrading(address token, bool on) external {
        trading[token] = on;
    }

    function buy(uint256 amountIn, address token, uint256 amountOutMin, uint256 deadline) external payable returns (bool) {
        require(trading[token], "InvalidTokenStatus");
        require(block.timestamp <= deadline, "InvalidInput");
        (, uint256 out) = router.buy(amountIn, token, msg.sender, false);
        require(out != 0 && out >= amountOutMin, "SlippageTooHigh");
        return true;
    }

    function sell(uint256 amountIn, address token, uint256 amountOutMin, uint256 deadline) external returns (bool) {
        require(trading[token], "InvalidTokenStatus");
        require(block.timestamp <= deadline, "InvalidInput");
        (, uint256 out) = router.sell(amountIn, token, msg.sender);
        require(out != 0 && out >= amountOutMin, "SlippageTooHigh");
        return true;
    }
}

/// @dev A curve pair placeholder: the adapter only checks that the factory names a contract.
contract MockVirtualsPair {}
