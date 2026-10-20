// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

interface IPayerV2 { function pay(address token, address to, uint256 amount) external; }
interface IMintableV2 { function mint(address to, uint256 amount) external; function transfer(address, uint256) external returns (bool); }

/// @dev AchRouteExecutorV2 test adapter. Payload: abi.encode(uint256 rate, uint8 mode, bytes reentry).
///      Takes the input through the executor's pay (to a sink) and mints rate/10000 of it as output to the executor;
///      the native output mode sends that much native instead (Arc USDC's ERC20 view follows the native balance).
///      Modes: 0 ok, 1 revert, 2 pay half, 3 pay more than the step, 4 pay another token, 5 no output,
///      6 pay twice (half + half), 7 native output, 8 pay to the executor's other caller (a stranger).
contract MockRouteAdapterV2 {
    address public immutable executor;
    address public immutable nativeAlias;
    uint256 public executions;
    address constant SINK = address(0xdead);

    constructor(address executor_, address nativeAlias_) {
        executor = executor_;
        nativeAlias = nativeAlias_;
    }

    function swap(address tokenIn, address tokenOut, uint256 amount, bytes calldata data) external {
        require(msg.sender == executor, "executor");
        (uint256 rate, uint8 mode, bytes memory reentry) = abi.decode(data, (uint256, uint8, bytes));
        require(mode != 1, "mock failure");
        if (reentry.length != 0) {
            (bool ok,) = executor.call(reentry);
            require(!ok, "reentry succeeded");
        }
        executions++;
        if (mode == 2) IPayerV2(executor).pay(tokenIn, SINK, amount / 2);
        else if (mode == 3) IPayerV2(executor).pay(tokenIn, SINK, amount + 1);
        else if (mode == 4) IPayerV2(executor).pay(tokenOut, SINK, amount);
        else if (mode == 6) { IPayerV2(executor).pay(tokenIn, SINK, amount / 2); IPayerV2(executor).pay(tokenIn, SINK, amount - amount / 2); }
        else IPayerV2(executor).pay(tokenIn, SINK, amount);
        uint256 out = amount * rate / 10000;
        if (mode == 5) return;
        if (mode == 7) {
            (bool ok,) = executor.call{value: out * 1e12}("");
            require(ok, "send");
        } else {
            IMintableV2(tokenOut).mint(executor, out);
        }
    }

    receive() external payable {}
}

/// @dev Calls the executor's pay from outside any step.
contract MockStrangerPayer {
    function steal(address executor, address token, uint256 amount) external {
        IPayerV2(executor).pay(token, address(this), amount);
    }
}

/// @dev ARGUS-like token: a transfer to a marked pair takes a 1% tax on top of the amount, but only out of what the
///      sender holds beyond the amount (none when it holds exactly the amount).
contract MockSurplusTaxToken {
    string public constant name = "Surplus tax";
    string public constant symbol = "STAX";
    uint8 public constant decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public pair;
    address public constant TAX = address(0x7a7);

    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function setPair(address p, bool v) external { pair[p] = v; }
    function approve(address spender, uint256 amount) external returns (bool) { allowance[msg.sender][spender] = amount; return true; }
    function transfer(address to, uint256 amount) external returns (bool) { _move(msg.sender, to, amount); return true; }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(allowance[from][msg.sender] >= amount, "allowance");
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }
    function _move(address from, address to, uint256 amount) private {
        require(balanceOf[from] >= amount, "balance");
        uint256 tax = pair[to] ? amount / 100 : 0;
        uint256 spare = balanceOf[from] - amount;
        if (tax > spare) tax = spare;
        balanceOf[from] -= amount + tax;
        balanceOf[TAX] += tax;
        balanceOf[to] += amount;
    }
}

/// @dev A "pool" for the surplus-tax test: takes the input through pay into itself (a marked pair) and mints output.
contract MockPairPayingAdapterV2 {
    address public immutable executor;
    address public immutable pairAddress;
    constructor(address executor_, address pair_) { executor = executor_; pairAddress = pair_; }
    function swap(address tokenIn, address tokenOut, uint256 amount, bytes calldata) external {
        require(msg.sender == executor, "executor");
        IPayerV2(executor).pay(tokenIn, pairAddress, amount);
        IMintableV2(tokenOut).mint(executor, amount);
    }
}
