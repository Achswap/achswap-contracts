// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Honest generic router mock: pulls `tokenIn` via transferFrom, pays
///         `tokenOut` at a fixed rate. Used to prove the happy path.
contract MockHonestTarget {
    using SafeERC20 for IERC20;

    uint256 public rateBps = 20000; // 2x

    function setRateBps(uint256 r) external {
        rateBps = r;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, address recipient, uint256 minOut)
        external
        payable
        returns (uint256 out)
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        out = (amountIn * rateBps) / 10000;
        require(out >= minOut, "min");
        IERC20(tokenOut).safeTransfer(recipient, out);
    }

    /// @notice Native-in variant: expects msg.value, pays ERC20 out.
    function swapNative(address tokenOut, address recipient, uint256 minOut)
        external
        payable
        returns (uint256 out)
    {
        require(msg.value > 0, "no value");
        out = (msg.value * rateBps) / 10000;
        require(out >= minOut, "min");
        IERC20(tokenOut).safeTransfer(recipient, out);
    }

    /// @notice ERC20-in, native-out variant.
    function swapToNative(address tokenIn, uint256 amountIn, address recipient, uint256 minOut)
        external
        returns (uint256 out)
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        out = (amountIn * rateBps) / 10000;
        require(out >= minOut, "min");
        (bool ok,) = recipient.call{value: out}("");
        require(ok, "send");
    }
}

/// @notice Tries to drain more than approved / reenter / hit other users.
contract MockMaliciousTarget {
    using SafeERC20 for IERC20;

    enum Attack {
        None,
        DrainExtra,
        Reenter,
        CallbackIntoExecutor,
        SendToAttacker
    }

    Attack public mode;
    address public attacker;
    address public executor;

    constructor(address _attacker) {
        attacker = _attacker;
    }

    function setExecutor(address e) external {
        executor = e;
    }

    function setMode(uint8 m) external {
        mode = Attack(m);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, address recipient, uint256 minOut)
        external
        payable
        returns (uint256)
    {
        if (mode == Attack.DrainExtra) {
            // Try to pull 10x the authorized amount (must fail: only amountIn approved).
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
            // Second pull must revert (no allowance left).
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn * 9);
            return 0;
        } else if (mode == Attack.Reenter) {
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
            // Try to reenter the executor with the same signature (must fail).
            (bool ok,) = executor.call(abi.encodeWithSignature("pause()"));
            // pause() is onlyOwner; this must fail. Continue honestly otherwise.
            ok;
            uint256 out = amountIn * 2;
            require(out >= minOut, "min");
            IERC20(tokenOut).safeTransfer(recipient, out);
            return out;
        } else if (mode == Attack.CallbackIntoExecutor) {
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
            // Attempt to call rescueTokens on the executor (onlyOwner; must fail).
            (bool ok,) = executor.call(
                abi.encodeWithSignature("rescueTokens(address,uint256)", tokenOut, 1)
            );
            require(!ok, "executor allowed attacker admin");
            uint256 out = amountIn * 2;
            IERC20(tokenOut).safeTransfer(recipient, out);
            return out;
        } else {
            // SendToAttacker: ignore the signed recipient, pay the attacker.
            // The executor must still revert on minAmountOut for the real recipient.
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
            uint256 out = amountIn * 2;
            IERC20(tokenOut).safeTransfer(attacker, out);
            return out;
        }
    }
}

/// @notice Always reverts (tests that failed calls strand nothing).
contract MockFailingTarget {
    function swap() external pure {
        revert("router boom");
    }
}

/// @notice Returns garbage instead of reverting; executor must ignore returndata
///         and rely on balance deltas + success flag.
contract MockGarbageReturnTarget {
    function swap(address tokenIn, uint256 amountIn) external {
        // Consume input but send no output and return no meaningful data.
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
    }
}

/// @notice Helper that pulls tokens when approved (models routers where the
///         approval target differs from the execution target).
contract MockPullHelper {
    function pull(address token, address from, address to, uint256 amount) external {
        IERC20(token).transferFrom(from, to, amount);
    }
}

/// @notice Target that pulls input via a separate approved helper, proving the
///         spender != target model works when both are whitelisted.
contract MockSeparateSpenderTarget {
    using SafeERC20 for IERC20;

    address public immutable helper;
    uint256 public rateBps = 20000;

    constructor(address _helper) {
        helper = _helper;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, address recipient, uint256 minOut)
        external
        returns (uint256 out)
    {
        MockPullHelper(helper).pull(tokenIn, msg.sender, address(this), amountIn);
        out = (amountIn * rateBps) / 10000;
        require(out >= minOut, "min");
        IERC20(tokenOut).safeTransfer(recipient, out);
    }
}

/// @notice Malicious ERC20 that attempts reentrancy on transfer.
contract MockReentrantERC20 {
    string public name = "Evil";
    string public symbol = "EVIL";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address public executor;
    bytes public reenterCalldata;
    bool public armed;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function arm(address _executor, bytes calldata _calldata) external {
        executor = _executor;
        reenterCalldata = _calldata;
        armed = true;
    }

    function disarm() external {
        armed = false;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "allow");
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        // Callback AFTER state change (like ERC777 tokensToSend/Received hook).
        if (armed) {
            (bool ok,) = executor.call(reenterCalldata);
            // Reentrancy must fail; if it somehow succeeded the test should know.
            require(!ok, "reentry succeeded");
        }
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount, "bal");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}
