// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract MockPermit2 {
    using SafeERC20 for IERC20;

    address public constant USDC_NATIVE = 0x3600000000000000000000000000000000000000;
    uint256 public constant USDC_SCALE = 1e12;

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
        bytes calldata
    ) external {
        require(permit.deadline >= block.timestamp, "deadline");
        require(transferDetails.requestedAmount <= permit.permitted.amount, "amount");
        if (permit.permitted.token == USDC_NATIVE) {
            _sendNative(transferDetails.to, transferDetails.requestedAmount * USDC_SCALE);
            return;
        }
        IERC20(permit.permitted.token).safeTransferFrom(owner, transferDetails.to, transferDetails.requestedAmount);
    }

    function transferFrom(address from, address to, uint160 amount, address token) external {
        if (token == USDC_NATIVE) {
            _sendNative(to, uint256(amount) * USDC_SCALE);
            return;
        }
        IERC20(token).safeTransferFrom(from, to, amount);
    }

    function _sendNative(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        require(ok, "send");
    }

    receive() external payable {}
}
