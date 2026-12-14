// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IWETH9} from "../../src/interfaces/IWETH9.sol";
import {IPermit2WitnessBase} from "../../src/interfaces/IPermit2WitnessBase.sol";
import {IRouteExecutorPayerBase} from "../../src/adapters/RouteAdapterBase.sol";

contract MockERC20 is IERC20 {
    string public name;
    string public symbol;
    uint8 public immutable decimals;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        name = name_;
        symbol = symbol_;
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function burn(address from, uint256 amount) external {
        balanceOf[from] -= amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "allowance");
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal virtual {
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

contract MockWETH9 is IWETH9, IERC20 {
    string public constant name = "Wrapped Ether";
    string public constant symbol = "WETH";
    uint8 public constant decimals = 18;

    mapping(address => uint256) public override(IERC20, IWETH9) balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Deposit(address indexed dst, uint256 wad);
    event Withdrawal(address indexed src, uint256 wad);

    function totalSupply() external view returns (uint256) {
        return address(this).balance;
    }

    function deposit() public payable override {
        balanceOf[msg.sender] += msg.value;
        emit Deposit(msg.sender, msg.value);
        emit Transfer(address(0), msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external override {
        require(balanceOf[msg.sender] >= wad, "weth balance");
        balanceOf[msg.sender] -= wad;
        emit Withdrawal(msg.sender, wad);
        emit Transfer(msg.sender, address(0), wad);
        (bool ok,) = msg.sender.call{value: wad}("");
        require(ok, "eth send");
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        return transferFrom(msg.sender, to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public returns (bool) {
        require(balanceOf[from] >= amount, "weth balance");
        if (from != msg.sender && allowance[from][msg.sender] != type(uint256).max) {
            require(allowance[from][msg.sender] >= amount, "weth allowance");
            allowance[from][msg.sender] -= amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }

    receive() external payable {
        deposit();
    }
}

/// @dev Fee-on-transfer ERC20: deducts `taxBps` on every transfer, delivering `amount - tax` to `to`.
contract MockFeeOnTransferToken is MockERC20 {
    uint256 public taxBps;
    address public constant TREASURY = address(0xFEE1);

    constructor(uint256 taxBps_) MockERC20("Fee Token", "FEE", 18) {
        taxBps = taxBps_;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        require(balanceOf[from] >= amount, "balance");
        uint256 tax = (amount * taxBps) / 10000;
        balanceOf[from] -= amount;
        balanceOf[TREASURY] += tax;
        balanceOf[to] += amount - tax;
        emit Transfer(from, TREASURY, tax);
        emit Transfer(from, to, amount - tax);
    }
}

/// @dev ARGUS-like surplus-tax token: sending to a marked pair takes an extra 1% out of sender's spare balance
///      beyond `amount`, and 0 extra when sender holds exact `amount`.
contract MockSurplusTaxToken is MockERC20 {
    mapping(address => bool) public pair;
    address public constant TAX_SINK = address(0x7A7);

    constructor() MockERC20("Surplus Tax", "STAX", 18) {}

    function setPair(address p, bool v) external {
        pair[p] = v;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        require(balanceOf[from] >= amount, "balance");
        uint256 tax = pair[to] ? amount / 100 : 0;
        uint256 spare = balanceOf[from] - amount;
        if (tax > spare) tax = spare;
        balanceOf[from] -= amount + tax;
        balanceOf[TAX_SINK] += tax;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/// @dev Rebasing token that can slash or inflate balances (simulates negative rebase).
contract MockRebasingToken is MockERC20 {
    uint256 public slashOnTransfer;

    constructor() MockERC20("Rebase", "RBS", 18) {}

    function setSlashOnTransfer(uint256 slash) external {
        slashOnTransfer = slash;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        super._transfer(from, to, amount);
        if (slashOnTransfer != 0 && balanceOf[to] >= slashOnTransfer) {
            balanceOf[to] -= slashOnTransfer;
            totalSupply -= slashOnTransfer;
        }
    }
}

/// @dev Contract recipient with no receive()/fallback() — reverts on native ETH transfers, accepts ERC20/WETH.
contract MockEthRejectingContract {
    uint256 public marker = 1;
}

/// @dev Contract whose receive() tries to reenter the target with custom calldata.
contract MockReenteringTarget {
    address public target;
    bytes public reentryData;
    bool public attempted;
    bool public reentrySucceeded;

    function configure(address target_, bytes calldata data_) external {
        target = target_;
        reentryData = data_;
        attempted = false;
        reentrySucceeded = false;
    }

    receive() external payable {
        if (target != address(0) && !attempted) {
            attempted = true;
            (bool ok,) = target.call(reentryData);
            reentrySucceeded = ok;
        }
    }
}

/// @dev Canonical EIP-712 Permit2 SignatureTransfer mock with real ecrecover and unordered nonce bitmap.
contract MockPermit2Witness is IPermit2WitnessBase {
    using SafeERC20 for IERC20;

    bytes32 private constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("Permit2");
    bytes32 private constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    string private constant PERMIT_WITNESS_STUB =
        "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,";

    uint256 private constant SECP256K1_HALF_N =
        0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

    mapping(address => mapping(uint256 => uint256)) public nonceBitmap;

    error SignatureExpired();
    error InvalidNonce();
    error InvalidAmount();
    error InvalidSigner();
    error InvalidSignatureLength();
    error InvalidSignatureS();

    function DOMAIN_SEPARATOR() public view override returns (bytes32) {
        return keccak256(abi.encode(EIP712_DOMAIN_TYPEHASH, NAME_HASH, block.chainid, address(this)));
    }

    function invalidateUnorderedNonces(uint256 wordPos, uint256 mask) external {
        nonceBitmap[msg.sender][wordPos] |= mask;
    }

    function permitWitnessTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external override {
        if (block.timestamp > permit.deadline) revert SignatureExpired();
        if (transferDetails.requestedAmount > permit.permitted.amount) revert InvalidAmount();

        _useUnorderedNonce(owner, permit.nonce);

        bytes32 typeHash = keccak256(abi.encodePacked(PERMIT_WITNESS_STUB, witnessTypeString));
        bytes32 tokenPermissionsHash =
            keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted.token, permit.permitted.amount));
        bytes32 structHash = keccak256(
            abi.encode(typeHash, tokenPermissionsHash, msg.sender, permit.nonce, permit.deadline, witness)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));

        if (_recover(digest, signature) != owner) revert InvalidSigner();
        IERC20(permit.permitted.token).safeTransferFrom(owner, transferDetails.to, transferDetails.requestedAmount);
    }

    function _useUnorderedNonce(address from, uint256 nonce) private {
        uint256 wordPos = nonce >> 8;
        uint256 bit = 1 << (nonce & 0xff);
        uint256 flipped = nonceBitmap[from][wordPos] ^= bit;
        if ((flipped & bit) == 0) revert InvalidNonce();
    }

    function _recover(bytes32 digest, bytes calldata signature) private pure returns (address) {
        if (signature.length != 65) revert InvalidSignatureLength();
        bytes32 r = bytes32(signature[0:32]);
        bytes32 s = bytes32(signature[32:64]);
        uint8 v = uint8(signature[64]);
        if (uint256(s) > SECP256K1_HALF_N) revert InvalidSignatureS();
        address recovered = ecrecover(digest, v, r, s);
        if (recovered == address(0)) revert InvalidSigner();
        return recovered;
    }
}

/// @dev Calls executor.pay() from outside an active step.
contract MockStrangerPayer {
    function steal(address executor, address token, uint256 amount) external {
        IRouteExecutorPayerBase(executor).pay(token, address(this), amount);
    }
}

/// @dev Configurable mock adapter for testing AchRouteExecutorBase step/accounting/reentrancy invariants.
contract MockStepAdapter {
    address public immutable executor;
    address public constant SINK = address(0xDEAD);

    constructor(address executor_) {
        executor = executor_;
    }

    // Modes:
    // 0 = normal (pays exact amountIn to SINK, mints amountIn * rate / 10000 of tokenOut to executor)
    // 1 = revert
    // 2 = pay half
    // 3 = pay amount + 1
    // 4 = pay wrong token (tokenOut)
    // 5 = no output
    // 6 = pay in two halves
    // 7 = pay zero amount
    // 8 = reenter executor
    // 9 = pay to marked pair (for ARGUS surplus tax test; pairAddress encoded in reentry bytes)
    function swap(address tokenIn, address tokenOut, uint256 amountIn, bytes calldata data) external {
        require(msg.sender == executor, "not executor");
        (uint256 rate, uint8 mode, bytes memory extra) = abi.decode(data, (uint256, uint8, bytes));
        require(mode != 1, "mock adapter revert");
        if (mode == 8) {
            (bool ok,) = executor.call(extra);
            require(!ok, "reentry should fail");
        }
        if (mode == 2) {
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn / 2);
        } else if (mode == 3) {
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn + 1);
        } else if (mode == 4) {
            IRouteExecutorPayerBase(executor).pay(tokenOut, SINK, amountIn);
        } else if (mode == 6) {
            uint256 half = amountIn / 2;
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, half);
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn - half);
        } else if (mode == 7) {
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, 0);
        } else if (mode == 9) {
            address pairAddr = abi.decode(extra, (address));
            IRouteExecutorPayerBase(executor).pay(tokenIn, pairAddr, amountIn);
        } else {
            IRouteExecutorPayerBase(executor).pay(tokenIn, SINK, amountIn);
        }
        if (mode == 5) return;
        uint256 out = (amountIn * rate) / 10000;
        MockERC20(tokenOut).mint(executor, out);
    }
}

/// @dev Target emitting a 500 KB revert bomb to prove bounded returndata truncation in AchSponsoredExecutorBase.
contract MockRevertBombTarget {
    fallback() external payable {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0xdeadbeef)
            revert(ptr, 500000)
        }
    }
}

/// @dev Target delivering ERC-20 output while also sending stray ETH back to caller (AchSponsoredExecutorBase).
contract MockStrayEthTarget {
    function deliverWithStrayEth(address tokenIn, address tokenOut, address recipient, uint256 amountIn, uint256 outAmt, uint256 strayEth)
        external
    {
        IERC20(tokenIn).transferFrom(msg.sender, address(0xDEAD), amountIn);
        MockERC20(tokenOut).mint(recipient, outAmt);
        (bool ok,) = msg.sender.call{value: strayEth}("");
        require(ok, "stray eth");
    }

    receive() external payable {}
}

/// @dev Owner contract whose receive() attempts to reenter AchSponsoredExecutorBase.rescueETH().
contract MockReentrantRescueOwner {
    address public sponsored;
    bool public reentryAttempted;
    bool public reentrySucceeded;

    function setSponsored(address s) external {
        sponsored = s;
    }

    function callRescueETH() external {
        (bool ok,) = sponsored.call(abi.encodeWithSignature("rescueETH()"));
        require(ok, "rescueETH failed");
    }

    function callRescueTokens(address token, uint256 amount) external {
        (bool ok,) = sponsored.call(abi.encodeWithSignature("rescueTokens(address,uint256)", token, amount));
        require(ok, "rescueTokens failed");
    }

    function callAcceptOwnership() external {
        (bool ok,) = sponsored.call(abi.encodeWithSignature("acceptOwnership()"));
        require(ok, "accept failed");
    }

    receive() external payable {
        if (sponsored != address(0) && !reentryAttempted) {
            reentryAttempted = true;
            (bool ok,) = sponsored.call(abi.encodeWithSignature("rescueETH()"));
            reentrySucceeded = ok;
        }
    }
}

/// @dev ERC20 token attempting to reenter rescueTokens() during transfer().
contract MockReentrantRescueToken is MockERC20 {
    address public target;
    bool public reentryAttempted;
    bool public reentrySucceeded;

    constructor() MockERC20("Reent", "RNT", 18) {}

    function setTarget(address t) external {
        target = t;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        super._transfer(from, to, amount);
        if (target != address(0) && !reentryAttempted) {
            reentryAttempted = true;
            (bool ok,) = target.call(abi.encodeWithSignature("rescueTokens(address,uint256)", address(this), 1));
            reentrySucceeded = ok;
        }
    }
}
