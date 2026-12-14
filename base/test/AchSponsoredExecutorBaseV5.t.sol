// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AchRouteExecutorBase} from "../src/AchRouteExecutorBase.sol";
import {AchSponsoredExecutorBaseV5} from "../src/AchSponsoredExecutorBaseV5.sol";
import {IPermit2WitnessBase} from "../src/interfaces/IPermit2WitnessBase.sol";
import {AchV2PairAdapterBase} from "../src/adapters/AchV2PairAdapterBase.sol";
import {
    MockERC20,
    MockWETH9,
    MockFeeOnTransferToken,
    MockReenteringTarget,
    MockStepAdapter,
    MockRevertBombTarget,
    MockStrayEthTarget,
    MockReentrantRescueOwner,
    MockReentrantRescueToken
} from "./mocks/BaseTestMocks.sol";
import {MockV2Factory, MockV2Pair} from "./mocks/DexMocks.sol";

/// @notice ERC20 supporting BOTH EIP-2612 (v,r,s) AND FiatTokenV2.2 `permit(..., bytes signature)` (EIP-1271).
contract MockFiatTokenV2Base is ERC20Permit {
    bytes32 private constant _PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    uint8 private immutable _dec;

    constructor(string memory name_, string memory symbol_, uint8 dec_) ERC20(name_, symbol_) ERC20Permit(name_) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, bytes calldata signature)
        external
    {
        require(block.timestamp <= deadline, "FiatTokenV2: permit is expired");
        bytes32 structHash = keccak256(abi.encode(_PERMIT_TYPEHASH, owner, spender, value, _useNonce(owner), deadline));
        bytes32 digest = _hashTypedDataV4(structHash);
        if (owner.code.length > 0) {
            (bool ok, bytes memory ret) =
                owner.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", digest, signature));
            require(ok && ret.length >= 32 && abi.decode(ret, (bytes4)) == bytes4(0x1626ba7e), "Invalid 1271 sig");
        } else {
            require(signature.length == 65, "bad len");
            bytes32 r;
            bytes32 s;
            uint8 v;
            assembly {
                r := calldataload(signature.offset)
                s := calldataload(add(signature.offset, 0x20))
                v := byte(0, calldataload(add(signature.offset, 0x40)))
            }
            address recovered = ecrecover(digest, v, r, s);
            require(recovered != address(0) && recovered == owner, "Invalid EOA sig");
        }
        _approve(owner, spender, value);
    }
}

/// @notice Pure OZ ERC20Permit WITHOUT `permit(..., bytes)` overload (tests EIP-7702 EOA fallback).
contract MockPureERC20PermitBase is ERC20Permit {
    constructor() ERC20("PurePermit", "PPRM") ERC20Permit("PurePermit") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Permit2 SignatureTransfer mock supporting BOTH EOA ecrecover and EIP-1271 contract wallets.
contract MockPermit2Witness1271Base is IPermit2WitnessBase {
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
    error InvalidContractSignature();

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

        if (owner.code.length > 0) {
            (bool ok, bytes memory ret) =
                owner.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", digest, signature));
            if (!ok || ret.length < 32 || abi.decode(ret, (bytes4)) != bytes4(0x1626ba7e)) {
                // Allow EIP-7702 EOAs with code that sign with their own EOA key
                if (_tryRecover(digest, signature) != owner) revert InvalidContractSignature();
            }
        } else {
            if (_recover(digest, signature) != owner) revert InvalidSigner();
        }
        IERC20(permit.permitted.token).safeTransferFrom(owner, transferDetails.to, transferDetails.requestedAmount);
    }

    function _useUnorderedNonce(address from, uint256 nonce) private {
        uint256 wordPos = nonce >> 8;
        uint256 bit = 1 << (nonce & 0xff);
        uint256 flipped = nonceBitmap[from][wordPos] ^= bit;
        if ((flipped & bit) == 0) revert InvalidNonce();
    }

    function _tryRecover(bytes32 digest, bytes calldata signature) private pure returns (address) {
        if (signature.length != 65) return address(0);
        bytes32 r = bytes32(signature[0:32]);
        bytes32 s = bytes32(signature[32:64]);
        uint8 v = uint8(signature[64]);
        if (uint256(s) > SECP256K1_HALF_N) return address(0);
        return ecrecover(digest, v, r, s);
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

/// @notice Malicious ERC20 whose `permit()` attempts to reenter `execute()`.
contract MockReentrantPermitTokenBase is MockFiatTokenV2Base {
    AchSponsoredExecutorBaseV5 public targetExec;
    bool public attackArmed;

    constructor() MockFiatTokenV2Base("Reenter", "REENT", 18) {}

    function arm(AchSponsoredExecutorBaseV5 exec_) external {
        targetExec = exec_;
        attackArmed = true;
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        public
        override
    {
        if (attackArmed) {
            attackArmed = false;
            AchSponsoredExecutorBaseV5.Order memory emptyOrder;
            targetExec.execute(emptyOrder, "");
        }
        super.permit(owner, spender, value, deadline, v, r, s);
    }
}

/// @notice Honest target supporting ERC20->ERC20, partial fill, and ERC20->Native ETH (direct or via executor).
contract MockHonestTargetV5Base {
    using SafeERC20 for IERC20;

    uint256 public rateBps = 20000; // 2x

    function setRateBps(uint256 r) external {
        rateBps = r;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, address recipient, uint256 minOut)
        external
        returns (uint256 out)
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        out = (amountIn * rateBps) / 10000;
        require(out >= minOut, "min");
        IERC20(tokenOut).safeTransfer(recipient, out);
    }

    function partialSwap(address tokenIn, address tokenOut, uint256 spendAmount, address recipient, uint256 outAmount)
        external
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), spendAmount);
        IERC20(tokenOut).safeTransfer(recipient, outAmount);
    }

    function swapToNative(address tokenIn, uint256 amountIn, address recipient, uint256 ethOut) external {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        (bool ok,) = recipient.call{value: ethOut}("");
        require(ok, "eth send failed");
    }

    /// @notice Pays ETH without pulling input (used to test spender == address(0) & full input refund).
    function payWithoutPull(address recipient, uint256 ethOut) external {
        (bool ok,) = recipient.call{value: ethOut}("");
        require(ok, "eth send failed");
    }

    receive() external payable {}
}

/// @notice Accepting EIP-1271 smart contract wallet mock (verifies signature against an authorized signer).
contract MockAccepting1271WalletBase {
    address public immutable signer;

    constructor(address signer_) {
        signer = signer_;
    }

    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        if (sig.length != 65) return bytes4(0xffffffff);
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (ecrecover(hash, v, r, s) == signer) {
            return bytes4(0x1626ba7e);
        }
        return bytes4(0xffffffff);
    }

    receive() external payable {}
}

/// @notice Rejecting EIP-1271 wallet mock (verifies non-canonical 65-byte contract sig reverts `PermitFailed()`).
contract MockRejecting1271WalletBase {
    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        return bytes4(0xffffffff);
    }
}

/// @notice Dummy delegate bytecode used with `vm.etch` to simulate an EIP-7702 delegated EOA.
contract MockEip7702DelegateBase {
    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        return bytes4(0xffffffff);
    }
}

contract AchSponsoredExecutorBaseV5Test is Test {
    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    uint256 internal constant SECP256K1_HALF_N =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    uint256 internal userPk = 0xA11CE;
    uint256 internal scwSignerPk = 0x5C01;
    uint256 internal attackerPk = 0xBAD01;
    address internal user;
    address internal scwSigner;
    address internal attacker;
    address internal safe = makeAddr("safe");
    address internal operator = makeAddr("operator");
    address internal relayer = makeAddr("relayer");
    address internal stranger = makeAddr("stranger");

    MockWETH9 internal weth;
    MockPermit2Witness1271Base internal permit2;
    AchRouteExecutorBase internal routeExecutor;
    AchSponsoredExecutorBaseV5 internal exec;
    MockStepAdapter internal stepAdapter;
    AchV2PairAdapterBase internal v2Adapter;
    MockV2Factory internal v2Factory;

    MockFiatTokenV2Base internal usdc;
    MockFiatTokenV2Base internal eurc;
    MockFiatTokenV2Base internal cbBtc;
    MockERC20 internal tokenOut;
    MockHonestTargetV5Base internal honest;
    uint256 internal nonceSeq;

    event OperatorUpdated(address indexed previousOperator, address indexed newOperator);
    event Paused(address account);
    event Unpaused(address account);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event NativeRescued(address indexed to, uint256 amount);
    event SponsoredExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 netOut,
        address recipient,
        address target,
        uint256 nonce
    );

    function setUp() public {
        user = vm.addr(userPk);
        scwSigner = vm.addr(scwSignerPk);
        attacker = vm.addr(attackerPk);

        weth = new MockWETH9();
        permit2 = new MockPermit2Witness1271Base();
        routeExecutor = new AchRouteExecutorBase(safe, operator, safe, 0, address(weth), address(permit2));

        stepAdapter = new MockStepAdapter(address(routeExecutor));
        v2Factory = new MockV2Factory();
        address[] memory v2F = new address[](1);
        v2F[0] = address(v2Factory);
        uint32[] memory v2M = new uint32[](1);
        v2M[0] = 997;
        uint32[] memory v2D = new uint32[](1);
        v2D[0] = 1000;
        v2Adapter = new AchV2PairAdapterBase(address(routeExecutor), v2F, v2M, v2D);

        vm.startPrank(operator);
        routeExecutor.addInitialAdapter(1, address(stepAdapter));
        routeExecutor.addInitialAdapter(2, address(v2Adapter));
        routeExecutor.activate();
        vm.stopPrank();

        usdc = new MockFiatTokenV2Base("USD Coin", "USDC", 6);
        eurc = new MockFiatTokenV2Base("EURC", "EURC", 6);
        cbBtc = new MockFiatTokenV2Base("Coinbase Wrapped BTC", "cbBTC", 8);
        tokenOut = new MockERC20("Output", "OUT", 18);
        honest = new MockHonestTargetV5Base();

        tokenOut.mint(address(honest), 10_000_000e18);
        vm.deal(address(honest), 100 ether);

        address[] memory inputs = new address[](3);
        inputs[0] = address(usdc);
        inputs[1] = address(eurc);
        inputs[2] = address(cbBtc);

        address[] memory targets = new address[](2);
        targets[0] = address(honest);
        targets[1] = address(routeExecutor);

        address[] memory spenders = new address[](2);
        spenders[0] = address(honest);
        spenders[1] = address(routeExecutor);

        address[] memory relayers = new address[](1);
        relayers[0] = relayer;

        // Atomic 1-tx constructor deployment — zero bootstrap window!
        exec = new AchSponsoredExecutorBaseV5(
            address(permit2), safe, operator, inputs, targets, spenders, relayers
        );

        // Brand-new user wallet: ZERO ETH for gas, ZERO Permit2 approval!
        usdc.mint(user, 1_000_000e6);
        eurc.mint(user, 1_000_000e6);
        cbBtc.mint(user, 100e8);
        assertEq(user.balance, 0);
        assertEq(usdc.allowance(user, address(permit2)), 0);
    }

    function _nextNonce() internal returns (uint256) {
        return ++nonceSeq + (uint256(1) << 64);
    }

    function _makeOrder(uint256 amountIn) internal returns (AchSponsoredExecutorBaseV5.Order memory o) {
        o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: amountIn,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.swap.selector, address(usdc), address(tokenOut), amountIn, user, amountIn
            )
        });
    }

    function _signSwap(AchSponsoredExecutorBaseV5.Order memory o, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = exec.signingDigest(o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signPermit(
        ERC20Permit tok,
        address owner_,
        address spender_,
        uint256 value_,
        uint256 nonce_,
        uint256 deadline_,
        uint256 pk
    ) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner_, spender_, value_, nonce_, deadline_));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", tok.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _buildRouteSwapCalldata(
        address tIn,
        address tOut,
        address recipient,
        uint256 amtIn,
        uint256 minOut,
        bytes memory route
    ) internal view returns (bytes memory) {
        (,, uint64 ver) = routeExecutor.feeConfig();
        AchRouteExecutorBase.SwapRequest memory req = AchRouteExecutorBase.SwapRequest({
            tokenIn: tIn,
            tokenOut: tOut,
            recipient: recipient,
            amountIn: amtIn,
            minNetAmountOut: minOut,
            deadline: block.timestamp + 1 hours,
            feeConfigVersion: ver
        });
        AchRouteExecutorBase.PartnerFeeConfig memory partner =
            AchRouteExecutorBase.PartnerFeeConfig({recipient: address(0), bps: 0});
        return abi.encodeWithSelector(routeExecutor.execute.selector, req, partner, route);
    }

    function _assertClean() internal view {
        assertEq(usdc.balanceOf(address(exec)), 0);
        assertEq(eurc.balanceOf(address(exec)), 0);
        assertEq(cbBtc.balanceOf(address(exec)), 0);
        assertEq(tokenOut.balanceOf(address(exec)), 0);
        assertEq(usdc.allowance(address(exec), address(honest)), 0);
        assertEq(usdc.allowance(address(exec), address(routeExecutor)), 0);
        assertEq(address(exec).balance, 0);
    }

    /* ── 1. Constructor Validation & Atomic Governance Wiring ── */

    function test_ConstructorValidationAndAtomicWiring() public {
        address[] memory empty = new address[](0);
        address[] memory oneTok = new address[](1);
        oneTok[0] = address(usdc);
        address[] memory oneTgt = new address[](1);
        oneTgt[0] = address(honest);
        address[] memory oneRel = new address[](1);
        oneRel[0] = relayer;

        // Invalid owner
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new AchSponsoredExecutorBaseV5(address(permit2), address(0), operator, oneTok, oneTgt, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), address(permit2), operator, oneTok, oneTgt, oneTgt, oneRel);

        // Invalid operator (address(0) or permit2)
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, address(0), oneTok, oneTgt, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, address(permit2), oneTok, oneTgt, oneTgt, oneRel);

        // Invalid permit2 (zero or EOA)
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(0), safe, operator, oneTok, oneTgt, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(0xE0A1), safe, operator, oneTok, oneTgt, oneTgt, oneRel);

        // Empty required lists
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, empty, oneTgt, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, oneTok, empty, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, oneTok, oneTgt, oneTgt, empty);

        // EOA / zero / permit2 inside inputs, targets, spenders, relayers
        address[] memory badEoa = new address[](1);
        badEoa[0] = address(0xE0A2);
        vm.expectRevert(AchSponsoredExecutorBaseV5.TokenNotAllowed.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, badEoa, oneTgt, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.TargetNotAllowed.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, oneTok, badEoa, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.SpenderNotAllowed.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, oneTok, oneTgt, badEoa, oneRel);

        address[] memory badPerm = new address[](1);
        badPerm[0] = address(permit2);
        vm.expectRevert(AchSponsoredExecutorBaseV5.TokenNotAllowed.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, badPerm, oneTgt, oneTgt, oneRel);

        vm.expectRevert(AchSponsoredExecutorBaseV5.RelayerNotAllowed.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, oneTok, oneTgt, oneTgt, badPerm);

        address[] memory badZero = new address[](1);
        badZero[0] = address(0);
        vm.expectRevert(AchSponsoredExecutorBaseV5.RelayerNotAllowed.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, oneTok, oneTgt, oneTgt, badZero);

        // Duplicate entries rejected
        address[] memory dupTok = new address[](2);
        dupTok[0] = address(usdc);
        dupTok[1] = address(usdc);
        vm.expectRevert(AchSponsoredExecutorBaseV5.TokenNotAllowed.selector);
        new AchSponsoredExecutorBaseV5(address(permit2), safe, operator, dupTok, oneTgt, oneTgt, oneRel);

        // Deployed instance state check
        assertEq(exec.owner(), safe);
        assertEq(exec.operator(), operator);
        assertFalse(exec.paused());
        assertTrue(exec.relayerEnforcement());
        assertEq(address(exec.PERMIT2()), address(permit2));
        assertEq(exec.getInputTokens().length, 3);
        assertEq(exec.getExecutionTargets().length, 2);
        assertEq(exec.getApprovalTargets().length, 2);
        assertEq(exec.getRelayers().length, 1);
        assertTrue(exec.isInputToken(address(usdc)));
        assertTrue(exec.isInputToken(address(eurc)));
        assertTrue(exec.isInputToken(address(cbBtc)));
        assertTrue(exec.isExecutionTarget(address(honest)));
        assertTrue(exec.isApprovalTarget(address(honest)));
        assertTrue(exec.isRelayer(relayer));
    }

    function test_GovernanceHardening_Block0SafeOnlyAndOperatorContainment() public {
        // renounceOwnership disabled
        vm.prank(safe);
        vm.expectRevert(AchSponsoredExecutorBaseV5.OwnershipRequired.selector);
        exec.renounceOwnership();

        // Ownable2Step transfer
        address newSafe = makeAddr("newSafe");
        vm.prank(safe);
        exec.transferOwnership(newSafe);
        assertEq(exec.owner(), safe);
        vm.prank(newSafe);
        exec.acceptOwnership();
        assertEq(exec.owner(), newSafe);
        vm.prank(newSafe);
        exec.transferOwnership(safe);
        vm.prank(safe);
        exec.acceptOwnership();

        // Block-0 zero bootstrap window: operator CANNOT add, unpause, setOperator, setRelayerEnforcement, or rescue
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.addInputToken(address(tokenOut));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.addTarget(address(tokenOut));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.addApprovalTarget(address(tokenOut));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.addRelayer(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.setRelayerEnforcement(false);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.setOperator(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.rescueTokens(address(usdc), 1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.rescueETH();

        // Operator CAN emergency pause and remove allowlist entries
        vm.expectEmit(false, false, false, true);
        emit Paused(operator);
        exec.pause();
        assertTrue(exec.paused());

        // Operator CANNOT unpause
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        exec.unpause();

        exec.removeInputToken(address(cbBtc));
        assertFalse(exec.isInputToken(address(cbBtc)));
        exec.removeTarget(address(routeExecutor));
        assertFalse(exec.isExecutionTarget(address(routeExecutor)));
        exec.removeApprovalTarget(address(routeExecutor));
        assertFalse(exec.isApprovalTarget(address(routeExecutor)));
        exec.removeRelayer(relayer);
        assertFalse(exec.isRelayer(relayer));
        vm.stopPrank();

        // Stranger cannot pause or remove
        vm.startPrank(stranger);
        vm.expectRevert(AchSponsoredExecutorBaseV5.Unauthorized.selector);
        exec.pause();
        vm.expectRevert(AchSponsoredExecutorBaseV5.Unauthorized.selector);
        exec.removeInputToken(address(usdc));
        vm.stopPrank();

        // Only Safe owner can unpause and re-add
        vm.startPrank(safe);
        vm.expectEmit(false, false, false, true);
        emit Unpaused(safe);
        exec.unpause();
        assertFalse(exec.paused());
        exec.addInputToken(address(cbBtc));
        exec.addTarget(address(routeExecutor));
        exec.addApprovalTarget(address(routeExecutor));
        exec.addRelayer(relayer);

        // setOperator validation & rotation
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        exec.setOperator(address(exec));
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidDependency.selector);
        exec.setOperator(address(permit2));

        vm.expectEmit(true, true, false, false);
        emit OperatorUpdated(operator, address(0));
        exec.setOperator(address(0));
        assertEq(exec.operator(), address(0));
        vm.stopPrank();

        // Revoked operator can no longer pause
        vm.prank(operator);
        vm.expectRevert(AchSponsoredExecutorBaseV5.Unauthorized.selector);
        exec.pause();
    }

    function test_RescueGuardsAndSlot1Packing() public {
        // Slot 1 packing check: _pendingOwner (20B) | paused (1B) | relayerEnforcement (1B)
        vm.startPrank(safe);
        exec.transferOwnership(address(0x123456));
        exec.pause();
        exec.setRelayerEnforcement(false);
        vm.stopPrank();

        bytes32 slot1 = vm.load(address(exec), bytes32(uint256(1)));
        assertEq(address(uint160(uint256(slot1))), address(0x123456));
        assertEq((uint256(slot1) >> 160) & 1, 1);
        assertEq((uint256(slot1) >> 168) & 1, 0);

        vm.startPrank(safe);
        exec.unpause();
        exec.setRelayerEnforcement(true);

        // Rescue zero guards
        vm.expectRevert(AchSponsoredExecutorBaseV5.ZeroAddress.selector);
        exec.rescueTokens(address(0), 1);
        vm.expectRevert(AchSponsoredExecutorBaseV5.ZeroAmount.selector);
        exec.rescueTokens(address(usdc), 0);
        vm.expectRevert(AchSponsoredExecutorBaseV5.ZeroAmount.selector);
        exec.rescueETH();

        // Rescue happy paths
        usdc.mint(address(exec), 50e6);
        vm.expectEmit(true, true, false, true);
        emit TokensRescued(address(usdc), safe, 50e6);
        exec.rescueTokens(address(usdc), 50e6);
        assertEq(usdc.balanceOf(safe), 50e6);

        vm.deal(address(exec), 1 ether);
        uint256 safeEthBefore = safe.balance;
        vm.expectEmit(true, false, false, true);
        emit NativeRescued(safe, 1 ether);
        exec.rescueETH();
        assertEq(safe.balance - safeEthBefore, 1 ether);
        vm.stopPrank();

        // Rescue reentrancy guards
        MockReentrantRescueOwner reOwner = new MockReentrantRescueOwner();
        address[] memory oneTok = new address[](1);
        oneTok[0] = address(usdc);
        address[] memory oneTgt = new address[](1);
        oneTgt[0] = address(honest);
        address[] memory oneRel = new address[](1);
        oneRel[0] = relayer;
        AchSponsoredExecutorBaseV5 guarded = new AchSponsoredExecutorBaseV5(
            address(permit2), address(reOwner), operator, oneTok, oneTgt, oneTgt, oneRel
        );
        reOwner.setSponsored(address(guarded));
        vm.deal(address(guarded), 1 ether);
        reOwner.callRescueETH();
        assertTrue(reOwner.reentryAttempted());
        assertFalse(reOwner.reentrySucceeded());

        MockReentrantRescueToken reTok = new MockReentrantRescueToken();
        reTok.mint(address(guarded), 10e18);
        reTok.setTarget(address(guarded));
        reOwner.callRescueTokens(address(reTok), 5e18);
        assertTrue(reTok.reentryAttempted());
        assertFalse(reTok.reentrySucceeded());
    }

    /* ── 2. executeWithPermit Zero-Approval Happy Path ── */

    function test_ExecuteWithPermit_ZeroGas_ZeroStandingAllowance() public {
        uint256 amountIn = 500e6;
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline, userPk);

        assertEq(usdc.allowance(user, address(permit2)), 0, "must start with 0 allowance");

        uint256 userInBefore = usdc.balanceOf(user);
        vm.expectEmit(true, true, true, true, address(exec));
        emit SponsoredExecuted(user, address(usdc), address(tokenOut), amountIn, amountIn * 2, user, address(honest), o.nonce);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);

        assertEq(netOut, amountIn * 2);
        assertEq(tokenOut.balanceOf(user), amountIn * 2);
        assertEq(userInBefore - usdc.balanceOf(user), amountIn);
        assertEq(usdc.allowance(user, address(permit2)), 0, "allowance MUST return to 0 after swap");
        assertEq(usdc.nonces(user), 1, "ERC-20 permit nonce consumed");
        assertEq(user.balance, 0, "user spent 0 gas");
        _assertClean();
    }

    /* ── 3. Mempool Permit Front-Run DoS Immunity ── */

    function test_ExecuteWithPermit_FrontRunPermitStillSucceeds() public {
        uint256 amountIn = 250e6;
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline, userPk);

        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(permitSig, 32))
            s := mload(add(permitSig, 64))
            v := byte(0, mload(add(permitSig, 96)))
        }
        vm.prank(attacker);
        usdc.permit(user, address(permit2), o.amountIn, o.deadline, v, r, s);
        assertEq(usdc.allowance(user, address(permit2)), amountIn);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn * 2);
        assertEq(usdc.allowance(user, address(permit2)), 0, "allowance back to 0 after front-run recovery");
        _assertClean();
    }

    /* ── 4. Exact-Amount, Spender, Deadline, Signer, Nonce Permit Enforcement ── */

    function test_ExecuteWithPermit_RejectsUnlimitedOrMismatchedPermit() public {
        uint256 amountIn = 100e6;
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);

        // MaxUint256 permit rejected
        bytes memory maxPermitSig =
            _signPermit(usdc, user, address(permit2), type(uint256).max, usdc.nonces(user), o.deadline, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, maxPermitSig);

        // Wrong spender
        bytes memory badSpender =
            _signPermit(usdc, user, address(exec), o.amountIn, usdc.nonces(user), o.deadline, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badSpender);

        // Wrong deadline
        bytes memory badDeadline =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline + 1, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badDeadline);

        // Wrong signer
        bytes memory badSigner =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline, attackerPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badSigner);

        // Wrong nonce
        bytes memory badNonce =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user) + 1, o.deadline, userPk);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, badNonce);

        assertEq(usdc.allowance(user, address(permit2)), 0);
    }

    /* ── 5. Canonical Low-s / Valid-v / Non-Empty Permit Signature Checks ── */

    function test_ExecuteWithPermit_RejectsHighSMalleableInvalidVAndEmptySignatures() public {
        uint256 amountIn = 100e6;
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory goodSig =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, "");

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, new bytes(64));

        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(goodSig, 32))
            s := mload(add(goodSig, 64))
            v := byte(0, mload(add(goodSig, 96)))
        }
        bytes32 highS = bytes32(SECP256K1_N - uint256(s));
        assertGt(uint256(highS), SECP256K1_HALF_N);
        bytes memory malleable = abi.encodePacked(r, highS, uint8(v == 27 ? 28 : 27));
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, malleable);

        bytes memory badV = abi.encodePacked(r, s, uint8(v - 27));
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, badV);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, abi.encodePacked(bytes32(0), s, v));

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidPermitSignature.selector);
        exec.executeWithPermit(o, swapSig, abi.encodePacked(r, bytes32(0), v));
    }

    /* ── 6. EIP-1271 Contract Wallet & EIP-7702 EOA Fallback ── */

    function test_ContractWallet_EIP1271PermitBytesHappyPathAndRejection() public {
        // 1. Accepting EIP-1271 contract wallet succeeds end-to-end via `permit(..., bytes)`
        MockAccepting1271WalletBase scw = new MockAccepting1271WalletBase(scwSigner);
        uint256 amountIn = 300e6;
        usdc.mint(address(scw), amountIn);

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: address(scw),
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: amountIn * 2,
            recipient: address(scw),
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.swap.selector, address(usdc), address(tokenOut), amountIn, address(scw), amountIn
            )
        });

        bytes memory swapSig = _signSwap(o, scwSignerPk);
        bytes memory permitSig =
            _signPermit(usdc, address(scw), address(permit2), amountIn, usdc.nonces(address(scw)), o.deadline, scwSignerPk);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn * 2);
        assertEq(tokenOut.balanceOf(address(scw)), amountIn * 2);
        assertEq(usdc.allowance(address(scw), address(permit2)), 0);

        // 2. Rejecting EIP-1271 wallet with non-canonical 65-byte Safe-style sig reverts PermitFailed (not InvalidPermitSignature)
        MockRejecting1271WalletBase badScw = new MockRejecting1271WalletBase();
        usdc.mint(address(badScw), 100e6);
        AchSponsoredExecutorBaseV5.Order memory oBad = _makeOrder(100e6);
        oBad.user = address(badScw);
        oBad.recipient = address(badScw);
        bytes memory safeLikeSig = abi.encodePacked(bytes32(uint256(1)), bytes32(uint256(2)), uint8(1));

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(oBad, new bytes(65), safeLikeSig);
    }

    function test_EIP7702DelegatedEOA_FallbackToCanonicalVRSOnPureERC20Permit() public {
        // Pure OZ ERC20Permit has NO `permit(..., bytes)` overload
        MockPureERC20PermitBase pureTok = new MockPureERC20PermitBase();
        vm.prank(safe);
        exec.addInputToken(address(pureTok));

        uint256 eoa7702Pk = 0x7702;
        address eoa7702 = vm.addr(eoa7702Pk);
        MockEip7702DelegateBase delegateImpl = new MockEip7702DelegateBase();
        // Etch code onto the EOA address to simulate EIP-7702 delegation (code.length > 0)
        vm.etch(eoa7702, address(delegateImpl).code);
        assertGt(eoa7702.code.length, 0);

        uint256 amountIn = 125e18;
        pureTok.mint(eoa7702, amountIn);

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: eoa7702,
            tokenIn: address(pureTok),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: amountIn * 2,
            recipient: eoa7702,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.swap.selector, address(pureTok), address(tokenOut), amountIn, eoa7702, amountIn
            )
        });

        bytes memory swapSig = _signSwap(o, eoa7702Pk);
        bytes memory permitSig =
            _signPermit(pureTok, eoa7702, address(permit2), amountIn, pureTok.nonces(eoa7702), o.deadline, eoa7702Pk);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn * 2);
        assertEq(tokenOut.balanceOf(eoa7702), amountIn * 2);
        assertEq(pureTok.allowance(eoa7702, address(permit2)), 0);
    }

    /* ── 7. Backwards-Compatible 1-Sig execute() & Non-Payable Check ── */

    function test_Execute_1SigBackwardsCompatibleAndNonPayable() public {
        vm.prank(user);
        usdc.approve(address(permit2), type(uint256).max);

        uint256 amountIn = 75e6;
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);

        // Non-payable check: sending ETH to execute or executeWithPermit fails
        vm.deal(relayer, 1 ether);
        vm.prank(relayer);
        (bool payOk1,) =
            address(exec).call{value: 1}(abi.encodeWithSelector(exec.execute.selector, o, swapSig));
        assertFalse(payOk1);
        vm.prank(relayer);
        (bool payOk2,) = address(exec).call{value: 1}(
            abi.encodeWithSelector(exec.executeWithPermit.selector, o, swapSig, new bytes(65))
        );
        assertFalse(payOk2);

        vm.prank(relayer);
        uint256 netOut = exec.execute(o, swapSig);
        assertEq(netOut, amountIn * 2);
        _assertClean();
    }

    /* ── 8. Native ETH Output (Direct + Forwarded + MinOut + Stray ETH Refund) ── */

    function test_NativeEthOutput_DirectAndForwarded_AndMinOutRevert() public {
        // 1. Direct-to-recipient native ETH via MockHonestTargetV5Base
        uint256 amountIn = 1000e6;
        uint256 ethOut = 0.5 ether;
        AchSponsoredExecutorBaseV5.Order memory oDirect = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(0),
            minAmountOut: ethOut,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.swapToNative.selector, address(usdc), amountIn, user, ethOut
            )
        });
        bytes memory swapSig1 = _signSwap(oDirect, userPk);
        bytes memory permitSig1 =
            _signPermit(usdc, user, address(permit2), amountIn, usdc.nonces(user), oDirect.deadline, userPk);

        uint256 userEthBefore = user.balance;
        vm.prank(relayer);
        uint256 net1 = exec.executeWithPermit(oDirect, swapSig1, permitSig1);
        assertEq(net1, ethOut);
        assertEq(user.balance - userEthBefore, ethOut);
        assertEq(usdc.allowance(user, address(permit2)), 0);
        _assertClean();

        // 2. Forwarded-through-executor native ETH via real AchRouteExecutorBase + V2 pair
        address pair = v2Factory.createPair(address(eurc), address(weth), 997, 1000);
        eurc.mint(pair, 100_000e6);
        weth.deposit{value: 50 ether}();
        weth.transfer(pair, 50 ether);
        MockV2Pair(pair).syncReserves();

        uint256 eurcIn = 2000e6;
        bytes memory v2Compact = abi.encodePacked(address(v2Factory));
        bytes memory ethRoute = abi.encodePacked(
            uint8(3), uint8(0), uint8(1), uint128(eurcIn), uint8(1), uint16(2), address(weth), uint16(v2Compact.length), v2Compact
        );
        // Route delivers ETH to `address(exec)`, exercising executor's native forwarding to `order.recipient`
        bytes memory ethCallData =
            _buildRouteSwapCalldata(address(eurc), address(0), address(exec), eurcIn, 0.9 ether, ethRoute);
        AchSponsoredExecutorBaseV5.Order memory oFwd = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(eurc),
            amountIn: eurcIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(routeExecutor),
            spender: address(routeExecutor),
            tokenOut: address(0),
            minAmountOut: 0.9 ether,
            recipient: stranger,
            value: 0,
            callData: ethCallData
        });
        bytes memory swapSig2 = _signSwap(oFwd, userPk);
        bytes memory permitSig2 =
            _signPermit(eurc, user, address(permit2), eurcIn, eurc.nonces(user), oFwd.deadline, userPk);

        uint256 strangerEthBefore = stranger.balance;
        vm.prank(relayer);
        uint256 net2 = exec.executeWithPermit(oFwd, swapSig2, permitSig2);
        assertGt(net2, 0.9 ether);
        assertEq(stranger.balance - strangerEthBefore, net2);
        assertEq(eurc.allowance(user, address(permit2)), 0);
        _assertClean();

        // 3. MinimumOutputNotMet on native ETH output
        AchSponsoredExecutorBaseV5.Order memory oLow = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(0),
            minAmountOut: ethOut + 1,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.swapToNative.selector, address(usdc), amountIn, address(exec), ethOut
            )
        });
        bytes memory swapSig3 = _signSwap(oLow, userPk);
        bytes memory permitSig3 =
            _signPermit(usdc, user, address(permit2), amountIn, usdc.nonces(user), oLow.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.MinimumOutputNotMet.selector);
        exec.executeWithPermit(oLow, swapSig3, permitSig3);
        assertEq(usdc.allowance(user, address(permit2)), 0);
    }

    function test_StrayEthOnErc20OutputRefundedToUser() public {
        MockStrayEthTarget strayTarget = new MockStrayEthTarget();
        vm.deal(address(strayTarget), 1 ether);
        vm.startPrank(safe);
        exec.addTarget(address(strayTarget));
        exec.addApprovalTarget(address(strayTarget));
        vm.stopPrank();

        uint256 amountIn = 100e6;
        bytes memory callData = abi.encodeWithSelector(
            strayTarget.deliverWithStrayEth.selector,
            address(usdc),
            address(tokenOut),
            stranger,
            amountIn,
            250e18,
            0.25 ether
        );
        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(strayTarget),
            spender: address(strayTarget),
            tokenOut: address(tokenOut),
            minAmountOut: 250e18,
            recipient: stranger,
            value: 0,
            callData: callData
        });
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), amountIn, usdc.nonces(user), o.deadline, userPk);

        uint256 userEthBefore = user.balance;
        uint256 strangerOutBefore = tokenOut.balanceOf(stranger);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, 250e18);
        assertEq(tokenOut.balanceOf(stranger) - strangerOutBefore, 250e18);
        assertEq(user.balance - userEthBefore, 0.25 ether);
        _assertClean();
    }

    /* ── 9. Validation, Taxed Input, Replay, Reentrancy & Revert-Bomb Checks ── */

    function test_ValidationRejections() public {
        // Non-zero order.value rejected
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(100e6);
        o.value = 1;
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.BadValue.selector);
        exec.execute(o, "");

        // Zero amountIn / minAmountOut
        o = _makeOrder(100e6);
        o.amountIn = 0;
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.ZeroAmount.selector);
        exec.execute(o, "");

        o = _makeOrder(100e6);
        o.minAmountOut = 0;
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.ZeroAmount.selector);
        exec.execute(o, "");

        // Zero / invalid user
        o = _makeOrder(100e6);
        o.user = address(0);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.ZeroAddress.selector);
        exec.execute(o, "");

        o = _makeOrder(100e6);
        o.user = address(exec);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidUser.selector);
        exec.execute(o, "");

        o = _makeOrder(100e6);
        o.user = address(permit2);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidUser.selector);
        exec.execute(o, "");

        // Expired deadline
        o = _makeOrder(100e6);
        o.deadline = block.timestamp - 1;
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.DeadlineExpired.selector);
        exec.execute(o, "");

        // Invalid recipient (0, exec, permit2)
        o = _makeOrder(100e6);
        o.recipient = address(0);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidRecipient.selector);
        exec.execute(o, "");

        o = _makeOrder(100e6);
        o.recipient = address(exec);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidRecipient.selector);
        exec.execute(o, "");

        o = _makeOrder(100e6);
        o.recipient = address(permit2);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.InvalidRecipient.selector);
        exec.execute(o, "");

        // Disallowed input token
        o = _makeOrder(100e6);
        o.tokenIn = address(tokenOut);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.TokenNotAllowed.selector);
        exec.execute(o, "");

        // Same tokenIn == tokenOut
        o = _makeOrder(100e6);
        o.tokenOut = address(usdc);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.SameToken.selector);
        exec.execute(o, "");

        // Disallowed target
        o = _makeOrder(100e6);
        o.target = address(tokenOut);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.TargetNotAllowed.selector);
        exec.execute(o, "");

        // Disallowed spender
        o = _makeOrder(100e6);
        o.spender = address(tokenOut);
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.SpenderNotAllowed.selector);
        exec.execute(o, "");

        // Empty callData
        o = _makeOrder(100e6);
        o.callData = "";
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.EmptyCallData.selector);
        exec.execute(o, "");

        // Disallowed relayer
        o = _makeOrder(100e6);
        vm.prank(stranger);
        vm.expectRevert(AchSponsoredExecutorBaseV5.RelayerNotAllowed.selector);
        exec.execute(o, "");

        // Paused state
        vm.prank(operator);
        exec.pause();
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.EnforcedPause.selector);
        exec.execute(o, "");
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.EnforcedPause.selector);
        exec.executeWithPermit(o, "", new bytes(65));
        vm.prank(safe);
        exec.unpause();
    }

    function test_TaxedInputUnsupported() public {
        MockFeeOnTransferToken feeTok = new MockFeeOnTransferToken(100);
        feeTok.mint(user, 1000e18);
        vm.prank(user);
        feeTok.approve(address(permit2), type(uint256).max);
        vm.prank(safe);
        exec.addInputToken(address(feeTok));

        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(50e18);
        o.tokenIn = address(feeTok);
        bytes memory swapSig = _signSwap(o, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.TaxedInputUnsupported.selector);
        exec.execute(o, swapSig);
    }

    function test_ReentrancyViaPermitAndViaNativeRecipientBlocked() public {
        // 1. Malicious token attempting reentrancy inside permit()
        MockReentrantPermitTokenBase reent = new MockReentrantPermitTokenBase();
        reent.mint(user, 1000e18);
        vm.prank(safe);
        exec.addInputToken(address(reent));
        reent.arm(exec);

        AchSponsoredExecutorBaseV5.Order memory oR = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(reent),
            amountIn: 100e18,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: 1,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.swap.selector, address(reent), address(tokenOut), 100e18, user, 1
            )
        });
        bytes memory swapSigR = _signSwap(oR, userPk);
        bytes memory permitSigR =
            _signPermit(reent, user, address(permit2), oR.amountIn, reent.nonces(user), oR.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(oR, swapSigR, permitSigR);

        // 2. Reentrancy from native ETH recipient's receive()
        MockReenteringTarget reentRecip = new MockReenteringTarget();
        uint256 amt = 500e6;
        AchSponsoredExecutorBaseV5.Order memory oEth = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amt,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(0),
            minAmountOut: 0.2 ether,
            recipient: address(reentRecip),
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.swapToNative.selector, address(usdc), amt, address(exec), 0.2 ether
            )
        });
        bytes memory swapSigE = _signSwap(oEth, userPk);
        bytes memory permitSigE =
            _signPermit(usdc, user, address(permit2), amt, usdc.nonces(user), oEth.deadline, userPk);

        reentRecip.configure(
            address(exec),
            abi.encodeWithSelector(exec.execute.selector, oEth, swapSigE)
        );
        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(oEth, swapSigE, permitSigE);
        assertEq(netOut, 0.2 ether);
        assertTrue(reentRecip.attempted());
        assertFalse(reentRecip.reentrySucceeded());
    }

    function test_RevertBombTruncatedTo512Bytes() public {
        MockRevertBombTarget bomb = new MockRevertBombTarget();
        vm.prank(safe);
        exec.addTarget(address(bomb));

        uint256 amt = 10e6;
        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amt,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(bomb),
            spender: address(0),
            tokenOut: address(tokenOut),
            minAmountOut: 1,
            recipient: user,
            value: 0,
            callData: hex"12345678"
        });
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), amt, usdc.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        (bool ok, bytes memory rawRevert) = address(exec).call(
            abi.encodeWithSelector(exec.executeWithPermit.selector, o, swapSig, permitSig)
        );
        assertFalse(ok);
        assertEq(bytes4(rawRevert), AchSponsoredExecutorBaseV5.ExternalCallFailed.selector);

        bytes memory stripped = new bytes(rawRevert.length - 4);
        for (uint256 i; i < stripped.length; ++i) {
            stripped[i] = rawRevert[i + 4];
        }
        bytes memory bounded = abi.decode(stripped, (bytes));
        assertEq(bounded.length, exec.MAX_REVERT_BYTES());
        assertEq(bounded.length, 512);
    }

    function test_ReplayBlockedAndAtomicRollback() public {
        uint256 amountIn = 100e6;
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(amountIn);
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        exec.executeWithPermit(o, swapSig, permitSig);

        // Replaying fails
        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.PermitFailed.selector);
        exec.executeWithPermit(o, swapSig, permitSig);

        // Atomic rollback on slippage failure: permit nonce and allowance unchanged
        AchSponsoredExecutorBaseV5.Order memory o2 = _makeOrder(amountIn);
        o2.minAmountOut = amountIn * 99;
        bytes memory swapSig2 = _signSwap(o2, userPk);
        uint256 nonceBefore = usdc.nonces(user);
        bytes memory permitSig2 =
            _signPermit(usdc, user, address(permit2), o2.amountIn, nonceBefore, o2.deadline, userPk);

        vm.prank(relayer);
        vm.expectRevert(AchSponsoredExecutorBaseV5.MinimumOutputNotMet.selector);
        exec.executeWithPermit(o2, swapSig2, permitSig2);

        assertEq(usdc.nonces(user), nonceBefore, "permit nonce must roll back on swap revert");
        assertEq(usdc.allowance(user, address(permit2)), 0, "allowance must roll back on swap revert");
    }

    /* ── 10. Partial-Spend Refund & Exact spentIn Event Emission ── */

    function test_PartialFill_RefundsLeftoverAndEmitsExactSpentIn() public {
        uint256 amountIn = 200e6;
        uint256 actualSpend = 80e6;
        uint256 outAmt = 150e18;

        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(honest),
            tokenOut: address(tokenOut),
            minAmountOut: outAmt,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(
                MockHonestTargetV5Base.partialSwap.selector, address(usdc), address(tokenOut), actualSpend, user, outAmt
            )
        });
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline, userPk);

        uint256 balBefore = usdc.balanceOf(user);

        vm.expectEmit(true, true, true, true, address(exec));
        emit SponsoredExecuted(user, address(usdc), address(tokenOut), actualSpend, outAmt, user, address(honest), o.nonce);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, outAmt);
        assertEq(balBefore - usdc.balanceOf(user), actualSpend, "unspent 120e6 must be refunded to user");
        assertEq(usdc.allowance(user, address(permit2)), 0);
        _assertClean();
    }

    function test_SpenderZeroPath_FullInputRefundEmitsZeroSpentIn() public {
        uint256 amountIn = 50e6;
        uint256 ethOut = 0.05 ether;
        AchSponsoredExecutorBaseV5.Order memory o = AchSponsoredExecutorBaseV5.Order({
            user: user,
            tokenIn: address(usdc),
            amountIn: amountIn,
            nonce: _nextNonce(),
            deadline: block.timestamp + 1200,
            target: address(honest),
            spender: address(0),
            tokenOut: address(0),
            minAmountOut: ethOut,
            recipient: user,
            value: 0,
            callData: abi.encodeWithSelector(MockHonestTargetV5Base.payWithoutPull.selector, user, ethOut)
        });
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), amountIn, usdc.nonces(user), o.deadline, userPk);

        uint256 usdcBefore = usdc.balanceOf(user);
        vm.expectEmit(true, true, true, true, address(exec));
        emit SponsoredExecuted(user, address(usdc), address(0), 0, ethOut, user, address(honest), o.nonce);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, ethOut);
        assertEq(usdc.balanceOf(user), usdcBefore);
        assertEq(usdc.allowance(user, address(permit2)), 0);
        _assertClean();
    }

    /* ── 11. Fuzz Test ── */

    function testFuzz_ExecuteWithPermit_ExactAllowanceZeroResidual(uint64 rawAmount, uint256 nonce) public {
        uint256 amountIn = bound(uint256(rawAmount), 1, 500_000e6);
        AchSponsoredExecutorBaseV5.Order memory o = _makeOrder(amountIn);
        o.nonce = nonce;
        bytes memory swapSig = _signSwap(o, userPk);
        bytes memory permitSig =
            _signPermit(usdc, user, address(permit2), o.amountIn, usdc.nonces(user), o.deadline, userPk);

        vm.prank(relayer);
        uint256 netOut = exec.executeWithPermit(o, swapSig, permitSig);
        assertEq(netOut, amountIn * 2);
        assertEq(usdc.allowance(user, address(permit2)), 0);
        _assertClean();
    }
}
