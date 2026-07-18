// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "./interfaces/IShared.sol";
import "./libraries/SafeTransferLib.sol";

/**
 * @title  AchVault
 * @notice Central fee accumulator for the AchSwap aggregator system.
 *         Only the authorised router can credit fees.
 *         Any account calls claimFees() to withdraw their own balance.
 */
contract AchVault {
    using SafeTransferLib for address;

    address public owner;
    address public pendingOwner;
    address public router;          // AchExecutionRouter — set once, after deploy

    // feeBalance[token][account]  (address(0) token = native USDC)
    mapping(address => mapping(address => uint256)) public feeBalance;

    event RouterSet(address indexed router);
    event FeesCredited(address indexed token, address indexed account, uint256 amount);
    event FeesClaimed(address indexed token, address indexed account, uint256 amount);
    event OwnershipTransferStarted(address indexed prev, address indexed next);
    event OwnershipTransferred(address indexed prev, address indexed next);

    modifier onlyOwner()  { require(msg.sender == owner,  "not owner");  _; }
    modifier onlyRouter() { require(msg.sender == router, "not router"); _; }

    constructor() { owner = msg.sender; }

    /* ── Admin ─────────────────────────────────────────────────────── */

    /// @notice Set the authorised router. Set-once: cannot be repointed later, so a
    ///         compromised owner cannot swap in a malicious router to drain/mis-credit fees.
    function setRouter(address _router) external onlyOwner {
        require(_router != address(0), "zero");
        require(router == address(0), "router set");
        router = _router;
        emit RouterSet(_router);
    }

    /// @notice Step 1 of two-step ownership transfer. New owner must accept.
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero");
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Step 2 — pending owner accepts, preventing transfer to a wrong/dead address.
    function acceptOwnership() external {
        require(msg.sender == pendingOwner, "not pending owner");
        emit OwnershipTransferred(owner, pendingOwner);
        owner = pendingOwner;
        pendingOwner = address(0);
    }

    /* ── Router-only: credit fees ──────────────────────────────────── */

    function credit(address token, address account, uint256 amount) external payable onlyRouter {
        if (token == address(0)) require(msg.value == amount, "bad value");
        else require(msg.value == 0, "value");
        feeBalance[token][account] += amount;
        emit FeesCredited(token, account, amount);
    }

    /* ── Anyone: claim own fees ────────────────────────────────────── */

    function claimFees(address token) external {
        uint256 amt = feeBalance[token][msg.sender];
        require(amt > 0, "nothing");
        feeBalance[token][msg.sender] = 0;

        if (token == address(0)) {
            (bool ok,) = msg.sender.call{value: amt}("");
            require(ok, "send failed");
        } else {
            token.safeTransfer(msg.sender, amt);
        }

        emit FeesClaimed(token, msg.sender, amt);
    }

    receive() external payable {}
}
