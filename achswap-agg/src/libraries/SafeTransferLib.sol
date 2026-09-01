// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

library SafeTransferLib {
    error TransferFailed();
    error TransferFromFailed();
    error ApproveFailed();
    error TokenHasNoCode();

    /// @dev A low-level call to an address with no code returns success with empty
    ///      returndata, which would make a transfer/approve silently "succeed".
    ///      Require code so an EOA / self-destructed / wrong token address reverts.
    function _requireCode(address token) private view {
        if (token.code.length == 0) revert TokenHasNoCode();
    }

    function safeTransfer(address token, address to, uint256 amount) internal {
        _requireCode(token);
        (bool success, bytes memory data) = token.call(
            abi.encodeWithSelector(0xa9059cbb, to, amount)
        );
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        _requireCode(token);
        (bool success, bytes memory data) = token.call(
            abi.encodeWithSelector(0x23b872dd, from, to, amount)
        );
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFromFailed();
    }

    function safeApprove(address token, address spender, uint256 amount) internal {
        _requireCode(token);
        (bool success, bytes memory data) = token.call(
            abi.encodeWithSelector(0x095ea7b3, spender, amount)
        );
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) revert ApproveFailed();
    }

    /**
     * @dev Ensure `spender` can pull at least `amount`, approving only when it cannot.
     *
     * Replaces the approve-then-reset-to-zero pair that surrounded every router call.
     * That pair cost roughly 15k gas a time — a 0-to-N SSTORE on the way in, partly
     * refunded on the way out — and a V3 fee-split route paid it once per slice, up
     * to sixteen times in a single swap.
     *
     * The trade is a standing allowance from this adapter to its own DEX router.
     * Adapters forward every output token in the same call and hold no balances
     * between swaps, so what a compromised router could take is dust rather than user
     * funds, and the router address is immutable and set at construction. If that
     * trade is ever judged the wrong way round, restoring the old behaviour is
     * replacing this call with forceApprove(...) plus safeApprove(..., 0).
     */
    function ensureAllowance(address token, address spender, uint256 amount) internal {
        _requireCode(token);
        (bool ok, bytes memory data) = token.staticcall(
            abi.encodeWithSelector(0xdd62ed3e, address(this), spender) // allowance(address,address)
        );
        if (ok && data.length >= 32 && abi.decode(data, (uint256)) >= amount) return;
        forceApprove(token, spender, type(uint256).max);
    }

    function forceApprove(address token, address spender, uint256 amount) internal {
        _requireCode(token);
        (bool success, bytes memory data) = token.call(
            abi.encodeWithSelector(0x095ea7b3, spender, amount)
        );
        if (success && (data.length == 0 || abi.decode(data, (bool)))) return;

        safeApprove(token, spender, 0);
        safeApprove(token, spender, amount);
    }
}
